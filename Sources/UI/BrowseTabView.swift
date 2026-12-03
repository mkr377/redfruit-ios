import SwiftUI

struct BrowseTabView: View {
    @EnvironmentObject private var app: AppState

    @State private var searchText: String = ""
    @State private var searchHistory: [String] = RedfruitStore.shared.searchHistory()
    @State private var inSearchMode: Bool = false
    @State private var searchStatus: String = ""
    @State private var searchResults: [Drama] = []
    @State private var searchOffset: Int = 0
    @State private var searchHasMore: Bool = false

    // 0=全部(16), 1=漫剧(36), 2=真人剧(39), 3=排行榜
    private let filters: [(name: String, channel: String)] = [("全部", "16"), ("漫剧", "36"), ("真人剧", "39"), ("排行榜", "rank")]
    @State private var selectedFilter: Int = 0
    @State private var dramas: [Drama] = []
    @State private var offset: Int = 0
    @State private var sessionId: String = ""
    @State private var cellId: String = ""
    @State private var planId: String = ""
    @State private var loading: Bool = false
    @State private var rankLoading: Bool = false
    @State private var rankError: String? = nil

    // Ranking state
    @State private var rankCategories: [RankCategory] = []
    @State private var selectedCatIdx: Int = 0
    @State private var selectedSubIdx: Int = 0
    @State private var selectedPanelId: String = ""
    @State private var selectedPanelLabel: String = "总榜"
    @State private var rankItems: [RankItem] = []
    @State private var rankOffset: Int = 0
    @State private var rankSessionId: String = ""
    @State private var rankHasMore: Bool = false
    @State private var showPanelPicker: Bool = false

