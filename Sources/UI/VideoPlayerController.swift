import SwiftUI
import AVFoundation
import AVKit
import Combine

@MainActor
final class RedfruitPlayerController: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @Published var isPlaying: Bool = false
    @Published var isLoading: Bool = false
    @Published var showSpinner: Bool = false
    @Published var statusText: String? = nil
    @Published var isError: Bool = false
    @Published var currentMs: Int64 = 0
    @Published var durationMs: Int64 = 0
    @Published var videoSize: CGSize = .zero
    @Published var speed: Float = RedfruitStore.shared.playbackSpeed
    @Published var currentSource: MediaSource?
    @Published var availableSources: [MediaSource] = []
    @Published var isReadyToPlay: Bool = false
    @Published var isLayerReadyForDisplay: Bool = false

    private static weak var activeAudioOwner: RedfruitPlayerController?

    let player = AVPlayer()
    var onEpisodeFinished: (() -> Void)?
    var isStandby: Bool = false {
        didSet { player.isMuted = isStandby }
    }

    private func claimAudioFocus() {
        guard !isStandby else { return }
        if let prev = Self.activeAudioOwner, prev !== self {
            prev.pause()
        }
        Self.activeAudioOwner = self
    }

    private var activeLoader: RedfruitResourceLoader?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObserver: NSKeyValueObservation?
    private var sizeObserver: NSKeyValueObservation?
    private var rateObserver: NSKeyValueObservation?
    private var displayObserver: NSKeyValueObservation?
    private var spinnerTask: Task<Void, Never>?
    private var readyTimeoutTask: Task<Void, Never>?
    private(set) var loadTask: Task<Void, Never>?
    private var pipController: AVPictureInPictureController?

    private(set) var currentSeriesId: String = ""
    private(set) var currentVid: String = ""
    private var currentEpisodeIndex: Int = 1
    private var currentEpisodeCount: Int = 1
    private var wantedPlaying: Bool = true
    private var isSeeking: Bool = false
    private var pendingInitialSeekMs: Int64 = 0
    private var watchedMs: Int64 = 0
    private var lastTickMs: Int64 = 0
    private var lastLocalSave: Date = .distantPast
    private var lastCloudSync: Date = .distantPast
    private var recoveryAttempts: Int = 0
    private var failedKeys = Set<String>()

    var isLandscapeVideo: Bool {
        videoSize.width > videoSize.height && videoSize.width > 0
    }

    override init() {
        super.init()
        configureAudioSession()
        player.automaticallyWaitsToMinimizeStalling = true
        rateObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            Task { @MainActor in
                self?.isPlaying = (p.timeControlStatus != .paused)
                if p.timeControlStatus == .playing {
                    self?.stopSpinner()
                    self?.isLoading = false
                    self?.statusText = nil
                    self?.isError = false
                } else if p.timeControlStatus == .waitingToPlayAtSpecifiedRate && self?.wantedPlaying == true {
                    self?.scheduleSpinner()
                }
            }
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in self?.handleTick(time) }
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [])
        try? session.setActive(true)
    }

    func attachPip(layer: AVPlayerLayer) {
        displayObserver?.invalidate()
        displayObserver = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] l, _ in
            let ready = l.isReadyForDisplay
            Task { @MainActor in
                self?.isLayerReadyForDisplay = ready
            }
        }
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if pipController == nil, let pip = AVPictureInPictureController(playerLayer: layer) {
            pip.delegate = self
            if #available(iOS 14.2, *) {
                pip.canStartPictureInPictureAutomaticallyFromInline = true
            }
            self.pipController = pip
        }
    }

    var canUsePip: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    func startPip() -> Bool {
        guard let pip = pipController else { return false }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
            return true
        }
        guard pip.isPictureInPicturePossible else { return false }
        pip.startPictureInPicture()
        return true
    }

    func loadEpisode(
        seriesId: String,
        episode: Episode,
        episodeCount: Int,
        startMs: Int64 = 0,
        autoPlay: Bool = true,
        preloaded: PreloadManager.Prepared? = nil
    ) {
        saveProgress(syncCloud: true)
        loadTask?.cancel()
        cleanupPlayback()

        self.currentSeriesId = seriesId
        self.currentVid = episode.vid
        self.currentEpisodeIndex = episode.index
        self.currentEpisodeCount = max(episodeCount, episode.index)
        self.wantedPlaying = autoPlay
        self.watchedMs = 0
        self.lastTickMs = 0
        self.currentMs = startMs
        self.durationMs = episode.durationMs
        self.recoveryAttempts = 0
        self.failedKeys.removeAll()
        self.availableSources = []
        self.currentSource = nil
        self.isError = false
        self.isLoading = true
        self.isReadyToPlay = false
        self.statusText = nil
        scheduleSpinner()

        loadTask = Task { [weak self] in
            guard let self = self else { return }
            let state = AppState.shared.account
            let preferredQ = RedfruitStore.shared.preferredQuality
            let uid = state.uid.isEmpty ? "guest" : state.uid

            var hit = preloaded
            if hit == nil {
                hit = await PreloadManager.shared.obtainIfStarted(
                    uid: uid, seriesId: seriesId, episodeIndex: episode.index, quality: preferredQ
                )
            }
            if Task.isCancelled { return }

            let sources: [MediaSource]
            if let h = hit, h.episode.vid == episode.vid, !h.sources.isEmpty {
                sources = h.sources
            } else {
                sources = await RedfruitApi.sources(state: state, vid: episode.vid, seriesId: seriesId)
            }
            if Task.isCancelled { return }
            self.availableSources = sources
            guard let chosen = PlaybackPolicy.choose(all: sources, preferred: preferredQ) else {
                self.failWith("暂无可用片源，点击重试")
                return
            }
            let warmedStream = hit?.takeStream(for: chosen)
            await self.startSource(chosen, seekMs: startMs, prewarmedStream: warmedStream)
        }
    }

    func switchQuality(_ source: MediaSource) {
        let pos = currentMs
        let keepPlay = wantedPlaying
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self = self else { return }
            self.isLoading = true
            self.scheduleSpinner()
            self.wantedPlaying = keepPlay
            await self.startSource(source, seekMs: pos)
        }
    }

    func retryCurrent() {
        recoveryAttempts = 0
        failedKeys.removeAll()
        let ep = Episode(index: currentEpisodeIndex, vid: currentVid, durationMs: durationMs)
        loadEpisode(seriesId: currentSeriesId, episode: ep, episodeCount: currentEpisodeCount, startMs: currentMs, autoPlay: true)
    }

    func prewarmEpisode(
        seriesId: String,
        episode: Episode,
        episodeCount: Int,
        startMs: Int64 = 0,
        preloaded: PreloadManager.Prepared
    ) {
        if currentSeriesId == seriesId && currentVid == episode.vid && (isReadyToPlay || isLoading) {
            return
        }
        loadTask?.cancel()
        cleanupPlayback()
        self.isStandby = true
        self.currentSeriesId = seriesId
        self.currentVid = episode.vid
        self.currentEpisodeIndex = episode.index
        self.currentEpisodeCount = max(episodeCount, episode.index)
        self.wantedPlaying = false
        self.watchedMs = 0
        self.lastTickMs = 0
        self.currentMs = startMs
        self.durationMs = episode.durationMs
        self.recoveryAttempts = 0
        self.failedKeys.removeAll()
        self.availableSources = preloaded.sources
        self.currentSource = nil
        self.isError = false
        self.isLoading = true
        self.isReadyToPlay = false
        self.statusText = nil

        loadTask = Task { [weak self] in
            guard let self = self else { return }
            let preferredQ = RedfruitStore.shared.preferredQuality
            guard let chosen = PlaybackPolicy.choose(all: preloaded.sources, preferred: preferredQ) else {
                self.isLoading = false
                return
            }
            let warmedStream = preloaded.takeStream(for: chosen)
            await self.startSource(chosen, seekMs: startMs, prewarmedStream: warmedStream)
        }
    }

    func activateFromStandby(newSpeed: Float, autoPlay: Bool = true) {
        isStandby = false
        speed = newSpeed
        wantedPlaying = autoPlay
        statusText = nil
        isError = false
        if isReadyToPlay {
            stopSpinner()
            isLoading = false
            if autoPlay {
                claimAudioFocus()
                player.playImmediately(atRate: newSpeed)
            } else {
                player.pause()
            }
        } else if autoPlay {
            scheduleSpinner()
        }
    }

    private func startSource(_ source: MediaSource, seekMs: Int64, prewarmedStream: MediaStreamSource? = nil) async {
        currentSource = source
        statusText = nil
        readyTimeoutTask?.cancel()
        readyTimeoutTask = nil
        do {
            let stream: MediaStreamSource
            if let ready = prewarmedStream {
                stream = ready
            } else {
                if source.isWeb {
                    stream = WebDashStream(identity: "\(currentSeriesId)_\(currentVid)", source: source)
                } else {
                    stream = BlockMediaCache(identity: "\(currentSeriesId)_\(currentVid)", source: source, decryptCenc: source.encrypted)
                }
                try await stream.prepare()
            }
            if Task.isCancelled { stream.close(); return }

            let loader = RedfruitResourceLoader(source: stream)
            let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let asset = loader.makeAsset(token: token)
            if let old = activeLoader { old.close() }
            activeLoader = loader

            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 3.0
            item.audioTimePitchAlgorithm = .spectral

            self.pendingInitialSeekMs = seekMs > 300 ? seekMs : 0
            observeItem(item, seekMs: seekMs)
            player.replaceCurrentItem(with: item)
            if wantedPlaying && !isStandby && seekMs <= 300 {
                claimAudioFocus()
                player.playImmediately(atRate: speed)
            }

            readyTimeoutTask = Task { [weak self, weak item] in
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                guard let self = self, let it = item, !Task.isCancelled else { return }
                if it.status != .readyToPlay && self.isLoading {
                    await self.recoverFromError(source: source, message: "视频加载超时")
                }
            }
        } catch {
            if Task.isCancelled { return }
            await recoverFromError(source: source, message: error.localizedDescription)
        }
    }

    private func observeItem(_ item: AVPlayerItem, seekMs: Int64) {
        statusObserver?.invalidate()
        sizeObserver?.invalidate()
        if let e = endObserver { NotificationCenter.default.removeObserver(e); endObserver = nil }

        statusObserver = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            Task { @MainActor in
                guard let self = self else { return }
                switch it.status {
                case .readyToPlay:
                    self.readyTimeoutTask?.cancel(); self.readyTimeoutTask = nil
                    let dur = it.duration.seconds
                    if dur.isFinite && dur > 0 { self.durationMs = Int64(dur * 1000) }
                    if seekMs > 300 {
                        let target = CMTime(seconds: Double(seekMs) / 1000.0, preferredTimescale: 600)
                        await self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                        self.currentMs = seekMs
                    }
                    self.pendingInitialSeekMs = 0
                    self.isReadyToPlay = true
                    FirstFrameCache.shared.capture(asset: it.asset, seriesId: self.currentSeriesId, vid: self.currentVid)
                    if self.wantedPlaying && !self.isStandby {
                        self.claimAudioFocus()
                        self.player.playImmediately(atRate: self.speed)
                    }
                    self.stopSpinner()
                    self.isLoading = false
                    self.statusText = nil
                    self.isError = false
                case .failed:
                    self.readyTimeoutTask?.cancel(); self.readyTimeoutTask = nil
                    if let src = self.currentSource {
                        await self.recoverFromError(source: src, message: it.error?.localizedDescription ?? "播放失败")
                    } else {
                        self.failWith("播放失败，点击重试")
                    }
                default:
                    break
                }
            }
        }

        sizeObserver = item.observe(\.presentationSize, options: [.new]) { [weak self] it, _ in
            Task { @MainActor in
                if it.presentationSize.width > 0 && it.presentationSize.height > 0 {
                    self?.videoSize = it.presentationSize
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.saveProgress(syncCloud: true)
                self?.onEpisodeFinished?()
            }
        }
    }

    private func recoverFromError(source: MediaSource, message: String) async {
        failedKeys.insert(source.failureKey)
        recoveryAttempts += 1
        guard recoveryAttempts <= 3 else {
            failWith("\(message) · 点击重试")
            return
        }
        let remaining = availableSources.filter { !failedKeys.contains($0.failureKey) }
        if let next = PlaybackPolicy.choose(all: remaining, preferred: RedfruitStore.shared.preferredQuality) {
            await startSource(next, seekMs: currentMs)
            return
        }
        let fetched = await RedfruitApi.recoverSources(
            state: AppState.shared.account,
            vid: currentVid,
            seriesId: currentSeriesId,
            failedWeb: source.isWeb
        )
        let fresh = fetched.filter { !failedKeys.contains($0.failureKey) }
        if !fresh.isEmpty {
            availableSources = fresh
            if let next = PlaybackPolicy.choose(all: fresh, preferred: RedfruitStore.shared.preferredQuality) {
                await startSource(next, seekMs: currentMs)
                return
            }
        }
        failWith("\(message) · 点击重试")
    }

    func togglePlay() {
        if isError { retryCurrent(); return }
        wantedPlaying.toggle()
        if wantedPlaying {
            claimAudioFocus()
            player.playImmediately(atRate: speed)
        } else {
            player.pause()
            saveProgress(syncCloud: true, captureFrame: true)
        }
    }

    func pause() {
        wantedPlaying = false
        player.pause()
        if Self.activeAudioOwner === self { Self.activeAudioOwner = nil }
        saveProgress(syncCloud: true, captureFrame: true)
    }

    func resume() {
        wantedPlaying = true
        claimAudioFocus()
        if durationMs > 0 && currentMs >= durationMs - 300 {
            currentMs = 0
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        player.playImmediately(atRate: speed)
    }

    func setSpeed(_ newSpeed: Float) {
        speed = newSpeed
        RedfruitStore.shared.playbackSpeed = newSpeed
        if wantedPlaying && player.timeControlStatus != .paused {
            player.rate = newSpeed
        }
    }

    func beginSeek() { isSeeking = true }
    func cancelSeek() { isSeeking = false }

    func seek(toFraction frac: Double) {
        guard durationMs > 0 else { isSeeking = false; return }
        let clamped = min(max(frac, 0), 1)
        let targetMs = Int64(Double(durationMs) * clamped)
        currentMs = targetMs
        let target = CMTime(seconds: Double(targetMs) / 1000.0, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.isSeeking = false }
        }
    }

    private func handleTick(_ time: CMTime) {
        guard !isSeeking, pendingInitialSeekMs <= 300 else { return }
        let sec = time.seconds
        guard sec.isFinite && sec >= 0 else { return }
        let posMs = Int64(sec * 1000)
        if isPlaying && lastTickMs > 0 {
            let delta = posMs - lastTickMs
            if delta > 0 && delta < 2500 { watchedMs += min(1000, delta) }
        }
        lastTickMs = posMs
        currentMs = posMs

        let now = Date()
        if watchedMs > 0 && now.timeIntervalSince(lastLocalSave) >= 3.0 {
            lastLocalSave = now
            saveProgress(syncCloud: false)
        }
        if watchedMs >= 5000 && now.timeIntervalSince(lastCloudSync) >= 30.0 {
            lastCloudSync = now
            saveProgress(syncCloud: true)
        }
    }

    func saveProgress(syncCloud: Bool, captureFrame: Bool = false) {
        guard !isStandby, !currentSeriesId.isEmpty, !currentVid.isEmpty, durationMs > 0 else { return }
        if captureFrame, currentMs > 1500, let asset = player.currentItem?.asset {
            FirstFrameCache.shared.captureResumeFrame(asset: asset, seriesId: currentSeriesId, vid: currentVid, atMs: currentMs)
        }
        AppState.shared.recordProgress(
            seriesId: currentSeriesId,
            vid: currentVid,
            episodeIndex: currentEpisodeIndex,
            episodeCount: currentEpisodeCount,
            positionMs: currentMs,
            durationMs: durationMs,
            watchedMs: watchedMs,
            syncCloud: syncCloud
        )
    }

    private func scheduleSpinner() {
        spinnerTask?.cancel()
        spinnerTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if !Task.isCancelled && (isLoading || player.timeControlStatus == .waitingToPlayAtSpecifiedRate) {
                showSpinner = true
            }
        }
    }

    private func stopSpinner() {
        spinnerTask?.cancel()
        showSpinner = false
    }

    private func failWith(_ msg: String) {
        stopSpinner()
        isLoading = false
        isError = true
        statusText = msg
    }

    func cleanupPlayback() {
        stopSpinner()
        readyTimeoutTask?.cancel(); readyTimeoutTask = nil
        statusObserver?.invalidate(); statusObserver = nil
        sizeObserver?.invalidate(); sizeObserver = nil
        if let e = endObserver { NotificationCenter.default.removeObserver(e); endObserver = nil }
        isReadyToPlay = false
        isLayerReadyForDisplay = false
        pendingInitialSeekMs = 0
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let loader = activeLoader {
            loader.close()
            activeLoader = nil
        }
    }

    /// Immediately clears the displayed video frame when committing a swipe transition
    /// so the previous episode/drama never flashes back at y = 0.
    func prepareForTransition(initialPositionMs: Int64 = 0, initialDurationMs: Int64 = 0) {
        saveProgress(syncCloud: false, captureFrame: true)
        loadTask?.cancel()
        cleanupPlayback()
        currentSource = nil
        currentMs = initialPositionMs
        durationMs = initialDurationMs
        isError = false
        isLoading = true
        statusText = nil
        scheduleSpinner()
    }

    func shutdown() {
        saveProgress(syncCloud: true, captureFrame: true)
        loadTask?.cancel()
        cleanupPlayback()
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
        rateObserver?.invalidate()
        displayObserver?.invalidate()
        displayObserver = nil
    }
}

