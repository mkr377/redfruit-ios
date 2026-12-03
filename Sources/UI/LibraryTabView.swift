import SwiftUI

struct LibraryTabView: View {
    @EnvironmentObject private var app: AppState

    @State private var selectedSubTab: String = RedfruitStore.shared.libraryTab
    @State private var historyRows: [LibraryRow] = []
    @State private var favoriteRows: [LibraryRow] = []
    @State private var historyOffset: Int = 0
    @State private var favOffset: Int = 0
    @State private var historyHasMore: Bool = false
    @State private var favHasMore: Bool = false
    @State private var loading: Bool = false
    @State private var errorMsg: String? = nil
    @State private var showSettingsMenu: Bool = false
    @State private var cacheSizeText: String = "0 MB"

    private let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)

    var body: some View {
        VStack(spacing: 0) {
            // Top single-line account row
            HStack(spacing: 12) {
                Button {
                    if !app.account.isLoggedIn { app.showLoginSheet = true }
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(Color.white.opacity(0.15))
                                .overlay(Circle().stroke(Color.white.opacity(0.20), lineWidth: 1))
                            let initial = app.account.profile?.name.first.map(String.init) ?? "红"
                            Text(initial)
                                .font(.system(size: 18))
                                .foregroundColor(RFTheme.text)
                            if let av = app.account.profile?.avatar, !av.isEmpty {
                                RemotePosterImage(url: av)
                                    .clipShape(Circle())
                            }
                        }
                        .frame(width: 44, height: 44)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.account.isLoggedIn ? (app.account.profile?.name.isEmpty == false ? app.account.profile!.name : "红果用户") : "点击登录")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundColor(RFTheme.text)
                            Text(app.account.isLoggedIn ? "UID \(app.account.uid)" : "登录后同步收藏和观看历史")
                                .font(.system(size: 11))
                                .foregroundColor(RFTheme.textFaint)
                        }
                        Spacer()
                    }
                }

                Button {
                    cacheSizeText = RedfruitStore.formatBytes(RedfruitStore.totalCacheBytes())
                    showSettingsMenu = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 19))
                        .foregroundColor(RFTheme.text)
                        .frame(width: 38, height: 38)
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, 12)
            .padding(.top, 14)
            .padding(.bottom, 10)

            // Sub-tabs: 观看历史 / 我的收藏
            HStack(spacing: 22) {
                subTabButton(title: "观看历史", key: "history")
                subTabButton(title: "我的收藏", key: "favorites")
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 6)

            // Content
            if !app.account.isLoggedIn {
                Spacer()
                Button("登录后查看观看历史和收藏 · 点击登录") {
                    app.showLoginSheet = true
                }
                .font(.system(size: 14))
                .foregroundColor(RFTheme.textDim)
                Spacer()
            } else if let err = errorMsg, currentRows.isEmpty {
                Spacer()
                Button("\(err) · 点击重试") {
                    Task { await reload(reset: true) }
                }
                .font(.system(size: 14))
                .foregroundColor(RFTheme.textDim)
                Spacer()
            } else if currentRows.isEmpty && !loading {
                Spacer()
                Text(selectedSubTab == "favorites" ? "还没有收藏的短剧" : "还没有观看记录")
                    .font(.system(size: 14))
                    .foregroundColor(RFTheme.textDim)
                Spacer()
            } else if selectedSubTab == "history" {
                historyListView
            } else {
                favoritesGridView
            }
        }
        .background(RFTheme.bg)
        .confirmationDialog("账号与缓存", isPresented: $showSettingsMenu, titleVisibility: .visible) {
            Button("清理缓存（\(cacheSizeText)）") {
                let cleared = RedfruitStore.clearAllCaches()
                app.showToast("已清理 \(RedfruitStore.formatBytes(cleared)) 缓存")
            }
            if app.account.isLoggedIn {
                Button("重新登录") { app.showLoginSheet = true }
                Button("退出登录", role: .destructive) {
                    historyRows = []
                    favoriteRows = []
                    app.logout()
                }
            } else {
                Button("登录红果账号") { app.showLoginSheet = true }
            }
        }
        .onAppear {
            if app.account.isLoggedIn {
                Task {
                    if (app.account.profile?.avatar ?? "").isEmpty || app.account.profile?.name == "红果用户" {
                        await app.refreshProfile()
                    }
                    await reload(reset: true)
                }
            }
        }
        .onChange(of: app.account.uid) { _ in
            if app.account.isLoggedIn {
                Task { await reload(reset: true) }
            } else {
                historyRows = []; favoriteRows = []
            }
        }
    }

    private var currentRows: [LibraryRow] {
        selectedSubTab == "favorites" ? favoriteRows : historyRows
    }

    private func subTabButton(title: String, key: String) -> some View {
        let active = selectedSubTab == key
        return Button {
            guard selectedSubTab != key else { return }
            selectedSubTab = key
            RedfruitStore.shared.libraryTab = key
            Task { await reload(reset: currentRows.isEmpty) }
        } label: {
            VStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 15, weight: active ? .bold : .regular))
                    .foregroundColor(active ? .white : RFTheme.textDim)
                RoundedRectangle(cornerRadius: 2)
                    .fill(active ? RFTheme.accent : Color.clear)
                    .frame(width: 20, height: 2.5)
            }
            .frame(height: 34)
        }
    }

    private var historyListView: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(historyRows.enumerated()), id: \.element.id) { idx, row in
                    Button {
                        let d = Drama(seriesId: row.seriesId, title: row.title, cover: row.cover, episodeCount: row.episodeCount, firstVid: row.vid)
                        app.openSeries(d, startEpisode: row.episodeIndex)
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            RemotePosterImage(url: row.cover)
                                .frame(width: 72, height: 100)
                            VStack(alignment: .leading, spacing: 8) {
                                Text(row.title)
                                    .font(.system(size: 16))
                                    .foregroundColor(RFTheme.text)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                let totalStr = row.episodeCount > 0 ? " / 共 \(row.episodeCount) 集" : ""
                                Text("看到第 \(row.episodeIndex) 集 · \(RFTheme.clock(row.positionMs))\(totalStr)")
                                    .font(.system(size: 12))
                                    .foregroundColor(RFTheme.textDim)
                            }
                            Spacer()
                        }
                        .padding(12)
                    }
                    .onAppear {
                        if idx + 4 >= historyRows.count && historyHasMore && !loading {
                            Task { await reload(reset: false) }
                        }
                    }
                }
                if loading { ProgressView().tint(.white).padding(16) }
            }
        }
        .refreshable { await reload(reset: true) }
    }

    private var favoritesGridView: some View {
        ScrollView {
            LazyVGrid(columns: gridColumns, spacing: 12) {
                ForEach(Array(favoriteRows.enumerated()), id: \.element.id) { idx, row in
                    Button {
                        let d = Drama(seriesId: row.seriesId, title: row.title, cover: row.cover, episodeCount: row.episodeCount, firstVid: row.vid)
                        app.openSeries(d, startEpisode: row.episodeIndex)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            GeometryReader { g in
                                ZStack(alignment: .bottomTrailing) {
                                    RemotePosterImage(url: row.cover)
                                        .frame(width: g.size.width, height: g.size.width * 4 / 3)
                                    let badge: String = {
                                        if row.episodeIndex >= 2 && row.episodeCount > 0 {
                                            return "第\(row.episodeIndex)/\(row.episodeCount)集"
                                        } else if row.episodeCount > 0 {
                                            return "全\(row.episodeCount)集"
                                        }
                                        return ""
                                    }()
                                    if !badge.isEmpty {
                                        Text(badge)
                                            .font(.system(size: 10))
                                            .foregroundColor(Color.white.opacity(0.93))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.black.opacity(0.667))
                                            .cornerRadius(6)
                                            .padding(5)
                                    }
                                }
                            }
                            .aspectRatio(3.0 / 4.0, contentMode: .fit)

                            Text(row.title)
                                .font(.system(size: 13))
                                .foregroundColor(RFTheme.text)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .frame(height: 36, alignment: .topLeading)
                        }
                    }
                    .onAppear {
                        if idx + 4 >= favoriteRows.count && favHasMore && !loading {
                            Task { await reload(reset: false) }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 16)
            if loading { ProgressView().tint(.white).padding(16) }
        }
        .refreshable { await reload(reset: true) }
    }

    private func reload(reset: Bool) async {
        guard app.account.isLoggedIn, !loading else { return }
        loading = true
        errorMsg = nil
        defer { loading = false }

        let isFav = selectedSubTab == "favorites"
        let off = reset ? 0 : (isFav ? favOffset : historyOffset)
        do {
            let page = try await RedfruitApi.library(state: app.account, favorites: isFav, offset: off, count: 20)
            let uid = app.account.uid
            let overlaid = page.rows.map { r -> LibraryRow in
                var copy = r
                if let lp = RedfruitStore.shared.loadProgress(uid: uid, seriesId: r.seriesId), lp.timestampMs >= r.lastReadStamp {
                    copy.episodeIndex = lp.episodeIndex
                    copy.positionMs = lp.positionMs
                    copy.durationMs = lp.durationMs
                    copy.lastReadStamp = lp.timestampMs
                }
                return copy
            }
            if isFav {
                if reset { favoriteRows = overlaid } else { favoriteRows.append(contentsOf: overlaid) }
                favOffset = page.nextOffset
                favHasMore = page.hasMore
            } else {
                if reset { historyRows = overlaid } else { historyRows.append(contentsOf: overlaid) }
                historyOffset = page.nextOffset
                historyHasMore = page.hasMore
            }
        } catch {
            errorMsg = error.localizedDescription
        }
    }
}
