import SwiftUI
import WebKit

// MARK: - Left-Edge Swipe Back Gesture

private struct EdgeSwipeBackModifier: ViewModifier {
    let action: () -> Void
    @State private var dragX: CGFloat = 0
    @State private var trackingEdge: Bool = false

    func body(content: Content) -> some View {
        content
            .offset(x: dragX)
            .simultaneousGesture(
                DragGesture(minimumDistance: 12, coordinateSpace: .global)
                    .onChanged { val in
                        if !trackingEdge {
                            if val.startLocation.x < 32
                                && val.translation.width > 0
                                && abs(val.translation.width) > abs(val.translation.height) * 1.15 {
                                trackingEdge = true
                            } else {
                                return
                            }
                        }
                        dragX = max(0, val.translation.width)
                    }
                    .onEnded { val in
                        guard trackingEdge else { return }
                        trackingEdge = false
                        let dx = val.translation.width
                        let vx = val.predictedEndTranslation.width - dx
                        if dx > 64 || (dx > 22 && vx > 180) {
                            dragX = 0
                            action()
                        } else {
                            withAnimation(.easeOut(duration: 0.16)) {
                                dragX = 0
                            }
                        }
                    }
            )
    }
}

extension View {
    func edgeSwipeBack(action: @escaping () -> Void) -> some View {
        modifier(EdgeSwipeBackModifier(action: action))
    }
}

// MARK: - LoginView (QR Code + WebView Fallback)

struct LoginView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var useWebMode: Bool = false
    @State private var qrImage: UIImage?
    @State private var qrTitle: String = "请使用红果App扫码登录"
    @State private var qrDesc: String = ""
    @State private var statusText: String = "正在获取二维码…"
    @State private var pollTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 6) {
                Button { dismiss() } label: {
                    Text("‹")
                        .font(.system(size: 26))
                        .foregroundColor(RFTheme.text)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                Text("登录红果账号")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(RFTheme.text)
                Spacer()
            }
            .padding(.top, 12)
            .padding(.horizontal, 8)

            if useWebMode {
                LoginWebView { cookies in
                    Task { await completeLogin(cookies: cookies) }
                }
                .background(Color.white)
            } else {
                Spacer()
                VStack(spacing: 0) {
                    ZStack {
                        Color.white
                        if let img = qrImage {
                            Image(uiImage: img)
                                .resizable()
                                .interpolation(.none)
                                .scaledToFit()
                                .padding(8)
                        } else {
                            ProgressView().tint(.gray)
                        }
                    }
                    .frame(width: 236, height: 236)
                    .cornerRadius(8)

                    Text(qrTitle)
                        .font(.system(size: 15))
                        .foregroundColor(RFTheme.text)
                        .padding(.top, 18)

                    if !qrDesc.isEmpty {
                        Text(qrDesc)
                            .font(.system(size: 12))
                            .foregroundColor(RFTheme.textFaint)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 30)
                            .padding(.top, 8)
                    }
                }
                Spacer()
            }

            // Status hint
            Button {
                if !useWebMode { startQrFlow() }
            } label: {
                Text(statusText)
                    .font(.system(size: 12))
                    .foregroundColor(RFTheme.textDim)
                    .padding(.vertical, 8)
            }

            // Bottom dual buttons
            HStack(spacing: 10) {
                Button {
                    useWebMode = false
                    startQrFlow()
                } label: {
                    Text("刷新二维码")
                        .font(.system(size: 13))
                        .foregroundColor(RFTheme.text)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color.white.opacity(0.20))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.20), lineWidth: 1))
                        .cornerRadius(16)
                }

                Button {
                    pollTask?.cancel()
                    useWebMode = true
                    statusText = "在下方网页里登录，成功后会自动返回"
                } label: {
                    Text("改用网页登录")
                        .font(.system(size: 13))
                        .foregroundColor(RFTheme.textDim)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color.white.opacity(0.20))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.20), lineWidth: 1))
                        .cornerRadius(16)
                }
            }
            .padding(12)
        }
        .background(RFTheme.bg.ignoresSafeArea())
        .edgeSwipeBack { dismiss() }
        .onAppear { startQrFlow() }
        .onDisappear { pollTask?.cancel() }
    }

    private func startQrFlow() {
        pollTask?.cancel()
        qrImage = nil
        statusText = "正在获取二维码…"
        pollTask = Task {
            do {
                let payload = try await RedfruitApi.getLoginQrCode()
                if Task.isCancelled { return }
                qrTitle = payload.title
                qrDesc = payload.desc
                let cleaned = payload.qrBase64.replacingOccurrences(of: #"^data:image/[^;]+;base64,"#, with: "", options: .regularExpression)
                if let d = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters), let img = UIImage(data: d) {
                    qrImage = img
                    statusText = "等待扫码…"
                } else {
                    statusText = "二维码解析失败 · 点此刷新"
                    return
                }

                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_600_000_000)
                    if Task.isCancelled { return }
                    do {
                        let st = try await RedfruitApi.pollLoginQrCode(token: payload.token)
                        switch st {
                        case .waiting: break
                        case .scanned: statusText = "已扫码，请在手机上确认"
                        case .expired:
                            statusText = "二维码已过期 · 点此刷新"
                            return
                        case .confirmed(let cookies):
                            statusText = "已确认，正在校验账号…"
                            await completeLogin(cookies: cookies)
                            return
                        }
                    } catch {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                    }
                }
            } catch {
                if !Task.isCancelled {
                    statusText = "\(error.localizedDescription) · 点此重试"
                }
            }
        }
    }

    private func completeLogin(cookies: [String: String]) async {
        do {
            let next = try await RedfruitApi.verifyAccount(state: app.account, cookies: cookies)
            app.finishLogin(next)
            dismiss()
        } catch {
            statusText = "\(error.localizedDescription) · 点此重试"
        }
    }
}