struct AVPlayerSurfaceView: UIViewRepresentable {
    let controller: RedfruitPlayerController

    final class PlayerUIView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView()
        v.backgroundColor = UIColor(red: 11/255, green: 11/255, blue: 12/255, alpha: 1)
        v.playerLayer.player = controller.player
        v.playerLayer.videoGravity = .resizeAspect
        controller.attachPip(layer: v.playerLayer)
        return v
    }

    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        if uiView.playerLayer.player !== controller.player {
            uiView.playerLayer.player = controller.player
            controller.attachPip(layer: uiView.playerLayer)
        }
    }
}

@MainActor
final class DualPlayerDeck: ObservableObject {
    let first = RedfruitPlayerController()
    let second = RedfruitPlayerController()
    @Published var useSecondAsActive: Bool = false
    private var cancellables = Set<AnyCancellable>()

    init() {
        first.objectWillChange.sink { [weak self] _ in
            guard let self = self, !self.useSecondAsActive else { return }
            self.objectWillChange.send()
        }.store(in: &cancellables)
        second.objectWillChange.sink { [weak self] _ in
            guard let self = self, self.useSecondAsActive else { return }
            self.objectWillChange.send()
        }.store(in: &cancellables)
    }

    var active: RedfruitPlayerController { useSecondAsActive ? second : first }
    var standby: RedfruitPlayerController { useSecondAsActive ? first : second }

    func standbyMatches(seriesId: String, vid: String, checkVid: Bool = true) -> Bool {
        let sb = standby
        guard !seriesId.isEmpty, sb.currentSeriesId == seriesId else { return false }
        if checkVid && !vid.isEmpty {
            return sb.currentVid == vid
        }
        return !sb.currentVid.isEmpty
    }

    func swapToStandby(speed: Float, autoPlay: Bool = true) {
        let oldActive = active
        oldActive.saveProgress(syncCloud: true, captureFrame: true)
        oldActive.loadTask?.cancel()
        oldActive.cleanupPlayback()
        oldActive.isStandby = true
        useSecondAsActive.toggle()
        active.activateFromStandby(newSpeed: speed, autoPlay: autoPlay)
    }

    func shutdownAll() {
        first.shutdown()
        second.shutdown()
    }
}
