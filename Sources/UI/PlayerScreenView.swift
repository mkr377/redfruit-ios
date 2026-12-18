import SwiftUI

struct PlayerScreenView: View {
    let isSeriesMode: Bool
    let initialDrama: Drama?
    let initialEpisodeIndex: Int?
    let initialStartMs: Int64?
    let initialVideoSize: CGSize?
    let isTabActive: Bool
    let onClose: (() -> Void)?

    @EnvironmentObject private var app: AppState
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var deck = DualPlayerDeck()
    private var player: RedfruitPlayerController { deck.active }

    // Feed channels (home mode): 0=推荐(16), 1=漫剧(36), 2=真人剧(39)
    private let channels: [(name: String, id: String)] = [("推荐", "16"), ("漫剧", "36"), ("真人剧", "39")]
    @State private var channelIndex: Int = RedfruitStore.shared.homeChannelIndex
    @State private var feedDramas: [Int: [Drama]] = [:]
    @State private var feedIndex: [Int: Int] = [0: 0, 1: 0, 2: 0]
    @State private var feedOffset: [Int: Int] = [0: 0, 1: 0, 2: 0]
    @State private var feedSession: [Int: String] = [:]
    @State private var feedCellId: [Int: String] = [:]
    @State private var feedPlanId: [Int: String] = [:]
    @State private var loadingFeedChannels: Set<Int> = []
    @State private var hasLoadedAnyFeedChannel: Bool = false
    @State private var sessionHomeProgress: [String: LocalProgress] = [:]

    // Current series & episode
    @State private var currentDrama: Drama?
    @State private var currentDetail: Detail?
    @State private var currentEpisodeIndex: Int = 1

    // UI overlays & modes
    @State private var isCleanScreen: Bool = false
    @State private var isFullscreen: Bool = false
    @State private var showEpisodeSheet: Bool = false
    @State private var showIntroSheet: Bool = false
    @State private var showSpeedPopup: Bool = false
    @State private var showQualityPopup: Bool = false
    @State private var isDraggingSeek: Bool = false
    @State private var dragSeekFraction: Double = 0
    @State private var externalSeekStartFraction: Double = 0
    @State private var seekThumbImage: UIImage? = nil
    @State private var seekThumbTask: Task<Void, Never>? = nil
    @State private var latestSeekSec: Double = -1
    @State private var lastDecodedSeekSec: Double = -1
    @State private var swipeOffsetY: CGFloat = 0
    @State private var swipeOffsetX: CGFloat = 0
    @State private var swipeBackOffsetX: CGFloat = 0
    @State private var lockedSwipeAxis: Int = 0
    @State private var dragTargetKey: String = ""
    @State private var dragCachedImage: UIImage? = nil
    @State private var isSettlingSwipe: Bool = false
    @State private var detailLoading: Bool = false
    @State private var detailLoadSeriesId: String = ""
    @State private var detailError: String? = nil
    @State private var transitionCoverImage: UIImage? = nil
    @State private var warmStandbyTask: Task<Void, Never>? = nil

    // Intro sheet metadata
    @State private var introCreator: CreatorInfo?
    @State private var introRelated: [RelatedItem] = []
    @State private var navPublisher: CreatorInfo?
    @State private var navRightsKeyword: String?

    private let speedChoices: [Float] = [1.0, 1.25, 1.5, 2.0, 3.0]

