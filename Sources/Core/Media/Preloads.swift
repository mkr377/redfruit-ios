import Foundation

/// 1:1 port of Android `Preloads.java`:
/// Two-stage LRU preload manager (metadata + source list, and optional `BlockMediaCache.prepare()` media warm-up).
/// Each warmed `BlockMediaCache` is handed off at most once via `takeCache`, avoiding duplicate file opens.
final class RedfruitPreloads {
    final class Prepared {
        let detail: Detail
        let episode: Int
        let sources: [MediaSource]
        let fellBackToFirst: Bool

        private let lock = NSLock()
        private var cache: BlockMediaCache?
        private var cachedSource: MediaSource?

        init(detail: Detail, episode: Int, sources: [MediaSource], fellBackToFirst: Bool = false) {
            self.detail = detail
            self.episode = episode
            self.sources = sources
            self.fellBackToFirst = fellBackToFirst
        }

        fileprivate func retain(cache value: BlockMediaCache, source: MediaSource) {
            lock.lock()
            if let old = cache, old !== value { old.close() }
            cache = value
            cachedSource = source
            lock.unlock()
        }

        func takeCache(for source: MediaSource) -> BlockMediaCache? {
            lock.lock()
            defer { lock.unlock() }
            guard let cached = cachedSource, cached == source, let value = cache else { return nil }
            cache = nil
            cachedSource = nil
            return value
        }

        func close() {
            lock.lock()
            let c = cache
            cache = nil
            cachedSource = nil
            lock.unlock()
            c?.close()
        }
    }

    private final class Job {
        let lock = NSLock()
        var cancelled = false
        var preparing: BlockMediaCache?
        var metadataTask: Task<Prepared, Error>?
        var warmedTask: Task<Prepared, Error>?
        var resolved: Prepared?
    }

    static let shared = RedfruitPreloads()

    private let lock = NSLock()
    private var jobs: [String: Job] = [:]
    private var lruOrder: [String] = []
    private let maxJobs = 6

    private init() {}

    private func makeKey(drama: Drama, episode: Int, targetVid: String, quality: Int, uid: String) -> String {
        let owner = uid.isEmpty ? "guest" : uid
        return "\(owner)/\(drama.seriesId)/\(episode)/\(targetVid)/\(quality)"
    }

    private func touchKey(_ key: String) {
        lruOrder.removeAll { $0 == key }
        lruOrder.append(key)
    }

    func peek(drama: Drama?, episode: Int, targetVid: String = "", quality: Int, uid: String) -> Prepared? {
        guard let drama = drama else { return nil }
        let k = makeKey(drama: drama, episode: episode, targetVid: targetVid, quality: quality, uid: uid)
        lock.lock()
        let job = jobs[k]
        if job != nil { touchKey(k) }
        lock.unlock()
        guard let job = job else { return nil }
        job.lock.lock()
        let cancelled = job.cancelled
        let res = job.resolved
        job.lock.unlock()
        return cancelled ? nil : res
    }

