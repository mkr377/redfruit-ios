import Foundation

/// Two-stage preload engine mirroring Android `Preloads.java`:
/// Stage 1: fetch series Detail + playable sources.
/// Stage 2: warm first media block (256KB) + CENC moov index into BlockMediaCache.
/// A warmed MediaStreamSource is handed off at most once via `takeStream`.
final class PreloadManager {
    static let shared = PreloadManager()

    final class Prepared {
        let detail: Detail
        let episode: Episode
        let sources: [MediaSource]
        private let lock = NSLock()
        private var cachedStream: MediaStreamSource?
        private var cachedSourceKey: String?

        init(detail: Detail, episode: Episode, sources: [MediaSource]) {
            self.detail = detail
            self.episode = episode
            self.sources = sources
        }

        func retain(stream: MediaStreamSource, source: MediaSource) {
            lock.lock()
            if let old = cachedStream { old.close() }
            cachedStream = stream
            cachedSourceKey = source.failureKey
            lock.unlock()
        }

        func takeStream(for source: MediaSource) -> MediaStreamSource? {
            lock.lock()
            defer { lock.unlock() }
            guard cachedSourceKey == source.failureKey, let s = cachedStream else { return nil }
            cachedStream = nil
            cachedSourceKey = nil
            return s
        }

        func close() {
            lock.lock()
            let s = cachedStream
            cachedStream = nil
            cachedSourceKey = nil
            lock.unlock()
            s?.close()
        }
        deinit {
            close()
        }
    }

    private final class Job {
        let key: String
        var task: Task<Prepared?, Never>?
        var result: Prepared?
        var cancelled = false
        init(key: String) { self.key = key }
    }

    private let lock = NSLock()
    private var jobs: [String: Job] = [:]
    private var order: [String] = []
    private let maxEntries = 10

    private init() {}

    private func makeKey(uid: String, seriesId: String, episodeIndex: Int, quality: Int) -> String {
        "\(uid)/\(seriesId)/\(episodeIndex)/\(quality)"
    }

    /// Peek already-completed preload result without waiting.
    func peek(uid: String, seriesId: String, episodeIndex: Int, quality: Int) -> Prepared? {
        let key = makeKey(uid: uid, seriesId: seriesId, episodeIndex: episodeIndex, quality: quality)
        lock.lock()
        let res = jobs[key]?.result
        lock.unlock()
        return res
    }

    /// Take and remove a preloaded entry (or await if currently in flight).
    func obtainIfStarted(uid: String, seriesId: String, episodeIndex: Int, quality: Int) async -> Prepared? {
        let key = makeKey(uid: uid, seriesId: seriesId, episodeIndex: episodeIndex, quality: quality)
        lock.lock()
        let job = jobs[key]
        lock.unlock()
        guard let job = job else { return nil }
        if let ready = job.result { return ready }
        return await job.task?.value
    }

    /// Start background two-stage preload for the next drama or next episode.
    func warm(
        state: AccountState,
        seriesId: String,
        knownDetail: Detail?,
        episodeIndex: Int,
        fallbackVid: String,
        quality: Int,
        coverUrl: String = ""
    ) {
        guard !seriesId.isEmpty else { return }
        if !coverUrl.isEmpty {
            Task.detached(priority: .utility) { _ = await PosterCache.shared.image(for: coverUrl) }
        }
        let uid = state.uid.isEmpty ? "guest" : state.uid
        let key = makeKey(uid: uid, seriesId: seriesId, episodeIndex: episodeIndex, quality: quality)

        lock.lock()
        if let existing = jobs[key], !existing.cancelled {
            touchLRU(key)
            lock.unlock()
            return
        }
        let job = Job(key: key)
        jobs[key] = job
        touchLRU(key)
        evictIfNeeded()
        lock.unlock()

        job.task = Task.detached(priority: .utility) { [weak self] () -> Prepared? in
            guard let self = self else { return nil }
            do {
                let detail: Detail
                if let known = knownDetail {
                    detail = known
                } else {
                    detail = try await RedfruitApi.detail(state: state, seriesId: seriesId)
                }
                if Task.isCancelled || self.isCancelled(job) { return nil }

                let ep: Episode
                if let found = PlaybackPolicy.available(detail.episodes, wantedIndex: episodeIndex) {
                    ep = found
                } else if !fallbackVid.isEmpty {
                    ep = Episode(index: max(1, episodeIndex), vid: fallbackVid)
                } else {
                    return nil
                }

                let sources = await RedfruitApi.sources(state: state, vid: ep.vid, seriesId: detail.seriesId, allowDeviceRegister: false)
                if Task.isCancelled || self.isCancelled(job) || sources.isEmpty { return nil }

                let prepared = Prepared(detail: detail, episode: ep, sources: sources)
                self.lock.lock()
                if !job.cancelled { job.result = prepared }
                self.lock.unlock()

                if let chosen = PlaybackPolicy.choose(all: sources, preferred: quality) {
                    let stream: MediaStreamSource = chosen.isWeb
                        ? WebDashStream(identity: "\(detail.seriesId)_\(ep.vid)", source: chosen)
                        : BlockMediaCache(identity: "\(detail.seriesId)_\(ep.vid)", source: chosen, decryptCenc: chosen.encrypted)
                    do {
                        try await stream.prepare()
                        self.lock.lock()
                        let aborted = Task.isCancelled || job.cancelled
                        if !aborted { prepared.retain(stream: stream, source: chosen) }
                        self.lock.unlock()
                        if aborted {
                            stream.close()
                            return nil
                        }
                    } catch {
                        stream.close()
                    }
                }
                return prepared
            } catch {
                return nil
            }
        }
    }

    func clear() {
        lock.lock()
        let all = Array(jobs.values)
        jobs.removeAll()
        order.removeAll()
        lock.unlock()
        for job in all { cancelJob(job) }
    }

    private func isCancelled(_ job: Job) -> Bool {
        lock.lock()
        let c = job.cancelled
        lock.unlock()
        return c
    }

    private func touchLRU(_ key: String) {
        order.removeAll { $0 == key }
        order.append(key)
    }

    private func evictIfNeeded() {
        while order.count > maxEntries {
            let oldestKey = order.removeFirst()
            if let old = jobs.removeValue(forKey: oldestKey) {
                cancelJob(old)
            }
        }
    }

    private func cancelJob(_ job: Job) {
        job.cancelled = true
        job.task?.cancel()
        job.result?.close()
    }
}