    init(
        isSeriesMode: Bool,
        initialDrama: Drama?,
        initialEpisodeIndex: Int?,
        initialStartMs: Int64?,
        initialVideoSize: CGSize? = nil,
        isTabActive: Bool,
        onClose: (() -> Void)?
    ) {
        self.isSeriesMode = isSeriesMode
        self.initialDrama = initialDrama
        self.initialEpisodeIndex = initialEpisodeIndex
        self.initialStartMs = initialStartMs
        self.initialVideoSize = initialVideoSize
        self.isTabActive = isTabActive
        self.onClose = onClose
        _currentDrama = State(initialValue: initialDrama)
        _currentEpisodeIndex = State(initialValue: max(1, initialEpisodeIndex ?? 1))
        if isSeriesMode, let d = initialDrama {
            let preferResume = (initialStartMs ?? 0) > 1500
            let cached: UIImage? = (preferResume ? FirstFrameCache.shared.cachedResumeImage(seriesId: d.seriesId, vid: d.firstVid, memoryOnly: true) : nil)
                ?? FirstFrameCache.shared.cachedImage(seriesId: d.seriesId, vid: d.firstVid, memoryOnly: true)
            _transitionCoverImage = State(initialValue: cached)
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                RFTheme.bg.ignoresSafeArea()

                // Dual persistent AVPlayerSurfaceViews (never destroyed/rebuilt on swap -> zero-frame black flash)
                ZStack {
                    let dragDir = swipeOffsetY < 0 ? 1 : -1
                    let draggingNext = swipeOffsetY != 0 && dragDir > 0
                    let nextPreview = draggingNext ? adjacentPreviewInfo(direction: 1) : nil
                    let standbyReadyForNext = nextPreview.map {
                        deck.standbyMatches(seriesId: $0.seriesId, vid: $0.vid, checkVid: isSeriesMode)
                    } ?? false

                    // Background fallback preview when swiping down or when standby hasn't decoded yet
                    if swipeOffsetY != 0, let preview = adjacentPreviewInfo(direction: dragDir) {
                        if !(dragDir > 0 && standbyReadyForNext && deck.standby.isReadyToPlay) {
                            swipeFallbackPreviewPage(
                                seriesId: preview.seriesId,
                                vid: preview.vid,
                                preferResume: preview.preferResume,
                                title: preview.title,
                                subtitle: preview.subtitle,
                                size: geo.size,
                                safeBottom: geo.safeAreaInsets.bottom
                            )
                            .offset(y: swipeOffsetY + (dragDir > 0 ? geo.size.height : -geo.size.height))
                        }
                    }

                    // Persistent slot 1
                    let s1Active = !deck.useSecondAsActive
                    let s1Visible = s1Active || (draggingNext && standbyReadyForNext && deck.standby.isReadyToPlay)
                    AVPlayerSurfaceView(controller: deck.first)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .offset(
                            x: s1Active ? swipeOffsetX : 0,
                            y: s1Active ? swipeOffsetY : (draggingNext && standbyReadyForNext ? swipeOffsetY + geo.size.height : geo.size.height * 2)
                        )
                        .opacity(s1Visible ? 1 : 0)
                        .zIndex(s1Active ? 1 : 0)

                    // Persistent slot 2
                    let s2Active = deck.useSecondAsActive
                    let s2Visible = s2Active || (draggingNext && standbyReadyForNext && deck.standby.isReadyToPlay)
                    AVPlayerSurfaceView(controller: deck.second)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .offset(
                            x: s2Active ? swipeOffsetX : 0,
                            y: s2Active ? swipeOffsetY : (draggingNext && standbyReadyForNext ? swipeOffsetY + geo.size.height : geo.size.height * 2)
                        )
                        .opacity(s2Visible ? 1 : 0)
                        .zIndex(s2Active ? 1 : 0)

                    // Overlay metadata on incoming standby video while dragging up
                    if draggingNext && standbyReadyForNext && deck.standby.isReadyToPlay, let preview = nextPreview {
                        swipeMetadataOverlay(seriesId: preview.seriesId, title: preview.title, subtitle: preview.subtitle, size: geo.size, safeBottom: geo.safeAreaInsets.bottom)
                            .offset(y: swipeOffsetY + geo.size.height)
                            .zIndex(2)
                    }

                    // First-frame curtain while target video is warming after swipe lands (prevents black flash)
                    if let curtain = transitionCoverImage {
                        Image(uiImage: curtain)
                            .resizable()
                            .scaledToFit()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .offset(x: swipeOffsetX, y: swipeOffsetY)
                            .zIndex(2)
                            .allowsHitTesting(false)
                    }

                    if swipeOffsetX != 0 && !isSeriesMode && !isFullscreen {
                        let dir = swipeOffsetX < 0 ? 1 : -1
                        let targetCh = channelIndex + dir
                        if (0..<channels.count).contains(targetCh) {
                            let targetList = feedDramas[targetCh] ?? []
                            let targetPos = min(feedIndex[targetCh] ?? 0, max(0, targetList.count - 1))
                            let targetDrama = targetList.isEmpty ? nil : targetList[targetPos]
                            let cachedFrame: UIImage? = {
                                if let d = targetDrama {
                                    let k = "ch:\(targetCh):\(d.seriesId)"
                                    if dragTargetKey == k { return dragCachedImage }
                                    return cachedPreviewImage(for: d, memoryOnly: true)
                                }
                                return nil
                            }()
                            ZStack {
                                RFTheme.bg
                                if let frame = cachedFrame {
                                    Image(uiImage: frame)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: geo.size.width, height: geo.size.height)
                                } else {
                                    ProgressView()
                                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                        .scaleEffect(1.2)
                                }
                                if let d = targetDrama {
                                    let sub = d.episodeCount > 0 ? (d.heat.isEmpty ? "共 \(d.episodeCount) 集" : "共 \(d.episodeCount) 集 · 热度 \(d.heat)") : d.heat
                                    swipeMetadataOverlay(seriesId: d.seriesId, title: d.title, subtitle: sub, size: geo.size, safeBottom: geo.safeAreaInsets.bottom)
                                }
                            }
                            .frame(width: geo.size.width, height: geo.size.height)
                            .offset(x: swipeOffsetX + (dir > 0 ? geo.size.width : -geo.size.width))
                            .zIndex(3)
                        }
                    }
                }
                .clipped()

                // Gesture Layer (Tap play/pause, vertical/horizontal swipe, pinch clean-screen)
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if showSpeedPopup || showQualityPopup {
                            showSpeedPopup = false
                            showQualityPopup = false
                        } else if !showEpisodeSheet && !showIntroSheet {
                            player.togglePlay()
                        }
                    }
                    .gesture(
                        MagnificationGesture()
                            .onEnded { scale in
                                if scale > 1.18 {
                                    isCleanScreen = true
                                    showSpeedPopup = false; showQualityPopup = false
                                } else if scale < 0.85 {
                                    isCleanScreen = false
                                }
                            }
                    )
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 12, coordinateSpace: .global)
                            .onChanged { val in
                                guard !showEpisodeSheet && !showIntroSheet && !isDraggingSeek && !isSettlingSwipe else { return }
                                // Exclude bottom progress bar touch zone
                                let winSafeBottom = max(geo.safeAreaInsets.bottom, RFTheme.windowSafeAreaInsets.bottom)
                                let seekExcludeH: CGFloat = isFullscreen
                                    ? (max(winSafeBottom, 21) + 52)
                                    : (isSeriesMode ? (max(winSafeBottom, 16) + 48) : 26)
                                if val.startLocation.y > geo.frame(in: .global).maxY - seekExcludeH { return }
                                let dx = val.translation.width
                                let dy = val.translation.height
                                if lockedSwipeAxis == 0 {
                                    if (isSeriesMode || isFullscreen) && val.startLocation.x < 32 && dx > 0 && abs(dx) > abs(dy) {
                                        lockedSwipeAxis = 3
                                    } else {
                                        lockedSwipeAxis = (!isSeriesMode && !isFullscreen && abs(dx) > abs(dy)) ? 1 : 2
                                    }
                                }
                                if !isSeriesMode && !app.isPlayerGestureActive {
                                    app.isPlayerGestureActive = true
                                }
                                if lockedSwipeAxis == 3 {
                                    swipeOffsetX = 0
                                    swipeOffsetY = 0
                                    if isSeriesMode && !isFullscreen {
                                        swipeBackOffsetX = max(0, min(geo.size.width, dx))
                                    }
                                } else if lockedSwipeAxis == 1 && !isSeriesMode && !isFullscreen {
                                    let dir = dx < 0 ? 1 : -1
                                    let targetCh = channelIndex + dir
                                    let canMove = (0..<channels.count).contains(targetCh)
                                    let clamped = max(-geo.size.width, min(geo.size.width, dx))
                                    if canMove {
                                        let list = feedDramas[targetCh] ?? []
                                        if !list.isEmpty {
                                            let pos = min(feedIndex[targetCh] ?? 0, list.count - 1)
                                            let d = list[pos]
                                            let k = "ch:\(targetCh):\(d.seriesId)"
                                            if dragTargetKey != k {
                                                dragTargetKey = k
                                                dragCachedImage = cachedPreviewImage(for: d)
                                            }
                                        }
                                    }
                                    swipeOffsetX = canMove ? clamped : clamped * 0.22
                                    swipeOffsetY = 0
                                } else {
                                    let dir = dy < 0 ? 1 : -1
                                    let preview = adjacentPreviewInfo(direction: dir)
                                    let canMove = preview != nil
                                    if let p = preview {
                                        let k = "v:\(p.seriesId):\(p.vid):\(p.preferResume)"
                                        if dragTargetKey != k {
                                            dragTargetKey = k
                                            dragCachedImage = cachedPreviewImage(seriesId: p.seriesId, vid: p.vid, preferResume: p.preferResume)
                                        }
                                    }
                                    let clamped = max(-geo.size.height, min(geo.size.height, dy))
                                    swipeOffsetY = canMove ? clamped : clamped * 0.22
                                    swipeOffsetX = 0
                                }
                            }
                            .onEnded { val in
                                guard !showEpisodeSheet && !showIntroSheet && !isDraggingSeek && !isSettlingSwipe else { return }
                                let activeAxis = lockedSwipeAxis
                                lockedSwipeAxis = 0
                                let dx = val.translation.width
                                let dy = val.translation.height
                                let vx = val.predictedEndTranslation.width - dx
                                let vy = val.predictedEndTranslation.height - dy

                                if activeAxis == 3 {
                                    if !isSeriesMode { app.isPlayerGestureActive = false }
                                    let commitBack = dx > 64 || (dx > 22 && vx > 180)
                                    if commitBack {
                                        if isFullscreen {
                                            swipeBackOffsetX = 0
                                            toggleFullscreen(false)
                                        } else if isSeriesMode {
                                            isSettlingSwipe = true
                                            player.pause()
                                            let remain = max(0, geo.size.width - swipeBackOffsetX)
                                            let dur = max(0.10, min(0.18, Double(remain / max(1, geo.size.width) * 0.22)))
                                            withAnimation(.easeOut(duration: dur)) {
                                                swipeBackOffsetX = geo.size.width
                                            }
                                            DispatchQueue.main.asyncAfter(deadline: .now() + dur) {
                                                isSettlingSwipe = false
                                                warmStandbyTask?.cancel()
                                                warmStandbyTask = nil
                                                cancelSeekDrag()
                                                deck.shutdownAll()
                                                onClose?()
                                            }
                                        }
                                    } else {
                                        withAnimation(.easeOut(duration: 0.16)) {
                                            swipeBackOffsetX = 0
                                        }
                                    }
                                    return
                                }

                                if (activeAxis == 1 || swipeOffsetX != 0) && !isSeriesMode && !isFullscreen {
                                    let dir = dx < 0 ? 1 : -1
                                    let targetCh = channelIndex + dir
                                    let canMove = (0..<channels.count).contains(targetCh)
                                    let commit = canMove && (abs(dx) > 42 || (abs(dx) > 14 && abs(vx) > 200))
                                    let targetX: CGFloat = commit ? (dir > 0 ? -geo.size.width : geo.size.width) : 0
                                    let remain = abs(targetX - swipeOffsetX)
                                    let speedPx = max(abs(vx) * 4.5, max(1, geo.size.width) * 4.2)
                                    let dur = max(0.10, min(0.22, Double(remain / speedPx)))
                                    if commit {
                                        isSettlingSwipe = true
                                        player.pause()
                                        withAnimation(.easeOut(duration: dur)) {
                                            swipeOffsetX = targetX
                                        }
                                        DispatchQueue.main.asyncAfter(deadline: .now() + dur) {
                                            var tx = Transaction()
                                            tx.disablesAnimations = true
                                            withTransaction(tx) {
                                                commitChannelSwipeSynchronously(targetCh)
                                                swipeOffsetX = 0
                                                dragTargetKey = ""
                                                dragCachedImage = nil
                                                isSettlingSwipe = false
                                                if !isSeriesMode { app.isPlayerGestureActive = false }
                                            }
                                        }
                                    } else {
                                        withAnimation(.easeOut(duration: dur)) { swipeOffsetX = 0 }
                                        dragTargetKey = ""
                                        dragCachedImage = nil
                                        if !isSeriesMode { app.isPlayerGestureActive = false }
                                    }
                                    return
                                }

                                let dir = dy < 0 ? 1 : -1
                                let canMove = adjacentPreviewInfo(direction: dir) != nil
                                let commit = abs(dy) > 42 || (abs(dy) > 14 && abs(vy) > 200)
                                let targetY: CGFloat = (commit && canMove) ? (dir > 0 ? -geo.size.height : geo.size.height) : 0
                                let remain = abs(targetY - swipeOffsetY)
                                let speedPx = max(abs(vy) * 4.5, max(1, geo.size.height) * 4.2)
                                let dur = max(0.10, min(0.22, Double(remain / speedPx)))
                                if commit && canMove {
                                    isSettlingSwipe = true
                                    player.pause()
                                    withAnimation(.easeOut(duration: dur)) {
                                        swipeOffsetY = targetY
                                    }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + dur) {
                                        var tx = Transaction()
                                        tx.disablesAnimations = true
                                        withTransaction(tx) {
                                            commitSwipeSynchronously(direction: dir)
                                            swipeOffsetY = 0
                                            dragTargetKey = ""
                                            dragCachedImage = nil
                                            isSettlingSwipe = false
                                            if !isSeriesMode { app.isPlayerGestureActive = false }
                                        }
                                    }
                                } else {
                                    withAnimation(.easeOut(duration: dur)) {
                                        swipeOffsetY = 0
                                        swipeOffsetX = 0
                                    }
                                    dragTargetKey = ""
                                    dragCachedImage = nil
                                    if !isSeriesMode { app.isPlayerGestureActive = false }
                                    if commit && !canMove {
                                        if dir > 0 { stepForward() } else { stepBackward() }
                                    }
                                }
                            }
                    )

                // Chrome Overlay
                if !isCleanScreen {
                    // Bottom gradient scrim (260pt)
                    VStack {
                        Spacer()
                        RFTheme.scrimBottom.frame(height: 260)
                    }
                    .allowsHitTesting(false)

                    // Top bar: Channel tabs (Home) or Back button (Series / Fullscreen)
                    VStack {
                        if isSeriesMode || isFullscreen {
                            HStack {
                                Button {
                                    if isFullscreen { toggleFullscreen(false) }
                                    else {
                                        guard !isSettlingSwipe else { return }
                                        isSettlingSwipe = true
                                        player.pause()
                                        withAnimation(.easeOut(duration: 0.20)) {
                                            swipeBackOffsetX = geo.size.width
                                        }
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) {
                                            isSettlingSwipe = false
                                            warmStandbyTask?.cancel()
                                            warmStandbyTask = nil
                                            cancelSeekDrag()
                                            deck.shutdownAll()
                                            onClose?()
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "chevron.left")
                                            .font(.system(size: 16, weight: .semibold))
                                        Text("返回")
                                            .font(.system(size: 14))
                                    }
                                    .foregroundColor(RFTheme.text)
                                    .frame(minWidth: 64, minHeight: 44, alignment: .leading)
                                    .padding(.leading, isFullscreen ? max(max(geo.safeAreaInsets.leading, RFTheme.windowSafeAreaInsets.left), 20) : 14)
                                }
                                Spacer()
                            }
                            .padding(.top, topBarPadding(geo))
                            .background(RFTheme.scrimTop)
                        } else {
                            homeTopChannelBar
                                .padding(.top, topBarPadding(geo) + 4)
                                .background(RFTheme.scrimTop)
                        }
                        Spacer()
                    }

                    // Landscape video fullscreen pill button (positioned right below the horizontal video frame, matching Android MainActivity.layoutFullScreenButton)
                    let effectiveVideoSize: CGSize = player.videoSize.width > 1 ? player.videoSize : (initialVideoSize ?? .zero)
                    let showLandscapeBtn: Bool = !isFullscreen && (player.isLandscapeVideo || (effectiveVideoSize.width > effectiveVideoSize.height * 1.05 && effectiveVideoSize.width > 1))
                    if showLandscapeBtn {
                        let vw = max(effectiveVideoSize.width, 1)
                        let vh = max(effectiveVideoSize.height, 1)
                        let renderedH = min(geo.size.height, geo.size.width * (vh / vw))
                        let btnTop = (geo.size.height + renderedH) / 2 + 4
                        VStack {
                            Button { toggleFullscreen(true) } label: {
                                HStack(spacing: 4) {
                                    FullscreenBracketsIcon()
                                        .stroke(RFTheme.text, style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                                        .frame(width: 14, height: 14)
                                    Text("全屏")
                                        .font(.system(size: 12))
                                }
                                .foregroundColor(RFTheme.text)
                                .padding(.horizontal, 8)
                                .frame(minWidth: 64, minHeight: 28, maxHeight: 28)
                                .background(Color.white.opacity(0.20))
                                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.20), lineWidth: 1))
                                .cornerRadius(14)
                                .frame(width: 88, height: 48)
                                .contentShape(Rectangle())
                            }
                            .padding(.top, max(0, min(geo.size.height - 140, btnTop)))
                            Spacer()
                        }
                        .offset(x: swipeOffsetX, y: swipeOffsetY)
                    }

                    // Center pause arrow / loading spinner / status box
                    centerOverlays

                    let winSafe = RFTheme.windowSafeAreaInsets
                    let fsBottom = max(max(geo.safeAreaInsets.bottom, winSafe.bottom), 21)
                    let seriesBottom = max(max(geo.safeAreaInsets.bottom, winSafe.bottom), 16) + 8
                    let fsLead = max(max(geo.safeAreaInsets.leading, winSafe.left), 20)
                    let fsTrail = max(max(geo.safeAreaInsets.trailing, winSafe.right), 20)
                    let railBottom: CGFloat = isFullscreen ? (fsBottom + 58) : (isSeriesMode ? (seriesBottom + 102) : 100)

                    // Right action rail (Speed, Quality, Favorite)
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            rightActionRail
                                .padding(.trailing, isFullscreen ? fsTrail : 5)
                                .padding(.bottom, railBottom)
                        }
                    }
                    .offset(x: swipeOffsetX, y: swipeOffsetY)

                    // Bottom info block (Title, Meta, Pill)
                    VStack {
                        Spacer()
                        HStack {
                            bottomInfoBlock
                                .padding(.leading, isFullscreen ? fsLead : 16)
                                .padding(.trailing, isFullscreen ? (fsTrail + 72) : 62)
                                .padding(.bottom, isFullscreen ? (fsBottom + 54) : (isSeriesMode ? (seriesBottom + 44) : 30))
                            Spacer(minLength: 0)
                        }
                    }
                    .offset(x: swipeOffsetX, y: swipeOffsetY)

                    // Bottom Progress Bar (Docked 1pt line on Home, raised in Series & Fullscreen to clear Home Indicator)
                    VStack {
                        Spacer()
                        progressBarView(width: geo.size.width, sideInset: isFullscreen ? max(fsLead, fsTrail) : 16)
                            .padding(.bottom, isFullscreen ? (fsBottom + 10) : (isSeriesMode ? seriesBottom : 0))
                    }
                    .offset(x: swipeOffsetX, y: swipeOffsetY)
                    .zIndex(10)

                    // Floating Speed / Quality Popup (positioned directly above each corresponding button)
                    if showSpeedPopup || showQualityPopup {
                        let popupBottom: CGFloat = showSpeedPopup ? (railBottom + 166) : (railBottom + 112)
                        VStack {
                            Spacer()
                            HStack {
                                Spacer()
                                choicePopupBar
                                    .padding(.trailing, isFullscreen ? fsTrail : 12)
                                    .padding(.bottom, popupBottom)
                            }
                        }
                        .transition(.opacity)
                    }
                }

                // Episode & Intro Bottom Sheets (topmost zIndex above progress bar & extending over bottom nav on Home)
                let sheetExtraBottom: CGFloat = (!isSeriesMode && !isFullscreen) ? (52 + RFTheme.windowSafeAreaInsets.bottom) : 0

                if showEpisodeSheet {
                    Color.black.opacity(0.60)
                        .ignoresSafeArea()
                        .padding(.bottom, -sheetExtraBottom)
                        .onTapGesture {
                            withAnimation(.easeIn(duration: 0.20)) { showEpisodeSheet = false }
                            player.resume()
                        }
                        .transition(.opacity)
                        .zIndex(39)

                    VStack {
                        Spacer()
                        episodeSheetCard(height: geo.size.height * (isFullscreen ? 0.65 : 0.50) + sheetExtraBottom)
                    }
                    .padding(.bottom, -sheetExtraBottom)
                    .transition(.move(edge: .bottom))
                    .zIndex(40)
                }

                // Intro / Related Works Bottom Sheet (top edge sits at vertical center of landscape video)
                if showIntroSheet, let drama = currentDrama {
                    Color.black.opacity(0.55)
                        .ignoresSafeArea()
                        .padding(.bottom, -sheetExtraBottom)
                        .onTapGesture {
                            withAnimation(.easeIn(duration: 0.20)) { showIntroSheet = false }
                            player.resume()
                        }
                        .transition(.opacity)
                        .zIndex(39)

                    VStack {
                        Spacer()
                        introSheetCard(drama: drama, height: geo.size.height * 0.50 + sheetExtraBottom)
                    }
                    .padding(.bottom, -sheetExtraBottom)
                    .transition(.move(edge: .bottom))
                    .zIndex(40)
                }
            }
            .shadow(color: swipeBackOffsetX > 0 ? Color.black.opacity(0.45) : .clear, radius: 12, x: -4, y: 0)
            .offset(x: swipeBackOffsetX)
        }
        .ignoresSafeArea(.container, edges: (isSeriesMode || isFullscreen) ? .all : .top)
        .sheet(item: $navPublisher) { creator in
            PublisherView(creator: creator)
                .environmentObject(app)
        }
        .sheet(isPresented: Binding(get: { navRightsKeyword != nil }, set: { if !$0 { navRightsKeyword = nil } })) {
            if let kw = navRightsKeyword {
                RightsView(keyword: kw)
                    .environmentObject(app)
            }
        }
        .onAppear {
            deck.first.onEpisodeFinished = { handleEpisodeFinished() }
            deck.second.onEpisodeFinished = { handleEpisodeFinished() }
            if isSeriesMode {
                if let d = initialDrama {
                    currentDrama = d
                    Task { await openSeriesDrama(d, wantedEp: initialEpisodeIndex, wantedStartMs: initialStartMs) }
                }
            } else {
                app.onHomeNavSeekBegin = { beginExternalRelativeSeek() }
                app.onHomeNavSeekChange = { dx, w in updateExternalRelativeSeek(deltaX: dx, width: w) }
                app.onHomeNavSeekEnd = { dx, w in endExternalRelativeSeek(deltaX: dx, width: w) }
                app.onHomeNavSeekCancel = { cancelSeekDrag() }
                Task { await ensureFeedLoaded(for: channelIndex) }
            }
        }
        .onDisappear {
            cancelSeekDrag()
            if !isSeriesMode {
                app.isPlayerGestureActive = false
                app.isModalSheetOpen = false
                app.onHomeNavSeekBegin = nil
                app.onHomeNavSeekChange = nil
                app.onHomeNavSeekEnd = nil
                app.onHomeNavSeekCancel = nil
            }
            warmStandbyTask?.cancel()
            warmStandbyTask = nil
            if isFullscreen { toggleFullscreen(false) }
            deck.shutdownAll()
        }
        .onChange(of: showIntroSheet) { _ in
            if !isSeriesMode { app.isModalSheetOpen = showIntroSheet || showEpisodeSheet }
        }
        .onChange(of: showEpisodeSheet) { _ in
            if !isSeriesMode { app.isModalSheetOpen = showIntroSheet || showEpisodeSheet }
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active {
                cancelSeekDrag()
                if !isSeriesMode { app.isPlayerGestureActive = false }
            }
        }
        .onChange(of: isTabActive) { active in
            if !isSeriesMode {
                if active { player.resume() }
                else {
                    cancelSeekDrag()
                    app.isPlayerGestureActive = false
                    warmStandbyTask?.cancel()
                    warmStandbyTask = nil
                    showSpeedPopup = false; showQualityPopup = false
                    deck.first.pause()
                    deck.second.pause()
                }
            }
        }
        .onChange(of: deck.active.isReadyToPlay) { ready in
            if ready && deck.active.isLayerReadyForDisplay { transitionCoverImage = nil }
        }
        .onChange(of: deck.active.isLayerReadyForDisplay) { ready in
            if ready && deck.active.isReadyToPlay { transitionCoverImage = nil }
        }
        .onChange(of: deck.active.isError) { failed in
            if failed { transitionCoverImage = nil }
        }
    }

    // MARK: - Subviews

    private func topBarPadding(_ geo: GeometryProxy) -> CGFloat {
        let inset = max(geo.safeAreaInsets.top, RFTheme.windowTopSafeArea)
        return inset > 0 ? inset + 2 : 10
    }

    private var homeTopChannelBar: some View {
        HStack(spacing: 0) {
            ForEach(0..<channels.count, id: \.self) { idx in
                Button { switchChannel(idx) } label: {
                    VStack(spacing: 4) {
                        Text(channels[idx].name)
                            .font(.system(size: 16, weight: channelIndex == idx ? .bold : .regular))
                            .foregroundColor(channelIndex == idx ? .white : RFTheme.topTabIdle)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(channelIndex == idx ? RFTheme.accent : Color.clear)
                            .frame(width: 18, height: 2.5)
                    }
                    .frame(maxWidth: .infinity, minHeight: 40)
                }
            }
        }
        .padding(.horizontal, 56)
        .padding(.top, 4)
        .padding(.bottom, 10)
    }

    private var centerOverlays: some View {
        ZStack {
            if player.showSpinner {
                ProgressView()
                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                    .scaleEffect(1.3)
            }
            if let st = player.statusText, !st.isEmpty {
                Text(st)
                    .font(.system(size: 14))
                    .foregroundColor(RFTheme.text)
                    .multilineTextAlignment(.center)
                    .padding(16)
                    .frame(maxWidth: 300)
                    .background(RFTheme.statusBg)
                    .cornerRadius(10)
                    .offset(y: player.isError ? 0 : 76)
                    .onTapGesture {
                        if player.isError { player.retryCurrent() }
                    }
            }
            if !player.isPlaying && !player.isLoading && !player.isError && !showEpisodeSheet && !showIntroSheet
                && (!isSeriesMode || player.currentSource != nil)
                && swipeOffsetY == 0 && swipeOffsetX == 0 && swipeBackOffsetX == 0 && !isSettlingSwipe && lockedSwipeAxis == 0 {
                Text("▶")
                    .font(.system(size: 54))
                    .foregroundColor(RFTheme.playArrow)
                    .onTapGesture { player.togglePlay() }
            }
        }
    }

    private var rightActionRail: some View {
        VStack(spacing: 6) {
            // Speed
            Button {
                showQualityPopup = false
                showSpeedPopup.toggle()
            } label: {
                Text(RFTheme.speedLabel(player.speed))
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(RFTheme.text)
                    .frame(width: 50, height: 48)
            }
            // Quality
            Button {
                showSpeedPopup = false
                showQualityPopup.toggle()
            } label: {
                Text(player.currentSource?.definition ?? "\(RedfruitStore.shared.preferredQuality)P")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(RFTheme.text)
                    .frame(width: 50, height: 48)
            }
            // Favorite Star
            Button {
                if let sid = currentDrama?.seriesId {
                    Task { await app.toggleFavorite(seriesId: sid) }
                }
            } label: {
                let isFav = currentDrama.map { app.favoriteIds.contains($0.seriesId) } ?? false
                Text("★")
                    .font(.system(size: 26))
                    .foregroundColor(isFav ? RFTheme.gold : RFTheme.text)
                    .frame(width: 50, height: 48)
            }
        }
    }

    private var bottomInfoBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let drama = currentDrama {
                Button { openIntro(for: drama) } label: {
                    Text(drama.title)
                        .font(.system(size: 19, weight: .bold))
                        .foregroundColor(RFTheme.text)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                let epCount = max(currentDetail?.episodeCount ?? 0, drama.episodeCount)
                let heatStr = (currentDetail?.heat.isEmpty == false ? currentDetail!.heat : drama.heat)
                let metaText = epCount > 0
                    ? (heatStr.isEmpty ? "共 \(epCount) 集" : "共 \(epCount) 集 · 热度 \(heatStr)")
                    : heatStr
                if !metaText.isEmpty {
                    Text(metaText)
                        .font(.system(size: 13))
                        .foregroundColor(RFTheme.textDim)
                        .padding(.top, 6)
                }

                Button {
                    if isSeriesMode {
                        player.pause()
                        withAnimation(.easeOut(duration: 0.24)) {
                            showEpisodeSheet = true
                        }
                        if currentDetail == nil, let d = currentDrama {
                            Task { await ensureCurrentDetailLoaded(for: d) }
                        }
                    } else {
                        let resumePos = player.currentMs
                        let vSize = player.videoSize.width > 1 ? player.videoSize : nil
                        saveSessionHomeProgress()
                        player.pause()
                        app.openSeries(drama, startEpisode: currentEpisodeIndex, startMs: resumePos > 300 ? resumePos : nil, videoSize: vSize)
                    }
                } label: {
                    let pillTitle = isSeriesMode
                        ? "选集 · 第 \(currentEpisodeIndex) 集 / 共 \(max(epCount, currentEpisodeIndex)) 集"
                        : "观看全集"
                    Text(pillTitle)
                        .font(.system(size: 13))
                        .foregroundColor(RFTheme.text)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.20))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.20), lineWidth: 1))
                        .cornerRadius(16)
                }
                .padding(.top, 12)
            }
        }
    }

    private func progressBarView(width: CGFloat, sideInset: CGFloat = 16) -> some View {
        let frac: Double = {
            if isDraggingSeek { return dragSeekFraction }
            guard player.durationMs > 0 else { return 0 }
            return min(max(Double(player.currentMs) / Double(player.durationMs), 0), 1)
        }()
        let barW = (isSeriesMode || isFullscreen) ? max(1, width - sideInset * 2) : max(1, width)
        let previewMs = Int64(Double(max(player.durationMs, 0)) * frac)
        let thumbCenterX = max(56, min(barW - 56, barW * frac))
        let touchH: CGFloat = (isSeriesMode || isFullscreen) ? 36 : 24
        return ZStack(alignment: .bottomLeading) {
            if isDraggingSeek && player.durationMs > 0 {
                VStack(spacing: 6) {
                    if let thumb = seekThumbImage {
                        Image(uiImage: thumb)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 84, height: 112)
                            .clipped()
                            .cornerRadius(8)
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.28), lineWidth: 1))
                            .shadow(color: .black.opacity(0.55), radius: 6, y: 2)
                    }
                    Text("\(RFTheme.clock(previewMs)) / \(RFTheme.clock(player.durationMs))")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(RFTheme.statusBg)
                        .cornerRadius(12)
                }
                .position(x: thumbCenterX, y: seekThumbImage != nil ? -72 : -22)
                .allowsHitTesting(false)
            }

            // Compact touch target above the bar; horizontal drags on the bottom nav below are bridged via AppState (matching Android PlayerRootLayout)
            Color.clear.frame(width: barW, height: touchH)
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.white.opacity(0.20))
                    .frame(width: barW, height: isDraggingSeek ? 4 : 1.5)
                Rectangle()
                    .fill(RFTheme.accent)
                    .frame(width: barW * frac, height: isDraggingSeek ? 4 : 1.5)
                Circle()
                    .fill(RFTheme.accent)
                    .frame(width: isDraggingSeek ? 14 : 8, height: isDraggingSeek ? 14 : 8)
                    .offset(x: max(0, min(barW - (isDraggingSeek ? 14 : 8), barW * frac - (isDraggingSeek ? 7 : 4))))
            }
            .padding(.bottom, isFullscreen ? 14 : (isSeriesMode ? 8 : 2))
        }
        .frame(width: barW, height: touchH, alignment: .bottomLeading)
        .contentShape(Rectangle())
        .highPriorityGesture(
            DragGesture(minimumDistance: 4)
                .onChanged { val in
                    // Ignore vertical system home-indicator swipe-up gestures to prevent stray seek preview on app switch
                    if !isDraggingSeek && abs(val.translation.height) > abs(val.translation.width) && abs(val.translation.height) > 6 {
                        return
                    }
                    if !isDraggingSeek {
                        isDraggingSeek = true
                        if !isSeriesMode { app.isPlayerGestureActive = true }
                        player.beginSeek()
                    }
                    let nextFrac = min(max(val.location.x / barW, 0), 1)
                    if abs(nextFrac - dragSeekFraction) >= 0.005 || seekThumbImage == nil {
                        requestSeekThumbnail(fraction: nextFrac)
                    }
                    dragSeekFraction = nextFrac
                }
                .onEnded { val in
                    guard isDraggingSeek else { return }
                    let finalFrac = min(max(val.location.x / barW, 0), 1)
                    dragSeekFraction = finalFrac
                    player.seek(toFraction: finalFrac)
                    isDraggingSeek = false
                    if !isSeriesMode { app.isPlayerGestureActive = false }
                    seekThumbTask?.cancel()
                    seekThumbTask = nil
                    latestSeekSec = -1
                    lastDecodedSeekSec = -1
                    seekThumbImage = nil
                }
        )
    }

    private func beginExternalRelativeSeek() {
        guard !isSeriesMode && isTabActive && !showEpisodeSheet && !showIntroSheet && player.durationMs > 0 else { return }
        externalSeekStartFraction = min(max(Double(player.currentMs) / Double(player.durationMs), 0), 1)
        dragSeekFraction = externalSeekStartFraction
        if !isDraggingSeek {
            isDraggingSeek = true
            player.beginSeek()
        }
        requestSeekThumbnail(fraction: dragSeekFraction)
    }

    private func updateExternalRelativeSeek(deltaX: CGFloat, width: CGFloat) {
        guard isDraggingSeek && width > 0 else { return }
        let nextFrac = min(max(externalSeekStartFraction + Double(deltaX / width), 0), 1)
        if abs(nextFrac - dragSeekFraction) >= 0.005 || seekThumbImage == nil {
            requestSeekThumbnail(fraction: nextFrac)
        }
        dragSeekFraction = nextFrac
    }

    private func endExternalRelativeSeek(deltaX: CGFloat, width: CGFloat) {
        guard isDraggingSeek else { return }
        let finalFrac = width > 0
            ? min(max(externalSeekStartFraction + Double(deltaX / width), 0), 1)
            : dragSeekFraction
        dragSeekFraction = finalFrac
        player.seek(toFraction: finalFrac)
        isDraggingSeek = false
        seekThumbTask?.cancel()
        seekThumbTask = nil
        latestSeekSec = -1
        lastDecodedSeekSec = -1
        seekThumbImage = nil
    }

    private func cancelSeekDrag() {
        if isDraggingSeek {
            isDraggingSeek = false
            player.cancelSeek()
        }
        if !isSeriesMode { app.isPlayerGestureActive = false }
        seekThumbTask?.cancel()
        seekThumbTask = nil
        latestSeekSec = -1
        lastDecodedSeekSec = -1
        seekThumbImage = nil
    }

    private func requestSeekThumbnail(fraction: Double) {
        guard player.durationMs > 0, let asset = player.player.currentItem?.asset else { return }
        latestSeekSec = Double(player.durationMs) / 1000.0 * fraction
        guard seekThumbTask == nil else { return }
        seekThumbTask = Task {
            defer { seekThumbTask = nil }
            while isDraggingSeek && !Task.isCancelled {
                let targetSec = latestSeekSec
                if targetSec < 0 || abs(targetSec - lastDecodedSeekSec) < 0.25 {
                    try? await Task.sleep(nanoseconds: 35_000_000)
                    continue
                }
                lastDecodedSeekSec = targetSec
                let img = await FirstFrameCache.shared.generateSeekThumbnail(asset: asset, atSeconds: targetSec)
                if !Task.isCancelled && isDraggingSeek, let img = img {
                    seekThumbImage = img
                }
            }
        }
    }

    private var choicePopupBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                if showSpeedPopup {
                    ForEach(speedChoices, id: \.self) { sp in
                        let selected = abs(player.speed - sp) < 0.01
                        Button {
                            player.setSpeed(sp)
                            showSpeedPopup = false
                        } label: {
                            Text(RFTheme.speedLabel(sp))
                                .font(.system(size: 14, weight: selected ? .bold : .regular))
                                .foregroundColor(selected ? RFTheme.epSelectedText : RFTheme.text)
                                .frame(width: 62, height: 48)
                        }
                    }
                } else if showQualityPopup {
                    let unique = Dictionary(grouping: player.availableSources, by: { $0.quality })
                        .compactMap { (_, list) in PlaybackPolicy.choose(all: list, preferred: list.first?.quality ?? 720) }
                        .sorted { $0.quality < $1.quality }
                    ForEach(unique, id: \.quality) { src in
                        let selected = player.currentSource?.quality == src.quality
                        Button {
                            RedfruitStore.shared.preferredQuality = src.quality
                            player.switchQuality(src)
                            showQualityPopup = false
                        } label: {
                            Text(src.definition)
                                .font(.system(size: 14, weight: selected ? .bold : .regular))
                                .foregroundColor(selected ? RFTheme.epSelectedText : RFTheme.text)
                                .frame(width: 62, height: 48)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
        }
        .frame(height: 64)
        .background(RFTheme.popupBg)
        .cornerRadius(14)
        .shadow(color: .black.opacity(0.45), radius: 8, y: 4)
    }

    private func episodeSheetCard(height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            let sheetTitle = currentDetail?.title.isEmpty == false ? currentDetail!.title : (currentDrama?.title ?? "选集")
            let totalCnt = max(currentDetail?.episodeCount ?? 0, currentDrama?.episodeCount ?? 0)
            HStack {
                Text(totalCnt > 0 ? "\(sheetTitle) · 共 \(totalCnt) 集" : sheetTitle)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(RFTheme.text)
                    .lineLimit(1)
                Spacer()
                Button {
                    withAnimation(.easeIn(duration: 0.20)) { showEpisodeSheet = false }
                    player.resume()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(RFTheme.textDim)
                        .frame(width: 30, height: 30)
                }
            }

            if let detail = currentDetail, !detail.episodes.isEmpty {
                ScrollView {
                    let cols = Array(repeating: GridItem(.flexible(), spacing: 8), count: 5)
                    LazyVGrid(columns: cols, spacing: 8) {
                        ForEach(detail.episodes) { ep in
                            let isCurrent = ep.index == currentEpisodeIndex
                            Button {
                                guard ep.playable else { return }
                                withAnimation(.easeIn(duration: 0.20)) { showEpisodeSheet = false }
                                currentEpisodeIndex = ep.index
                                player.loadEpisode(seriesId: detail.seriesId, episode: ep, episodeCount: detail.episodeCount, startMs: 0, autoPlay: true)
                                warmNextPreload()
                            } label: {
                                Text("\(ep.index)")
                                    .font(.system(size: 14, weight: isCurrent ? .bold : .regular))
                                    .foregroundColor(isCurrent ? RFTheme.epSelectedText : RFTheme.text)
                                    .frame(maxWidth: .infinity, minHeight: 46)
                                    .background(isCurrent ? RFTheme.epSelectedBg : RFTheme.panelUp)
                                    .cornerRadius(8)
                                    .opacity(ep.playable ? 1.0 : 0.35)
                            }
                            .disabled(!ep.playable)
                        }
                    }
                    .padding(.bottom, 20)
                }
            } else if detailLoading {
                Spacer()
                HStack {
                    Spacer()
                    VStack(spacing: 10) {
                        ProgressView().tint(.white)
                        Text("正在加载选集列表…")
                            .font(.system(size: 13))
                            .foregroundColor(RFTheme.textDim)
                    }
                    Spacer()
                }
                Spacer()
            } else {
                Spacer()
                HStack {
                    Spacer()
                    Button {
                        if let d = currentDrama {
                            Task { await ensureCurrentDetailLoaded(for: d) }
                        }
                    } label: {
                        Text("\(detailError ?? "选集列表暂不可用") · 点击重试")
                            .font(.system(size: 13))
                            .foregroundColor(RFTheme.textDim)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(RFTheme.panelUp)
                            .cornerRadius(10)
                    }
                    Spacer()
                }
                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(RFTheme.sheetBg)
        .clipShape(RoundedCornerShape(radius: 18, corners: [.topLeft, .topRight]))
    }

    private func adjacentPreviewInfo(direction: Int) -> (seriesId: String, vid: String, preferResume: Bool, cover: String, title: String, subtitle: String)? {
        if isSeriesMode {
            guard let detail = currentDetail else { return nil }
            let targetEp = direction > 0
                ? detail.episodes.first(where: { $0.index > currentEpisodeIndex && $0.playable })
                : detail.episodes.last(where: { $0.index < currentEpisodeIndex && $0.playable })
            guard let ep = targetEp else { return nil }
            let cover = detail.cover.isEmpty ? (currentDrama?.cover ?? "") : detail.cover
            return (detail.seriesId, ep.vid, false, cover, detail.title, "第 \(ep.index) 集 / 共 \(detail.episodeCount) 集")
        } else {
            let list = feedDramas[channelIndex] ?? []
            let targetIdx = (feedIndex[channelIndex] ?? 0) + direction
            guard targetIdx >= 0, targetIdx < list.count else { return nil }
            let d = list[targetIdx]
            let saved = sessionHomeProgress[d.seriesId]
            let resolvedVid = (saved?.vid.isEmpty == false) ? saved!.vid : d.firstVid
            let hasResume = (saved?.positionMs ?? 0) > 1500
            let sub = d.episodeCount > 0 ? (d.heat.isEmpty ? "共 \(d.episodeCount) 集" : "共 \(d.episodeCount) 集 · 热度 \(d.heat)") : d.heat
            return (d.seriesId, resolvedVid, hasResume, d.cover, d.title, sub)
        }
    }

    private func swipeFallbackPreviewPage(seriesId: String, vid: String, preferResume: Bool, title: String, subtitle: String, size: CGSize, safeBottom: CGFloat) -> some View {
        let k = "v:\(seriesId):\(vid):\(preferResume)"
        let previewFrame = (dragTargetKey == k) ? dragCachedImage : cachedPreviewImage(seriesId: seriesId, vid: vid, preferResume: preferResume, memoryOnly: true)
        return ZStack {
            RFTheme.bg
            if let frame = previewFrame {
                Image(uiImage: frame)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size.width, height: size.height)
            } else {
                ProgressView()
                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                    .scaleEffect(1.2)
            }
            swipeMetadataOverlay(seriesId: seriesId, title: title, subtitle: subtitle, size: size, safeBottom: safeBottom)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private func swipeMetadataOverlay(seriesId: String, title: String, subtitle: String, size: CGSize, safeBottom: CGFloat) -> some View {
        let saved = !isSeriesMode ? sessionHomeProgress[seriesId] : nil
        let progressFrac: CGFloat = {
            guard let s = saved, s.durationMs > 0, s.positionMs > 300 else { return 0 }
            return CGFloat(min(1.0, max(0.0, Double(s.positionMs) / Double(s.durationMs))))
        }()
        let isFav = app.favoriteIds.contains(seriesId)
        let speedLabel = RFTheme.speedLabel(RedfruitStore.shared.playbackSpeed)
        let qualityLabel = "\(RedfruitStore.shared.preferredQuality)P"
        let barW = isSeriesMode ? max(1, size.width - 32) : max(1, size.width)

        return ZStack {
            // Bottom gradient scrim (260pt, exact match with main overlay)
            VStack {
                Spacer()
                RFTheme.scrimBottom.frame(height: 260)
            }

            // Right action rail (exact match with rightActionRail)
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    VStack(spacing: 6) {
                        Text(speedLabel)
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(RFTheme.text)
                            .frame(width: 50, height: 48)
                        Text(qualityLabel)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(RFTheme.text)
                            .frame(width: 50, height: 48)
                        Text("★")
                            .font(.system(size: 26))
                            .foregroundColor(isFav ? RFTheme.gold : RFTheme.text)
                            .frame(width: 50, height: 48)
                    }
                    .padding(.trailing, 5)
                    .padding(.bottom, isSeriesMode ? 110 : 100)
                }
            }

            // Bottom info block (exact match with bottomInfoBlock)
            VStack {
                Spacer()
                HStack {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(title)
                            .font(.system(size: 19, weight: .bold))
                            .foregroundColor(RFTheme.text)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        if !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.system(size: 13))
                                .foregroundColor(RFTheme.textDim)
                                .padding(.top, 6)
                        }
                        Text(isSeriesMode ? "选集" : "观看全集")
                            .font(.system(size: 13))
                            .foregroundColor(RFTheme.text)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.20))
                            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.20), lineWidth: 1))
                            .cornerRadius(16)
                            .padding(.top, 12)
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, isFullscreen ? 164 : 62)
                    .padding(.bottom, isSeriesMode ? 48 : 30)
                    Spacer(minLength: 0)
                }
            }

            // Bottom progress bar (exact match with progressBarView)
            VStack {
                Spacer()
                ZStack(alignment: .bottomLeading) {
                    Color.clear.frame(width: barW, height: 56)
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(Color.white.opacity(0.20))
                            .frame(width: barW, height: 1.5)
                        Rectangle()
                            .fill(RFTheme.accent)
                            .frame(width: barW * progressFrac, height: 1.5)
                        Circle()
                            .fill(RFTheme.accent)
                            .frame(width: 8, height: 8)
                            .offset(x: max(0, min(barW - 8, barW * progressFrac - 4)))
                    }
                    .padding(.bottom, isFullscreen ? 14 : (isSeriesMode ? 8 : 2))
                }
                .frame(width: barW, height: 56, alignment: .bottomLeading)
                .padding(.bottom, isSeriesMode ? max(safeBottom, 8) : 0)
            }
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
    }

    private func introSheetCard(drama: Drama, height: CGFloat) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 14) {
                    RemotePosterImage(url: currentDetail?.cover.isEmpty == false ? currentDetail!.cover : drama.cover)
                        .frame(width: 100, height: 140)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(drama.title)
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(RFTheme.text)
                        let cnt = max(currentDetail?.episodeCount ?? 0, drama.episodeCount)
                        let heat = currentDetail?.heat.isEmpty == false ? currentDetail!.heat : drama.heat
                        Text(heat.isEmpty ? "共 \(cnt) 集" : "共 \(cnt) 集 · 热度 \(heat)")
                            .font(.system(size: 12))
                            .foregroundColor(RFTheme.textDim)
                    }
                    Spacer()
                }

                let introText = (currentDetail?.intro.isEmpty == false ? currentDetail!.intro : drama.intro)
                Text(introText.isEmpty ? "暂无简介" : introText)
                    .font(.system(size: 15))
                    .foregroundColor(RFTheme.text)
                    .lineSpacing(4)
                    .padding(.top, 18)

                // Creator / Publisher section
                let cpName = currentDetail?.copyrightName ?? ""
                Text(introCreator != nil ? (introCreator!.isAuthor ? "作者" : "出品方") : (cpName.isEmpty ? "出品方" : "出品方 · 版权署名"))
                    .font(.system(size: 12))
                    .foregroundColor(RFTheme.textDim)
                    .padding(.top, 22)

                Button {
                    if let c = introCreator {
                        withAnimation(.easeIn(duration: 0.20)) { showIntroSheet = false }
                        navPublisher = c
                    } else if !cpName.isEmpty {
                        withAnimation(.easeIn(duration: 0.20)) { showIntroSheet = false }
                        navRightsKeyword = cpName
                    }
                } label: {
                    HStack(spacing: 10) {
                        if let av = introCreator?.avatar, !av.isEmpty {
                            RemotePosterImage(url: av)
                                .frame(width: 38, height: 38)
                                .clipShape(Circle())
                        }
                        Text(introCreator?.name ?? (cpName.isEmpty ? "暂无出品方信息" : cpName))
                            .font(.system(size: 15))
                            .foregroundColor((introCreator != nil || !cpName.isEmpty) ? RFTheme.text : RFTheme.textDim)
                            .lineLimit(1)
                        Spacer()
                        if introCreator != nil || !cpName.isEmpty {
                            Text("›").font(.system(size: 18)).foregroundColor(RFTheme.textFaint)
                        }
                    }
                    .padding(.vertical, 8)
                }
                .padding(.top, 6)

                // Related Series
                if !introRelated.isEmpty {
                    Text("相关作品")
                        .font(.system(size: 12))
                        .foregroundColor(RFTheme.textDim)
                        .padding(.top, 22)
                        .padding(.bottom, 6)
                    ForEach(introRelated) { rel in
                        Button {
                            if rel.comingSoon {
                                app.showToast("\(rel.title) 还未上架")
                            } else {
                                withAnimation(.easeIn(duration: 0.20)) { showIntroSheet = false }
                                let d = Drama(seriesId: rel.seriesId, title: rel.title, cover: rel.cover, episodeCount: rel.episodeCount)
                                if isSeriesMode {
                                    currentDrama = d
                                    Task { await openSeriesDrama(d, wantedEp: 1) }
                                } else {
                                    app.openSeries(d, startEpisode: 1)
                                }
                            }
                        } label: {
                            HStack(spacing: 10) {
                                RemotePosterImage(url: rel.cover)
                                    .frame(width: 46, height: 62)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(rel.title)
                                        .font(.system(size: 14))
                                        .foregroundColor(RFTheme.text)
                                        .lineLimit(1)
                                    Text(rel.comingSoon ? "即将上架" : (rel.label.isEmpty ? "共 \(rel.episodeCount) 集" : "\(rel.label) · 共 \(rel.episodeCount) 集"))
                                        .font(.system(size: 12))
                                        .foregroundColor(RFTheme.textDim)
                                }
                                Spacer()
                                if rel.comingSoon {
                                    Text("预约").font(.system(size: 12)).foregroundColor(RFTheme.gold)
                                } else {
                                    Text("›").font(.system(size: 16)).foregroundColor(RFTheme.textFaint)
                                }
                            }
                            .padding(.vertical, 8)
                            .opacity(rel.comingSoon ? 0.75 : 1.0)
                        }
                    }
                }
            }
            .padding(18)
            .padding(.bottom, max(RFTheme.windowSafeAreaInsets.bottom, 12))
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(RFTheme.sheetBg)
        .clipShape(RoundedCornerShape(radius: 18, corners: [.topLeft, .topRight]))
    }

    // MARK: - Actions & Feed Logic

    private func cachedPreviewImage(seriesId: String, vid: String, preferResume: Bool, memoryOnly: Bool = false) -> UIImage? {
        if preferResume, let resumeImg = FirstFrameCache.shared.cachedResumeImage(seriesId: seriesId, vid: vid, memoryOnly: memoryOnly) {
            return resumeImg
        }
        return FirstFrameCache.shared.cachedImage(seriesId: seriesId, vid: vid, memoryOnly: memoryOnly)
    }

    private func cachedPreviewImage(for drama: Drama, memoryOnly: Bool = false) -> UIImage? {
        let saved = sessionHomeProgress[drama.seriesId]
        let targetVid = (saved?.vid.isEmpty == false) ? saved!.vid : drama.firstVid
        let preferResume = (saved?.positionMs ?? 0) > 1500
        if let hit = cachedPreviewImage(seriesId: drama.seriesId, vid: targetVid, preferResume: preferResume, memoryOnly: memoryOnly) {
            return hit
        }
        if targetVid != drama.firstVid {
            return FirstFrameCache.shared.cachedImage(seriesId: drama.seriesId, vid: drama.firstVid, memoryOnly: memoryOnly)
        }
        return nil
    }

    private func switchChannel(_ idx: Int) {
        guard !isSettlingSwipe, idx != channelIndex, (0...2).contains(idx) else { return }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            commitChannelSwipeSynchronously(idx)
        }
    }

    private func saveSessionHomeProgress() {
        guard !isSeriesMode, let drama = currentDrama else { return }
        guard player.durationMs > 0, player.currentMs > 300 else { return }
        sessionHomeProgress[drama.seriesId] = LocalProgress(
            episodeIndex: currentEpisodeIndex,
            positionMs: player.currentMs,
            durationMs: player.durationMs,
            vid: player.currentVid.isEmpty ? drama.firstVid : player.currentVid,
            timestampMs: Int64(Date().timeIntervalSince1970 * 1000)
        )
    }

    private func commitChannelSwipeSynchronously(_ idx: Int) {
        guard idx != channelIndex, (0...2).contains(idx) else { return }
        saveSessionHomeProgress()
        warmStandbyTask?.cancel()
        warmStandbyTask = nil
        deck.standby.loadTask?.cancel()
        deck.standby.cleanupPlayback()
        channelIndex = idx
        RedfruitStore.shared.homeChannelIndex = idx
        if let list = feedDramas[idx], !list.isEmpty {
            let pos = min(feedIndex[idx] ?? 0, list.count - 1)
            let d = list[pos]
            let saved = sessionHomeProgress[d.seriesId]
            player.prepareForTransition(
                initialPositionMs: (saved?.positionMs ?? 0) > 300 ? (saved?.positionMs ?? 0) : 0,
                initialDurationMs: saved?.durationMs ?? 0
            )
            transitionCoverImage = cachedPreviewImage(for: d)
            currentDrama = d
            currentDetail = nil
            detailError = nil
        } else {
            player.prepareForTransition()
            transitionCoverImage = nil
            currentDrama = nil
            currentDetail = nil
            detailError = nil
        }
        Task { await ensureFeedLoaded(for: idx) }
    }

    private func ensureFeedLoaded(for chIdx: Int) async {
        if let list = feedDramas[chIdx], !list.isEmpty {
            guard chIdx == channelIndex else { return }
            let pos = min(feedIndex[chIdx] ?? 0, list.count - 1)
            await openSeriesDrama(list[pos], wantedEp: nil)
            return
        }
        guard !loadingFeedChannels.contains(chIdx) else { return }
        loadingFeedChannels.insert(chIdx)
        defer { loadingFeedChannels.remove(chIdx) }
        do {
            let reg = try await RedfruitApi.ensureRegistered(app.account)
            if reg != app.account { app.account = reg }
            let chId = channels[chIdx].id
            let hist = RedfruitStore.shared.loadRecommendationHistory(uid: app.account.uid, channelIndex: chIdx)
            let isFirstColdStart = !hasLoadedAnyFeedChannel
            hasLoadedAnyFeedChannel = true
            let ctx = FeedContext(
                filterIds: hist.series, sessionUuid: UUID().uuidString,
                firstScreenImpressions: Array(hist.exposed.suffix(20)), latestImpressions: Array(hist.series.suffix(10)),
                refreshType: isFirstColdStart ? 3 : 8, coldStart: true, lastViewSeriesId: hist.last_series
            )
            let page = try await RedfruitApi.feed(state: app.account, channel: chId, offset: 0, context: ctx)
            let seenBefore = Set(hist.series)
            let unseen = page.dramas.filter { !seenBefore.contains($0.seriesId) }
            let seen = page.dramas.filter { seenBefore.contains($0.seriesId) }
            let orderedDramas = unseen.isEmpty ? page.dramas : (unseen + seen)
            feedDramas[chIdx] = orderedDramas
            feedOffset[chIdx] = page.nextOffset
            feedSession[chIdx] = page.sessionId
            feedCellId[chIdx] = page.cellId
            feedPlanId[chIdx] = page.planId
            feedIndex[chIdx] = 0
            if chIdx == channelIndex, let first = orderedDramas.first {
                await openSeriesDrama(first, wantedEp: nil)
            }
        } catch {
            if chIdx == channelIndex {
                app.showToast("推荐加载失败：\(error.localizedDescription)")
            }
        }
    }

    private func loadMoreFeedIfNeeded(for chIdx: Int) {
        let list = feedDramas[chIdx] ?? []
        let cur = feedIndex[chIdx] ?? 0
        guard cur + 3 >= list.count, !loadingFeedChannels.contains(chIdx) else { return }
        Task {
            loadingFeedChannels.insert(chIdx)
            defer { loadingFeedChannels.remove(chIdx) }
            let chId = channels[chIdx].id
            if let page = try? await RedfruitApi.feed(
                state: app.account, channel: chId,
                offset: feedOffset[chIdx] ?? list.count,
                sessionId: feedSession[chIdx] ?? "",
                cellId: feedCellId[chIdx] ?? "",
                planId: feedPlanId[chIdx] ?? ""
            ) {
                var existing = feedDramas[chIdx] ?? []
                let seen = Set(existing.map(\.seriesId))
                for d in page.dramas where !seen.contains(d.seriesId) { existing.append(d) }
                feedDramas[chIdx] = existing
                feedOffset[chIdx] = page.nextOffset
                if !page.sessionId.isEmpty { feedSession[chIdx] = page.sessionId }
            }
        }
    }

    private func ensureCurrentDetailLoaded(for drama: Drama) async {
        guard detailLoadSeriesId != drama.seriesId else { return }
        detailLoadSeriesId = drama.seriesId
        detailLoading = true
        detailError = nil
        defer {
            if detailLoadSeriesId == drama.seriesId {
                detailLoadSeriesId = ""
                detailLoading = false
            }
        }
        do {
            let detail = try await app.cachedDetail(seriesId: drama.seriesId)
            if currentDrama?.seriesId == drama.seriesId {
                currentDetail = detail
            }
        } catch {
            if currentDrama?.seriesId == drama.seriesId {
                detailError = error.localizedDescription
            }
        }
    }

    private func warmNextPreload() {
        let state = app.account
        let quality = RedfruitStore.shared.preferredQuality
        let uid = state.uid.isEmpty ? "guest" : state.uid

        let targetSeriesId: String
        let knownDetail: Detail?
        let epIdx: Int
        let fallbackVid: String
        let coverUrl: String
        let startMs: Int64

        if isSeriesMode {
            guard let detail = currentDetail,
                  let nextEp = detail.episodes.first(where: { $0.index > currentEpisodeIndex && $0.playable }) else { return }
            targetSeriesId = detail.seriesId
            knownDetail = detail
            epIdx = nextEp.index
            fallbackVid = nextEp.vid
            coverUrl = ""
            startMs = 0
            if let next2 = detail.episodes.first(where: { $0.index > nextEp.index && $0.playable }) {
                PreloadManager.shared.warm(
                    state: state, seriesId: detail.seriesId, knownDetail: detail,
                    episodeIndex: next2.index, fallbackVid: next2.vid, quality: quality
                )
            }
        } else {
            let list = feedDramas[channelIndex] ?? []
            let nextIdx = (feedIndex[channelIndex] ?? 0) + 1
            guard nextIdx < list.count else { return }
            let nextDrama = list[nextIdx]
            let saved = sessionHomeProgress[nextDrama.seriesId]
            targetSeriesId = nextDrama.seriesId
            knownDetail = nil
            epIdx = saved?.episodeIndex ?? 1
            fallbackVid = nextDrama.firstVid
            coverUrl = nextDrama.cover
            startMs = saved?.positionMs ?? 0
            if nextIdx + 1 < list.count {
                let d2 = list[nextIdx + 1]
                let saved2 = sessionHomeProgress[d2.seriesId]
                PreloadManager.shared.warm(
                    state: state, seriesId: d2.seriesId, knownDetail: nil,
                    episodeIndex: saved2?.episodeIndex ?? 1, fallbackVid: d2.firstVid,
                    quality: quality, coverUrl: d2.cover
                )
            }
        }

        PreloadManager.shared.warm(
            state: state,
            seriesId: targetSeriesId,
            knownDetail: knownDetail,
            episodeIndex: epIdx,
            fallbackVid: fallbackVid,
            quality: quality,
            coverUrl: coverUrl
        )

        // Also pre-decode first frame into standby AVPlayer for seamless swipe handoff
        let expectedChannel = channelIndex
        warmStandbyTask?.cancel()
        warmStandbyTask = Task {
            if let prepared = await PreloadManager.shared.obtainIfStarted(
                uid: uid, seriesId: targetSeriesId, episodeIndex: epIdx, quality: quality
            ) {
                guard !Task.isCancelled else { return }
                if isSeriesMode {
                    guard prepared.detail.seriesId == currentDrama?.seriesId,
                          prepared.episode.index > currentEpisodeIndex else { return }
                    deck.standby.prewarmEpisode(
                        seriesId: prepared.detail.seriesId,
                        episode: prepared.episode,
                        episodeCount: prepared.detail.episodeCount,
                        startMs: 0,
                        preloaded: prepared
                    )
                } else {
                    guard expectedChannel == channelIndex else { return }
                    let list = feedDramas[channelIndex] ?? []
                    let nextIdx = (feedIndex[channelIndex] ?? 0) + 1
                    guard nextIdx < list.count, list[nextIdx].seriesId == targetSeriesId else { return }
                    deck.standby.prewarmEpisode(
                        seriesId: prepared.detail.seriesId,
                        episode: prepared.episode,
                        episodeCount: prepared.detail.episodeCount,
                        startMs: startMs,
                        preloaded: prepared
                    )
                }
            }
        }
    }

    private func recordRecommendationImpression(seriesId: String) {
        guard !isSeriesMode, !seriesId.isEmpty else { return }
        var hist = RedfruitStore.shared.loadRecommendationHistory(uid: app.account.uid, channelIndex: channelIndex)
        hist.series.removeAll { $0 == seriesId }
        hist.series.append(seriesId)
        hist.exposed.removeAll { $0 == seriesId }
        hist.exposed.append(seriesId)
        hist.last_series = seriesId
        RedfruitStore.shared.saveRecommendationHistory(hist, uid: app.account.uid, channelIndex: channelIndex)
    }

    private var isPlaybackActiveNow: Bool {
        isSeriesMode || (app.selectedTab == 0 && app.activeSeriesDrama == nil)
    }

    private func openSeriesDrama(_ drama: Drama, wantedEp: Int?, wantedStartMs: Int64? = nil) async {
        currentDrama = drama
        currentDetail = nil
        detailError = nil
        recordRecommendationImpression(seriesId: drama.seriesId)
        let uid = app.account.uid.isEmpty ? "guest" : app.account.uid
        // In Home feed mode, newly pushed dramas always start from 0s (ep 1); only in-session revisits resume from sessionHomeProgress.
        let saved = isSeriesMode
            ? RedfruitStore.shared.loadProgress(uid: uid, seriesId: drama.seriesId)
            : sessionHomeProgress[drama.seriesId]
        let targetIndex = wantedEp ?? saved?.episodeIndex ?? 1
        let preferredQ = RedfruitStore.shared.preferredQuality
        func resolvedStartMs(forEpisodeIdx epIdx: Int) -> Int64 {
            if let explicit = wantedStartMs, explicit > 300 { return explicit }
            if saved?.episodeIndex == epIdx && wantedEp == nil { return saved?.positionMs ?? 0 }
            return 0
        }

        // 0. Instant seamless swap if standby AVPlayer already pre-decoded this drama
        if wantedStartMs == nil && deck.standbyMatches(seriesId: drama.seriesId, vid: drama.firstVid, checkVid: false) {
            if let hit = PreloadManager.shared.peek(uid: uid, seriesId: drama.seriesId, episodeIndex: targetIndex, quality: preferredQ) {
                currentDetail = hit.detail
                currentEpisodeIndex = hit.episode.index
            } else {
                currentEpisodeIndex = targetIndex
                Task { await ensureCurrentDetailLoaded(for: drama) }
            }
            deck.swapToStandby(speed: RedfruitStore.shared.playbackSpeed, autoPlay: isPlaybackActiveNow)
            warmNextPreload()
            return
        }

        // 1. Check PreloadManager first for instant handoff
        if let hit = PreloadManager.shared.peek(uid: uid, seriesId: drama.seriesId, episodeIndex: targetIndex, quality: preferredQ) {
            currentDetail = hit.detail
            currentEpisodeIndex = hit.episode.index
            let startMs = resolvedStartMs(forEpisodeIdx: hit.episode.index)
            player.loadEpisode(
                seriesId: hit.detail.seriesId,
                episode: hit.episode,
                episodeCount: hit.detail.episodeCount,
                startMs: startMs,
                autoPlay: isPlaybackActiveNow,
                preloaded: hit
            )
            warmNextPreload()
            return
        }

        // 2. Normal detail fetch
        detailLoadSeriesId = drama.seriesId
        detailLoading = true
        do {
            let detail = try await app.cachedDetail(seriesId: drama.seriesId)
            if detailLoadSeriesId == drama.seriesId { detailLoadSeriesId = ""; detailLoading = false }
            if currentDrama?.seriesId != drama.seriesId { return }
            currentDetail = detail
            let ep = PlaybackPolicy.available(detail.episodes, wantedIndex: targetIndex)
                ?? Episode(index: max(1, targetIndex), vid: drama.firstVid)
            guard !ep.vid.isEmpty else {
                app.showToast("该剧暂无可播分集")
                return
            }
            currentEpisodeIndex = ep.index
            let startMs = resolvedStartMs(forEpisodeIdx: ep.index)
            player.loadEpisode(
                seriesId: detail.seriesId,
                episode: ep,
                episodeCount: detail.episodeCount,
                startMs: startMs,
                autoPlay: isPlaybackActiveNow
            )
            warmNextPreload()
        } catch {
            if detailLoadSeriesId == drama.seriesId { detailLoadSeriesId = ""; detailLoading = false }
            guard currentDrama?.seriesId == drama.seriesId else { return }
            detailError = error.localizedDescription
            if !drama.firstVid.isEmpty {
                let ep = Episode(index: max(1, targetIndex), vid: drama.firstVid)
                currentEpisodeIndex = ep.index
                let startMs = resolvedStartMs(forEpisodeIdx: ep.index)
                player.loadEpisode(
                    seriesId: drama.seriesId,
                    episode: ep,
                    episodeCount: max(drama.episodeCount, 1),
                    startMs: startMs,
                    autoPlay: isPlaybackActiveNow
                )
                warmNextPreload()
            } else {
                app.showToast("剧集详情加载失败：\(error.localizedDescription)")
            }
        }
    }

    private func commitSwipeSynchronously(direction: Int) {
        if isSeriesMode {
            guard let detail = currentDetail else { return }
            let targetEp = direction > 0
                ? detail.episodes.first(where: { $0.index > currentEpisodeIndex && $0.playable })
                : detail.episodes.last(where: { $0.index < currentEpisodeIndex && $0.playable })
            guard let ep = targetEp else {
                app.showToast(direction > 0 ? "已是最后一集" : "已是第一集")
                return
            }
            currentEpisodeIndex = ep.index
            if direction > 0 && deck.standbyMatches(seriesId: detail.seriesId, vid: ep.vid, checkVid: true) {
                transitionCoverImage = nil
                deck.swapToStandby(speed: RedfruitStore.shared.playbackSpeed)
            } else {
                transitionCoverImage = cachedPreviewImage(seriesId: detail.seriesId, vid: ep.vid, preferResume: false)
                player.prepareForTransition()
                player.loadEpisode(seriesId: detail.seriesId, episode: ep, episodeCount: detail.episodeCount, startMs: 0, autoPlay: true)
            }
            warmNextPreload()
        } else {
            saveSessionHomeProgress()
            let list = feedDramas[channelIndex] ?? []
            let targetIdx = (feedIndex[channelIndex] ?? 0) + direction
            guard targetIdx >= 0, targetIdx < list.count else {
                if direction > 0 { loadMoreFeedIfNeeded(for: channelIndex) }
                return
            }
            feedIndex[channelIndex] = targetIdx
            if direction > 0 { loadMoreFeedIfNeeded(for: channelIndex) }
            let nextDrama = list[targetIdx]
            currentDrama = nextDrama
            currentDetail = nil
            detailError = nil

            let uid = app.account.uid.isEmpty ? "guest" : app.account.uid
            let saved = sessionHomeProgress[nextDrama.seriesId]
            let targetIndex = saved?.episodeIndex ?? 1
            let preferredQ = RedfruitStore.shared.preferredQuality

            if direction > 0 && deck.standbyMatches(seriesId: nextDrama.seriesId, vid: nextDrama.firstVid, checkVid: false) {
                recordRecommendationImpression(seriesId: nextDrama.seriesId)
                transitionCoverImage = nil
                if let hit = PreloadManager.shared.peek(uid: uid, seriesId: nextDrama.seriesId, episodeIndex: targetIndex, quality: preferredQ) {
                    currentDetail = hit.detail
                    currentEpisodeIndex = hit.episode.index
                } else {
                    currentEpisodeIndex = targetIndex
                    Task { await ensureCurrentDetailLoaded(for: nextDrama) }
                }
                deck.swapToStandby(speed: RedfruitStore.shared.playbackSpeed, autoPlay: isPlaybackActiveNow)
                warmNextPreload()
            } else {
                currentEpisodeIndex = targetIndex
                transitionCoverImage = cachedPreviewImage(for: nextDrama)
                player.prepareForTransition(
                    initialPositionMs: (saved?.positionMs ?? 0) > 300 ? (saved?.positionMs ?? 0) : 0,
                    initialDurationMs: saved?.durationMs ?? 0
                )
                Task { await openSeriesDrama(nextDrama, wantedEp: nil) }
            }
        }
    }

    private func stepForward() {
        if isSeriesMode {
            guard let detail = currentDetail,
                  let next = detail.episodes.first(where: { $0.index > currentEpisodeIndex && $0.playable }) else {
                app.showToast("已是最后一集")
                return
            }
            currentEpisodeIndex = next.index
            if deck.standbyMatches(seriesId: detail.seriesId, vid: next.vid) {
                deck.swapToStandby(speed: RedfruitStore.shared.playbackSpeed)
            } else {
                player.loadEpisode(seriesId: detail.seriesId, episode: next, episodeCount: detail.episodeCount, startMs: 0, autoPlay: true)
            }
            warmNextPreload()
        } else {
            let list = feedDramas[channelIndex] ?? []
            let nextIdx = (feedIndex[channelIndex] ?? 0) + 1
            guard nextIdx < list.count else {
                loadMoreFeedIfNeeded(for: channelIndex)
                return
            }
            feedIndex[channelIndex] = nextIdx
            loadMoreFeedIfNeeded(for: channelIndex)
            Task { await openSeriesDrama(list[nextIdx], wantedEp: nil) }
        }
    }

    private func stepBackward() {
        if isSeriesMode {
            guard let detail = currentDetail,
                  let prev = detail.episodes.last(where: { $0.index < currentEpisodeIndex && $0.playable }) else {
                app.showToast("已是第一集")
                return
            }
            currentEpisodeIndex = prev.index
            player.loadEpisode(seriesId: detail.seriesId, episode: prev, episodeCount: detail.episodeCount, startMs: 0, autoPlay: true)
            warmNextPreload()
        } else {
            let list = feedDramas[channelIndex] ?? []
            let prevIdx = (feedIndex[channelIndex] ?? 0) - 1
            guard prevIdx >= 0, prevIdx < list.count else { return }
            feedIndex[channelIndex] = prevIdx
            Task { await openSeriesDrama(list[prevIdx], wantedEp: nil) }
        }
    }

    private func handleEpisodeFinished() {
        if let detail = currentDetail,
           let next = detail.episodes.first(where: { $0.index > currentEpisodeIndex && $0.playable }) {
            if !isSeriesMode, let drama = currentDrama {
                guard isPlaybackActiveNow else { return }
                let vSize = player.videoSize.width > 0 && player.videoSize.height > 0 ? player.videoSize : nil
                player.pause()
                player.seek(toFraction: 0)
                saveSessionHomeProgress()
                app.openSeries(drama, startEpisode: next.index, startMs: 0, videoSize: vSize)
            } else {
                currentEpisodeIndex = next.index
                player.loadEpisode(seriesId: detail.seriesId, episode: next, episodeCount: detail.episodeCount, startMs: 0, autoPlay: true)
                warmNextPreload()
            }
        } else if !isSeriesMode {
            guard isPlaybackActiveNow else { return }
            stepForward()
        }
    }

    private func openIntro(for drama: Drama) {
        player.pause()
        introCreator = nil
        introRelated = []
        withAnimation(.easeOut(duration: 0.24)) {
            showIntroSheet = true
        }
        Task {
            async let c = RedfruitApi.creatorForSeries(state: app.account, seriesId: drama.seriesId)
            async let r = RedfruitApi.relatedSeries(state: app.account, seriesId: drama.seriesId)
            introCreator = await c
            introRelated = await r
        }
    }

    private func toggleFullscreen(_ enable: Bool) {
        isFullscreen = enable
        app.isFullscreen = enable
        OrientationManager.shared.setLandscape(enable)
    }
}

