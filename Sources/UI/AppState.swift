import SwiftUI

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published var account: AccountState
    @Published var selectedTab: Int = 0
    @Published var favoriteIds: Set<String> = []
    @Published var favoritesLoaded: Bool = false
    @Published var toastMessage: String?
    @Published var showLoginSheet: Bool = false
    @Published var activeSeriesDrama: Drama?
    @Published var activeSeriesStartEpisode: Int?
    @Published var activeSeriesStartMs: Int64?
    @Published var activeSeriesVideoSize: CGSize?
    @Published var isFullscreen: Bool = false
    @Published var isPlayerGestureActive: Bool = false
    @Published var isModalSheetOpen: Bool = false

    // Home docked seek bar bridge (mirrors Android PlayerRootLayout: horizontal drag over bottom nav scrubs progress, only short tap switches tab)
    var onHomeNavSeekBegin: (() -> Void)?
    var onHomeNavSeekChange: ((CGFloat, CGFloat) -> Void)?
    var onHomeNavSeekEnd: ((CGFloat, CGFloat) -> Void)?
    var onHomeNavSeekCancel: (() -> Void)?

    private var toastTask: Task<Void, Never>?
    private var detailCache: [String: Detail] = [:]
    private var inFlightDetailTasks: [String: Task<Detail, Error>] = [:]

    private init() {
        self.account = RedfruitStore.shared.loadState()
        Task { await bootstrap() }
    }

    func bootstrap() async {
        do {
            let reg = try await RedfruitApi.ensureRegistered(account)
            account = reg
            if account.isLoggedIn {
                let updated = await RedfruitApi.refreshProfile(state: account)
                account = updated
                RedfruitStore.shared.saveState(updated)
                await loadFavoriteIds()
                await drainOutbox()
            }
        } catch {}
    }

    func showToast(_ msg: String) {
        toastTask?.cancel()
        toastMessage = msg
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if !Task.isCancelled { toastMessage = nil }
        }
    }

    func openSeries(_ drama: Drama, startEpisode: Int? = nil, startMs: Int64? = nil, videoSize: CGSize? = nil) {
        activeSeriesStartEpisode = startEpisode
        activeSeriesStartMs = startMs
        activeSeriesVideoSize = videoSize
        withAnimation(.easeOut(duration: 0.24)) {
            activeSeriesDrama = drama
        }
    }

    func refreshProfile() async {
        guard account.isLoggedIn else { return }
        let updated = await RedfruitApi.refreshProfile(state: account)
        if updated != account {
            account = updated
            RedfruitStore.shared.saveState(updated)
        }
    }

    func finishLogin(_ next: AccountState) {
        account = next
        RedfruitStore.shared.saveState(next)
        showLoginSheet = false
        showToast("已登录：\(next.profile?.name ?? "红果用户")")
        Task {
            await refreshProfile()
            await loadFavoriteIds()
            await drainOutbox()
        }
    }

    func logout() {
        account = RedfruitStore.shared.clearStateForLogout()
        favoriteIds.removeAll()
        favoritesLoaded = false
        MedusaV5.resetSdiCache()
        showLoginSheet = true
    }

    func loadFavoriteIds() async {
        guard account.isLoggedIn else {
            favoritesLoaded = true
            return
        }
        var ids = Set<String>()
        var offset = 0
        for _ in 0..<5 {
            guard let page = try? await RedfruitApi.library(state: account, favorites: true, offset: offset, count: 40) else { break }
            for r in page.rows { ids.insert(r.seriesId) }
            if !page.hasMore || page.rows.isEmpty { break }
            offset = page.nextOffset
        }
        favoriteIds = ids
        favoritesLoaded = true
    }

    func toggleFavorite(seriesId: String) async {
        guard account.isLoggedIn else {
            showLoginSheet = true
            return
        }
        guard favoritesLoaded else {
            showToast("正在读取收藏状态，请稍后再试")
            return
        }
        let target = !favoriteIds.contains(seriesId)
        if target { favoriteIds.insert(seriesId) } else { favoriteIds.remove(seriesId) }
        do {
            try await RedfruitApi.setFavorite(state: account, seriesId: seriesId, collected: target)
            showToast(target ? "已加入追剧" : "已取消收藏")
        } catch {
            if target { favoriteIds.remove(seriesId) } else { favoriteIds.insert(seriesId) }
            showToast("操作失败：\(error.localizedDescription)")
        }
    }

    func cachedDetail(seriesId: String) async throws -> Detail {
        if let hit = detailCache[seriesId] { return hit }
        if let existing = inFlightDetailTasks[seriesId] {
            return try await existing.value
        }
        let task = Task<Detail, Error> {
            let reg = try await RedfruitApi.ensureRegistered(account)
            if reg != account { account = reg }
            return try await RedfruitApi.detail(state: account, seriesId: seriesId)
        }
        inFlightDetailTasks[seriesId] = task
        defer { inFlightDetailTasks.removeValue(forKey: seriesId) }
        let d = try await task.value
        detailCache[seriesId] = d
        return d
    }

    func recordProgress(
        seriesId: String, vid: String, episodeIndex: Int, episodeCount: Int,
        positionMs: Int64, durationMs: Int64, watchedMs: Int64, syncCloud: Bool
    ) {
        let uid = account.uid.isEmpty ? "guest" : account.uid
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        if durationMs > 0 && positionMs >= 0 {
            let local = LocalProgress(
                episodeIndex: episodeIndex,
                positionMs: positionMs,
                durationMs: durationMs,
                vid: vid,
                timestampMs: nowMs
            )
            RedfruitStore.shared.saveProgress(uid: uid, seriesId: seriesId, progress: local)
        }
        guard syncCloud, account.isLoggedIn, watchedMs >= 5000, durationMs > 0 else { return }
        let row = RedfruitStore.OutboxRow(
            seriesId: seriesId, vid: vid, index: episodeIndex, count: max(episodeCount, episodeIndex),
            positionSec: Double(positionMs) / 1000.0, durationSec: Double(durationMs) / 1000.0,
            watchedSec: Double(watchedMs) / 1000.0, capturedAt: nowMs
        )
        var box = RedfruitStore.shared.loadOutbox(uid: account.uid)
        box.rows.removeAll { $0.seriesId == seriesId }
        box.rows.append(row)
        RedfruitStore.shared.saveOutbox(box, uid: account.uid)
        Task { await drainOutbox() }
    }

    func drainOutbox() async {
        guard account.isLoggedIn else { return }
        let uid = account.uid
        var box = RedfruitStore.shared.loadOutbox(uid: uid)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        guard !box.rows.isEmpty, nowMs >= box.retryAt else { return }

        var remaining = [RedfruitStore.OutboxRow]()
        for row in box.rows {
            do {
                try await RedfruitApi.syncProgress(
                    state: account,
                    seriesId: row.seriesId, vid: row.vid, index: row.index, count: row.count,
                    positionSec: row.positionSec, durationSec: row.durationSec,
                    watchedSec: row.watchedSec, capturedAt: row.capturedAt
                )
            } catch {
                remaining.append(row)
                box.retryAt = Int64(Date().timeIntervalSince1970 * 1000) + 10_000
                break
            }
        }
        box.rows = remaining
        RedfruitStore.shared.saveOutbox(box, uid: uid)
    }
}