struct LoginWebView: UIViewRepresentable {
    let onCapturedCookies: ([String: String]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCapturedCookies: onCapturedCookies) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.customUserAgent = DeviceProfile.uaWebView
        wv.navigationDelegate = context.coordinator
        if let url = URL(string: "https://hongguoduanju.com/") {
            wv.load(URLRequest(url: url))
        }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onCapturedCookies: ([String: String]) -> Void
        private var captured = false
        init(onCapturedCookies: @escaping ([String: String]) -> Void) { self.onCapturedCookies = onCapturedCookies }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url, let host = url.host?.lowercased(), url.scheme == "https" {
                let allowed = host.hasSuffix("hongguoduanju.com") || host.hasSuffix("douyin.com") || host.hasSuffix("bytedance.com")
                decisionHandler(allowed ? .allow : .cancel)
                return
            }
            decisionHandler(.cancel)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !captured else { return }
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self = self, !self.captured else { return }
                var map = [String: String]()
                for c in cookies { map[c.name] = c.value }
                if !(map["sessionid"] ?? "").isEmpty || !(map["sessionid_ss"] ?? "").isEmpty {
                    self.captured = true
                    self.onCapturedCookies(map)
                }
            }
        }
    }
}

// MARK: - PublisherView (Creator / Brand Page)