struct FullscreenBracketsIcon: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24.0
        let sy = rect.height / 24.0
        var p = Path()
        // Top-left: M8,3 H3 V8
        p.move(to: CGPoint(x: 8 * sx, y: 3 * sy))
        p.addLine(to: CGPoint(x: 3 * sx, y: 3 * sy))
        p.addLine(to: CGPoint(x: 3 * sx, y: 8 * sy))
        // Top-right: M16,3 H21 V8
        p.move(to: CGPoint(x: 16 * sx, y: 3 * sy))
        p.addLine(to: CGPoint(x: 21 * sx, y: 3 * sy))
        p.addLine(to: CGPoint(x: 21 * sx, y: 8 * sy))
        // Bottom-left: M3,16 V21 H8
        p.move(to: CGPoint(x: 3 * sx, y: 16 * sy))
        p.addLine(to: CGPoint(x: 3 * sx, y: 21 * sy))
        p.addLine(to: CGPoint(x: 8 * sx, y: 21 * sy))
        // Bottom-right: M16,21 H21 V16
        p.move(to: CGPoint(x: 16 * sx, y: 21 * sy))
        p.addLine(to: CGPoint(x: 21 * sx, y: 21 * sy))
        p.addLine(to: CGPoint(x: 21 * sx, y: 16 * sy))
        return p
    }
}

struct RoundedCornerShape: Shape {
    var radius: CGFloat
    var corners: UIRectCorner
    func path(in rect: CGRect) -> Path {
        Path(UIBezierPath(roundedRect: rect, byRoundingCorners: corners, cornerRadii: CGSize(width: radius, height: radius)).cgPath)
    }
}