    private let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)

    var body: some View {
        VStack(spacing: 0) {
            // Search bar
            HStack(spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14))
                        .foregroundColor(Color.white.opacity(0.55))
                    TextField("", text: $searchText, prompt: Text("搜索剧名，发现下一部好剧").foregroundColor(RFTheme.textFaint))
                        .font(.system(size: 14))
                        .foregroundColor(RFTheme.text)
                        .submitLabel(.search)
                        .onSubmit { submitSearch() }
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                            if inSearchMode { exitSearch() }
                        } label: {
                            Text("×")
                                .font(.system(size: 18))
                                .foregroundColor(RFTheme.textDim)
                                .frame(width: 28, height: 28)
                        }
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 6)
                .frame(height: 40)
                .background(RFTheme.panel)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.18), lineWidth: 1))
                .cornerRadius(10)

                Button("搜索") { submitSearch() }
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(RFTheme.accent)
                    .padding(.horizontal, 8)
                    .frame(height: 40)
            }
            .padding(.leading, 14)
            .padding(.trailing, 10)
            .padding(.top, 12)
            .padding(.bottom, 8)

            // Search history bar (non-search mode)
            if !inSearchMode && !searchHistory.isEmpty {
                HStack(spacing: 6) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(searchHistory, id: \.self) { term in
                                Button {
                                    searchText = term
                                    submitSearch()
                                } label: {
                                    Text(term)
                                        .font(.system(size: 12))
                                        .foregroundColor(RFTheme.textDim)
                                        .padding(.horizontal, 10)
                                        .frame(height: 26)
                                        .background(RFTheme.panel)
                                        .cornerRadius(14)
                                }
                            }
                        }
                    }
                    Button("清空") {
                        RedfruitStore.shared.clearSearchHistory()
                        searchHistory = []
                    }
                    .font(.system(size: 12))
                    .foregroundColor(RFTheme.textFaint)
                    .frame(height: 28)
                }
                .padding(.leading, 14)
                .padding(.trailing, 10)
                .padding(.bottom, 6)
            }

            if inSearchMode {
                // Search status bar
                HStack {
                    Text(searchStatus)
                        .font(.system(size: 12))
                        .foregroundColor(RFTheme.textDim)
                    Spacer()
                    Button("返回海报墙") { exitSearch() }
                        .font(.system(size: 12))
                        .foregroundColor(RFTheme.accent)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

                posterGrid(items: searchResults, onAppearItem: { idx in
                    if idx + 6 >= searchResults.count && searchHasMore && !loading {
                        Task { await loadMoreSearch() }
                    }
                })
            } else {
                // Filter chips bar
                HStack(spacing: 8) {
                    ForEach(0..<filters.count, id: \.self) { idx in
                        let active = selectedFilter == idx
                        Button {
                            guard selectedFilter != idx else { return }
                            selectedFilter = idx
                            if idx == 3 {
                                Task { await loadRanking(reset: true) }
                            } else {
                                Task { await loadPosterWall(reset: true) }
                            }
                        } label: {
                            Text(filters[idx].name)
                                .font(.system(size: 12, weight: active ? .bold : .regular))
                                .foregroundColor(active ? RFTheme.accent : RFTheme.textDim)
                                .padding(.horizontal, 12)
                                .frame(height: 28)
                                .background(active ? RFTheme.accent.opacity(0.18) : RFTheme.panel)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14)
                                        .stroke(active ? RFTheme.accent.opacity(0.40) : Color.clear, lineWidth: 1)
                                )
                                .cornerRadius(14)
                        }
                    }
                    Spacer()
                    Button(selectedFilter == 3 ? "刷新" : "换一批") {
                        if selectedFilter == 3 {
                            Task { await loadRanking(reset: true) }
                        } else {
                            Task { await loadPosterWall(reset: true) }
                        }
                    }
                    .font(.system(size: 12))
                    .foregroundColor(RFTheme.textDim)
                    .frame(height: 28)
                }
                .padding(.horizontal, 14)
                .padding(.top, 2)
                .padding(.bottom, 10)

                if selectedFilter == 3 {
                    rankingSection
                } else {
                    posterGrid(items: dramas, onAppearItem: { idx in
                        if idx + 6 >= dramas.count && !loading {
                            Task { await loadPosterWall(reset: false) }
                        }
                    })
                }
            }
        }
        .background(RFTheme.bg)
        .confirmationDialog("榜单筛选", isPresented: $showPanelPicker, titleVisibility: .visible) {
            Button("总榜（全部）") {
                selectedPanelId = ""
                selectedPanelLabel = "总榜"
                Task { await loadRankItems(reset: true) }
            }
            if let sub = currentRankSub {
                ForEach(sub.panelGroups) { g in
                    ForEach(g.options) { opt in
                        Button("\(g.name) · \(opt.name)") {
                            selectedPanelId = opt.id
                            selectedPanelLabel = opt.name
                            Task { await loadRankItems(reset: true) }
                        }
                    }
                }
            }
        }
        .task {
            if dramas.isEmpty {
                await loadPosterWall(reset: true)
            }
        }
    }

    private var currentRankSub: RankSub? {
        guard selectedCatIdx < rankCategories.count else { return nil }
        let subs = rankCategories[selectedCatIdx].subs
        guard selectedSubIdx < subs.count else { return nil }
        return subs[selectedSubIdx]
    }

    private var rankingSection: some View {
        VStack(spacing: 6) {
            if !rankCategories.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(0..<rankCategories.count, id: \.self) { i in
                            let active = selectedCatIdx == i
                            Button {
                                selectedCatIdx = i; selectedSubIdx = 0
                                selectedPanelId = ""; selectedPanelLabel = "总榜"
                                Task { await loadRankItems(reset: true) }
                            } label: {
                                Text(rankCategories[i].name)
                                    .font(.system(size: 12, weight: active ? .bold : .regular))
                                    .foregroundColor(active ? RFTheme.accent : RFTheme.textDim)
                                    .padding(.horizontal, 10)
                                    .frame(height: 26)
                                    .background(active ? RFTheme.accent.opacity(0.18) : RFTheme.panel)
                                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(active ? RFTheme.accent.opacity(0.40) : Color.clear, lineWidth: 1))
                                    .cornerRadius(14)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                }

                if selectedCatIdx < rankCategories.count {
                    let subs = rankCategories[selectedCatIdx].subs
                    HStack(spacing: 6) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(0..<subs.count, id: \.self) { j in
                                    let active = selectedSubIdx == j
                                    Button {
                                        selectedSubIdx = j
                                        selectedPanelId = ""; selectedPanelLabel = "总榜"
                                        Task { await loadRankItems(reset: true) }
                                    } label: {
                                        Text(subs[j].name)
                                            .font(.system(size: 11.5, weight: active ? .bold : .regular))
                                            .foregroundColor(active ? .white : RFTheme.textDim)
                                            .padding(.horizontal, 9)
                                            .frame(height: 26)
                                            .background(active ? Color.white.opacity(0.20) : RFTheme.panel)
                                            .cornerRadius(14)
                                    }
                                }
                            }
                            .padding(.leading, 14)
                        }
                        if let sub = currentRankSub, !sub.panelGroups.isEmpty {
                            Button("\(selectedPanelLabel) ▾") { showPanelPicker = true }
                                .font(.system(size: 11))
                                .foregroundColor(RFTheme.text)
                                .padding(.horizontal, 10)
                                .frame(height: 26)
                                .background(RFTheme.panel)
                                .cornerRadius(14)
                                .padding(.trailing, 14)
                        }
                    }
                }
            }

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(rankItems.enumerated()), id: \.element.id) { idx, item in
                        Button { app.openSeries(item.drama) } label: {
                            HStack(alignment: .top, spacing: 12) {
                                ZStack(alignment: .topLeading) {
                                    RemotePosterImage(url: item.drama.cover)
                                        .frame(width: 74, height: 98)
                                    Text("\(item.rank)")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundColor(.white)
                                        .frame(width: 22, height: 20)
                                        .background(RFTheme.rankBadgeColor(item.rank))
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.drama.title)
                                        .font(.system(size: 15, weight: .bold))
                                        .foregroundColor(RFTheme.text)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    let metaParts = [item.statusText, item.score.isEmpty ? "" : "\(item.score)分", item.tags.joined(separator: " · ")].filter { !$0.isEmpty }
                                    if !metaParts.isEmpty {
                                        Text(metaParts.joined(separator: " · "))
                                            .font(.system(size: 12))
                                            .foregroundColor(RFTheme.textDim)
                                            .lineLimit(1)
                                    }
                                    if !item.heat.isEmpty {
                                        Text(item.heat)
                                            .font(.system(size: 12))
                                            .foregroundColor(RFTheme.accent)
                                            .lineLimit(1)
                                    }
                                    if !item.drama.intro.isEmpty {
                                        Text(item.drama.intro)
                                            .font(.system(size: 11))
                                            .foregroundColor(RFTheme.textFaint)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                        }
                        .onAppear {
                            if idx + 3 >= rankItems.count && rankHasMore && !rankLoading {
                                Task { await loadRankItems(reset: false) }
                            }
                        }
                    }
                    if rankLoading {
                        ProgressView().tint(.white).padding(16)
                    } else if let err = rankError, rankItems.isEmpty {
                        Button("\(err) · 点击重试") {
                            Task { await loadRanking(reset: true) }
                        }
                        .font(.system(size: 13))
                        .foregroundColor(RFTheme.textDim)
                        .padding(24)
                    } else if rankItems.isEmpty {
                        Button("暂无榜单数据 · 点击刷新") {
                            Task { await loadRanking(reset: true) }
                        }
                        .font(.system(size: 13))
                        .foregroundColor(RFTheme.textDim)
                        .padding(24)
                    }
                }
            }
        }
    }

    private func posterGrid(items: [Drama], onAppearItem: @escaping (Int) -> Void) -> some View {
        ScrollView {
            LazyVGrid(columns: gridColumns, spacing: 12) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, drama in
                    Button { app.openSeries(drama) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            GeometryReader { g in
                                ZStack(alignment: .bottomTrailing) {
                                    RemotePosterImage(url: drama.cover)
                                        .frame(width: g.size.width, height: g.size.width * 4 / 3)
                                    if drama.episodeCount > 0 {
                                        Text("全\(drama.episodeCount)集")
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

                            Text(drama.title)
                                .font(.system(size: 13))
                                .foregroundColor(RFTheme.text)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .frame(height: 36, alignment: .topLeading)
                        }
                    }
                    .onAppear { onAppearItem(idx) }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 16)
            if loading {
                ProgressView().tint(.white).padding(16)
            }
        }
    }

    // MARK: - Data Loading

    private func loadPosterWall(reset: Bool) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        if reset { dramas = []; offset = 0; sessionId = ""; cellId = ""; planId = "" }
        do {
            let reg = try await RedfruitApi.ensureRegistered(app.account)
            if reg != app.account { app.account = reg }
            let ch = filters[selectedFilter].channel
            var collected = dramas
            var seen = Set(collected.map(\.seriesId))
            let targetCount = reset ? 12 : collected.count + 12
            var batches = 0
            while collected.count < targetCount && batches < 4 {
                let page = try await RedfruitApi.feed(
                    state: app.account, channel: ch,
                    offset: offset, sessionId: sessionId, cellId: cellId, planId: planId
                )
                offset = page.nextOffset
                if !page.sessionId.isEmpty { sessionId = page.sessionId }
                if !page.cellId.isEmpty { cellId = page.cellId }
                if !page.planId.isEmpty { planId = page.planId }
                var added = 0
                for d in page.dramas where seen.insert(d.seriesId).inserted {
                    collected.append(d); added += 1
                }
                batches += 1
                if added == 0 { break }
            }
            dramas = collected
        } catch {
            app.showToast("加载失败：\(error.localizedDescription)")
        }
    }

    private func loadRanking(reset: Bool) async {
        rankError = nil
        if rankCategories.isEmpty {
            guard !rankLoading else { return }
            rankLoading = true
            do {
                let reg = try await RedfruitApi.ensureRegistered(app.account)
                if reg != app.account { app.account = reg }
                rankCategories = try await RedfruitApi.rankCategories(state: app.account)
                selectedCatIdx = 0; selectedSubIdx = 0
                selectedPanelId = ""; selectedPanelLabel = "总榜"
            } catch {
                rankLoading = false
                rankError = "榜单加载失败：\(error.localizedDescription)"
                app.showToast(rankError ?? "榜单加载失败")
                return
            }
            rankLoading = false
        }
        await loadRankItems(reset: reset)
    }

    private func loadRankItems(reset: Bool) async {
        guard !rankLoading else { return }
        let catId = selectedCatIdx < rankCategories.count ? rankCategories[selectedCatIdx].id : ""
        let subId = currentRankSub?.id ?? ""
        rankLoading = true
        rankError = nil
        defer { rankLoading = false }
        if reset { rankItems = []; rankOffset = 0; rankSessionId = "" }
        do {
            let page = try await RedfruitApi.rankList(
                state: app.account,
                categoryId: catId,
                subId: subId,
                panelId: selectedPanelId,
                offset: rankOffset,
                sessionId: rankSessionId
            )
            if reset { rankItems = page.items }
            else { rankItems.append(contentsOf: page.items) }
            rankOffset = page.nextOffset
            rankHasMore = page.hasMore
            if !page.sessionId.isEmpty { rankSessionId = page.sessionId }
        } catch {
            rankError = "榜单刷新失败：\(error.localizedDescription)"
            app.showToast("榜单刷新失败")
        }
    }

    private func submitSearch() {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        RedfruitStore.shared.addSearchHistory(q)
        searchHistory = RedfruitStore.shared.searchHistory()
        inSearchMode = true
        searchResults = []
        searchOffset = 0
        searchStatus = "正在搜索“\(q)”…"
        Task { await loadMoreSearch() }
    }

    private func loadMoreSearch() async {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let reg = try await RedfruitApi.ensureRegistered(app.account)
            if reg != app.account { app.account = reg }
            let page = try await RedfruitApi.search(state: app.account, keyword: q, offset: searchOffset)
            let seen = Set(searchResults.map(\.seriesId))
            for d in page.dramas where !seen.contains(d.seriesId) { searchResults.append(d) }
            searchOffset = page.nextOffset
            searchHasMore = page.hasMore
            searchStatus = "“\(q)” · 已找到 \(searchResults.count) 部"
        } catch {
            searchStatus = "搜索失败：\(error.localizedDescription)"
        }
    }

    private func exitSearch() {
        inSearchMode = false
        searchResults = []
        searchStatus = ""
    }
}