    @discardableResult
    func obtain(
        drama: Drama,
        episode: Int,
        targetVid: String = "",
        quality: Int,
        state: AccountState,
        warm: Bool,
        allowFallback: Bool = true
    ) async throws -> Prepared {
        let k = makeKey(drama: drama, episode: episode, targetVid: targetVid, quality: quality, uid: state.uid)

        lock.lock()
        var existing = jobs[k]
        if let job = existing {
            job.lock.lock()
            let isCancelled = job.cancelled
            job.lock.unlock()
            if isCancelled {
                existing = nil
            }
        }

        let job: Job
        if let reuse = existing {
            job = reuse
            touchKey(k)
        } else {
            job = Job()
            jobs[k] = job
            touchKey(k)
            while lruOrder.count > maxJobs {
                let oldestKey = lruOrder.removeFirst()
                if let evicted = jobs.removeValue(forKey: oldestKey) {
                    cancelJob(evicted)
                }
            }
        }

        // Start or reuse metadata task
        let metaTask: Task<Prepared, Error>
        if let mt = job.metadataTask {
            metaTask = mt
        } else {
            let t = Task.detached(priority: .userInitiated) { [weak self] () throws -> Prepared in
                guard let self = self else { throw CancellationError() }
                try self.checkCancelled(job)
                let reg = try await RedfruitApi.ensureRegistered(state)
                try self.checkCancelled(job)

                let detail: Detail
                var fellBack = false
                do {
                    detail = try await AppState.shared.cachedDetail(seriesId: drama.seriesId)
                } catch {
                    if allowFallback && !drama.firstVid.isEmpty {
                        let fallbackEp = Episode(index: max(1, episode), vid: drama.firstVid)
                        detail = Detail(
                            seriesId: drama.seriesId,
                            title: drama.title,
                            cover: drama.cover,
                            intro: drama.intro,
                            heat: drama.heat,
                            episodeCount: max(drama.episodeCount, 1),
                            episodes: [fallbackEp],
                            copyrightName: "",
                            cpId: ""
                        )
                        fellBack = true
                    } else {
                        throw error
                    }
                }
                try self.checkCancelled(job)

                let resolvedEp: Episode
                if !targetVid.isEmpty, let byVid = detail.episodes.first(where: { $0.vid == targetVid && $0.playable }) {
                    resolvedEp = byVid
                } else if let byPolicy = PlaybackPolicy.available(detail.episodes, wantedIndex: max(1, episode)) {
                    resolvedEp = byPolicy
                } else if !drama.firstVid.isEmpty {
                    resolvedEp = Episode(index: 1, vid: drama.firstVid)
                    fellBack = true
                } else {
                    throw NSError(domain: "RedfruitPreloads", code: 404, userInfo: [NSLocalizedDescriptionKey: "暂无可播剧集"])
                }

                let sources = await RedfruitApi.sources(state: reg, vid: resolvedEp.vid, seriesId: drama.seriesId)
                try self.checkCancelled(job)
                guard !sources.isEmpty else {
                    throw NSError(domain: "RedfruitPreloads", code: 404, userInfo: [NSLocalizedDescriptionKey: "暂无可用片源"])
                }

                let prepared = Prepared(detail: detail, episode: resolvedEp.index, sources: sources, fellBackToFirst: fellBack)
                job.lock.lock()
                if job.cancelled {
                    job.lock.unlock()
                    prepared.close()
                    throw CancellationError()
                }
                job.resolved = prepared
                job.lock.unlock()
                return prepared
            }
            job.metadataTask = t
            metaTask = t
        }

        if !warm {
            lock.unlock()
            return try await metaTask.value
        }

        let warmTask: Task<Prepared, Error>
        if let wt = job.warmedTask {
            warmTask = wt
        } else {
            let wt = Task.detached(priority: .utility) { [weak self] () throws -> Prepared in
                let result = try await metaTask.value
                guard let self = self else { return result }
                try self.checkCancelled(job)

                guard let chosen = PlaybackPolicy.choose(all: result.sources, preferred: quality), !chosen.isWeb else {
                    return result
                }
                let epRow = result.detail.episodes.first(where: { $0.index == result.episode })
                let vid = epRow?.vid ?? drama.firstVid
                guard !vid.isEmpty else { return result }

                let cache = BlockMediaCache(identity: "\(drama.seriesId)_\(vid)", source: chosen, decryptCenc: chosen.encrypted)
                job.lock.lock()
                if job.cancelled {
                    job.lock.unlock()
                    cache.close()
                    throw CancellationError()
                }
                job.preparing = cache
                job.lock.unlock()

                do {
                    try await cache.prepare()
                    try self.checkCancelled(job)
                    job.lock.lock()
                    if job.cancelled {
                        job.lock.unlock()
                        cache.close()
                        throw CancellationError()
                    }
                    result.retain(cache: cache, source: chosen)
                    job.preparing = nil
                    job.lock.unlock()
                } catch {
                    cache.close()
                    job.lock.lock()
                    job.preparing = nil
                    let cancelled = job.cancelled
                    job.lock.unlock()
                    if cancelled { throw error }
                    // Defer media warm failure to foreground playback recovery
                }
                return result
            }
            job.warmedTask = wt
            warmTask = wt
        }
        lock.unlock()

        return try await warmTask.value
    }

    func takeCache(drama: Drama?, episode: Int, targetVid: String = "", quality: Int, uid: String, source: MediaSource) -> BlockMediaCache? {
        guard let ready = peek(drama: drama, episode: episode, targetVid: targetVid, quality: quality, uid: uid) else { return nil }
        return ready.takeCache(for: source)
    }

    private func checkCancelled(_ job: Job) throws {
        job.lock.lock()
        let c = job.cancelled
        job.lock.unlock()
        if c || Task.isCancelled {
            throw CancellationError()
        }
    }

    private func cancelJob(_ job: Job) {
        job.lock.lock()
        job.cancelled = true
        let prep = job.preparing
        job.preparing = nil
        let res = job.resolved
        job.resolved = nil
        let mt = job.metadataTask
        let wt = job.warmedTask
        job.lock.unlock()

        prep?.close()
        res?.close()
        mt?.cancel()
        wt?.cancel()
    }

    func clear() {
        lock.lock()
        let all = Array(jobs.values)
        jobs.removeAll()
        lruOrder.removeAll()
        lock.unlock()
        for j in all { cancelJob(j) }
    }
}