struct PublisherView: View {
    let creator: CreatorInfo
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var profile: CreatorInfo?
    @State private var works: [RelatedItem] = []
    @State private var offset: Int = 0
    @State private var sessionId: String = ""
    @State private var hasMore: Bool = false
    @State private var loading: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { dismiss() } label: {
                    Text("‹").font(.system(size: 26)).foregroundColor(RFTheme.text).padding(.horizontal, 10)
                }
                Text((profile?.isAuthor ?? creator.isAuthor) ? "作者主页" : "出品方主页")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(RFTheme.text)
                Spacer()
            }
            .padding(.top, 12)
            .padding(.bottom, 6)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // Header
                    HStack(alignment: .top, spacing: 14) {
                        let av = profile?.avatar.isEmpty == false ? profile!.avatar : creator.avatar
                        if !av.isEmpty {
                            RemotePosterImage(url: av)
                                .frame(width: 64, height: 64)
                                .clipShape(Circle())
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            Text(profile?.name.isEmpty == false ? profile!.name : creator.name)
                                .font(.system(size: 21, weight: .bold))
                                .foregroundColor(RFTheme.text)
                                .lineLimit(2)
                            let intro = profile?.intro.isEmpty == false ? profile!.intro : creator.intro
                            Text(intro.isEmpty ? (creator.isAuthor ? "红果短剧创作者" : "红果短剧出品方") : intro)
                                .font(.system(size: 12))
                                .foregroundColor(RFTheme.textDim)
                                .lineLimit(3)
                        }
                        Spacer()
                    }
                    .padding(20)

                    HStack(spacing: 8) {
                        Text(creator.isAuthor ? "作者作品" : "出品方作品")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundColor(RFTheme.text)
                        Text("\(works.count) 部")
                            .font(.system(size: 12))
                            .foregroundColor(RFTheme.textDim)
                        Spacer()
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 10)

                    if works.isEmpty && !loading {
                        Text("暂无已确认归属的作品")
                            .font(.system(size: 13))
                            .foregroundColor(RFTheme.textFaint)
                            .padding(24)
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(works) { item in
                                Button {
                                    if item.comingSoon {
                                        app.showToast("作品尚未上架")
                                    } else {
                                        dismiss()
                                        app.openSeries(Drama(seriesId: item.seriesId, title: item.title, cover: item.cover, episodeCount: item.episodeCount))
                                    }
                                } label: {
                                    HStack(alignment: .top, spacing: 12) {
                                        RemotePosterImage(url: item.cover)
                                            .frame(width: 72, height: 100)
                                        VStack(alignment: .leading, spacing: 8) {
                                            Text(item.title)
                                                .font(.system(size: 16))
                                                .foregroundColor(RFTheme.text)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                            Text(item.comingSoon ? "即将上架" : (item.episodeCount > 0 ? "共 \(item.episodeCount) 集" : "短剧作品"))
                                                .font(.system(size: 12))
                                                .foregroundColor(RFTheme.textDim)
                                        }
                                        Spacer()
                                    }
                                    .padding(12)
                                    .opacity(item.comingSoon ? 0.7 : 1.0)
                                }
                            }
                        }
                        if hasMore {
                            Button("加载更多作品") { Task { await loadMore() } }
                                .font(.system(size: 13))
                                .foregroundColor(RFTheme.text)
                                .frame(maxWidth: .infinity)
                                .padding(16)
                        }
                    }
                    if loading { ProgressView().tint(.white).frame(maxWidth: .infinity).padding(16) }
                }
            }
        }
        .background(RFTheme.bg.ignoresSafeArea())
        .edgeSwipeBack { dismiss() }
        .task { await loadInitial() }
    }

    private func loadInitial() async {
        loading = true
        defer { loading = false }
        if !creator.userId.isEmpty {
            async let p = RedfruitApi.creatorProfile(state: app.account, userId: creator.userId)
            async let w = RedfruitApi.creatorWorks(state: app.account, userId: creator.userId, offset: 0)
            profile = await p
            let page = await w
            works = page.items
            offset = page.nextOffset
            hasMore = page.hasMore
            sessionId = page.sessionId
        }
        if works.isEmpty && !creator.name.isEmpty {
            if let res = try? await RedfruitApi.search(state: app.account, keyword: creator.name, offset: 0) {
                works = res.dramas.map { RelatedItem(seriesId: $0.seriesId, title: $0.title, cover: $0.cover, episodeCount: $0.episodeCount, label: "", comingSoon: false, cpId: "") }
            }
        }
    }

    private func loadMore() async {
        guard !creator.userId.isEmpty, hasMore, !loading else { return }
        loading = true
        defer { loading = false }
        let page = await RedfruitApi.creatorWorks(state: app.account, userId: creator.userId, offset: offset, sessionId: sessionId)
        works.append(contentsOf: page.items)
        offset = page.nextOffset
        hasMore = page.hasMore
        sessionId = page.sessionId
    }
}

// MARK: - RightsView (Copyright Attribution Search List)

struct RightsView: View {
    let keyword: String
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var items: [Drama] = []
    @State private var offset: Int = 0
    @State private var hasMore: Bool = false
    @State private var loading: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button { dismiss() } label: {
                    Text("‹").font(.system(size: 26)).foregroundColor(RFTheme.text).padding(.horizontal, 10)
                }
                Text(keyword.isEmpty ? "作品" : keyword)
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(RFTheme.text)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.top, 12)

            Text("按署名检索的作品")
                .font(.system(size: 12))
                .foregroundColor(RFTheme.textFaint)
                .padding(.horizontal, 18)
                .padding(.bottom, 6)

            if items.isEmpty && !loading {
                Spacer()
                Text("没有找到「\(keyword)」的作品")
                    .font(.system(size: 14))
                    .foregroundColor(RFTheme.textDim)
                    .frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { idx, drama in
                            Button {
                                dismiss()
                                app.openSeries(drama)
                            } label: {
                                HStack(alignment: .top, spacing: 12) {
                                    RemotePosterImage(url: drama.cover)
                                        .frame(width: 72, height: 100)
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text(drama.title)
                                            .font(.system(size: 16))
                                            .foregroundColor(RFTheme.text)
                                            .lineLimit(2)
                                        Text(drama.episodeCount > 0 ? "共 \(drama.episodeCount) 集" : "短剧作品")
                                            .font(.system(size: 12))
                                            .foregroundColor(RFTheme.textDim)
                                    }
                                    Spacer()
                                }
                                .padding(12)
                            }
                            .onAppear {
                                if idx + 3 >= items.count && hasMore && !loading {
                                    Task { await loadMore() }
                                }
                            }
                        }
                        if loading { ProgressView().tint(.white).padding(16) }
                    }
                }
            }
        }
        .background(RFTheme.bg.ignoresSafeArea())
        .edgeSwipeBack { dismiss() }
        .task { await loadMore() }
    }

    private func loadMore() async {
        guard !keyword.isEmpty, !loading else { return }
        loading = true
        defer { loading = false }
        if let page = try? await RedfruitApi.search(state: app.account, keyword: keyword, offset: offset) {
            items.append(contentsOf: page.dramas)
            offset = page.nextOffset
            hasMore = page.hasMore
        }
    }
}
