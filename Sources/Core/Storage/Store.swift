import Foundation
import Security

final class RedfruitStore {
    static let shared = RedfruitStore()
    private let defaults = UserDefaults.standard
    private let keychainService = "com.redfruit.ios.session"
    private let keychainAccount = "state_secure"

    private init() {}

    // MARK: - Keychain Encrypted Account State

    func loadState() -> AccountState {
        if let json = readKeychain(account: keychainAccount), let state = AccountState.fromJSON(json) {
            return state
        }
        let fresh = SessionManager.newEmptyState()
        saveState(fresh)
        return fresh
    }

    func saveState(_ state: AccountState) {
        writeKeychain(account: keychainAccount, value: state.toJSON())
    }

    func clearStateForLogout() -> AccountState {
        let cur = loadState()
        let cleared = SessionManager.clearedForLogout(cur)
        saveState(cleared)
        return cleared
    }

    // MARK: - Playback Anonymous State (per owner)

    private func ownerHash(_ owner: String) -> String {
        let key = owner.isEmpty ? "guest" : owner
        return ByteUtils.hex(ByteUtils.sha256(ByteUtils.utf8(key)))
    }

    func loadPlaybackState(owner: String) -> AccountState? {
        let k = "playback_state_v2_\(ownerHash(owner))"
        guard let raw = defaults.string(forKey: k), !raw.isEmpty else { return nil }
        return AccountState.fromJSON(raw)
    }

    func savePlaybackState(_ state: AccountState, owner: String) {
        let k = "playback_state_v2_\(ownerHash(owner))"
        let anon = SessionManager.anonymousPlayback(state)
        defaults.set(anon.toJSON(), forKey: k)
    }

    // MARK: - Preferences

    var preferredQuality: Int {
        get {
            let v = defaults.integer(forKey: "quality")
            return v > 0 ? v : 720
        }
        set { defaults.set(newValue, forKey: "quality") }
    }

    var playbackSpeed: Float {
        get {
            let v = defaults.float(forKey: "speed")
            return (v > 0 && v <= 3.0) ? v : 1.0
        }
        set { defaults.set(newValue, forKey: "speed") }
    }

    var homeChannelIndex: Int {
        get {
            let v = defaults.integer(forKey: "tab")
            return (0...2).contains(v) ? v : 0
        }
        set { defaults.set(newValue, forKey: "tab") }
    }

    var libraryTab: String {
        get { defaults.string(forKey: "library_tab") ?? "history" }
        set { defaults.set(newValue, forKey: "library_tab") }
    }

    // MARK: - Search History (max 10)

    func searchHistory() -> [String] {
        guard let raw = defaults.string(forKey: "search_history_v1"),
              let data = raw.data(using: .utf8),
              let arr = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return arr
    }

    func addSearchHistory(_ term: String) {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = searchHistory().filter { $0 != trimmed }
        list.insert(trimmed, at: 0)
        if list.count > 10 { list = Array(list.prefix(10)) }
        if let d = try? JSONEncoder().encode(list), let s = String(data: d, encoding: .utf8) {
            defaults.set(s, forKey: "search_history_v1")
        }
    }

    func clearSearchHistory() {
        defaults.removeObject(forKey: "search_history_v1")
    }

    // MARK: - Per-Series Local Progress

    func loadProgress(uid: String, seriesId: String) -> LocalProgress? {
        guard !uid.isEmpty, !seriesId.isEmpty else { return nil }
        let k = "progress_\(uid)_\(seriesId)"
        guard let raw = defaults.string(forKey: k) else { return nil }
        return LocalProgress.parse(raw)
    }

    func saveProgress(uid: String, seriesId: String, progress: LocalProgress) {
        guard !uid.isEmpty, !seriesId.isEmpty else { return }
        let k = "progress_\(uid)_\(seriesId)"
        defaults.set(progress.csv, forKey: k)
    }

    // MARK: - Recommendation History (per uid & channel 0..2)

    struct RecHistoryData: Codable {
        var version: Int = 1
        var exposed: [String] = []
        var series: [String] = []
        var last_series: String = ""
    }

    func loadRecommendationHistory(uid: String, channelIndex: Int) -> RecHistoryData {
        let k = "recommendation_v1_\(uid.isEmpty ? "guest" : uid)_\(channelIndex)"
        guard let raw = defaults.string(forKey: k),
              let d = raw.data(using: .utf8),
              let obj = try? JSONDecoder().decode(RecHistoryData.self, from: d) else {
            return RecHistoryData()
        }
        return obj
    }

    func saveRecommendationHistory(_ hist: RecHistoryData, uid: String, channelIndex: Int) {
        let k = "recommendation_v1_\(uid.isEmpty ? "guest" : uid)_\(channelIndex)"
        var trimmed = hist
        if trimmed.exposed.count > 80 { trimmed.exposed = Array(trimmed.exposed.suffix(80)) }
        if trimmed.series.count > 80 { trimmed.series = Array(trimmed.series.suffix(80)) }
        if let d = try? JSONEncoder().encode(trimmed), let s = String(data: d, encoding: .utf8) {
            defaults.set(s, forKey: k)
        }
    }

    // MARK: - Progress Outbox (per uid)

    struct OutboxRow: Codable, Hashable {
        let seriesId: String
        let vid: String
        let index: Int
        let count: Int
        let positionSec: Double
        let durationSec: Double
        let watchedSec: Double
        let capturedAt: Int64
    }

    struct OutboxState: Codable {
        var rows: [OutboxRow] = []
        var retryAt: Int64 = 0
    }

    func loadOutbox(uid: String) -> OutboxState {
        guard SessionManager.isValidNumericId(uid) else { return OutboxState() }
        let k = "history_outbox_\(uid)"
        guard let raw = defaults.string(forKey: k),
              let d = raw.data(using: .utf8),
              let obj = try? JSONDecoder().decode(OutboxState.self, from: d) else {
            return OutboxState()
        }
        return obj
    }

    func saveOutbox(_ state: OutboxState, uid: String) {
        guard SessionManager.isValidNumericId(uid) else { return }
        let k = "history_outbox_\(uid)"
        var capped = state
        if capped.rows.count > 128 { capped.rows = Array(capped.rows.suffix(128)) }
        if let d = try? JSONEncoder().encode(capped), let s = String(data: d, encoding: .utf8) {
            defaults.set(s, forKey: k)
        }
    }

    // MARK: - Cache Directories

    static var cacheRoot: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("redfruit", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var postersDir: URL { subDir("posters") }
    static var mediaDir: URL { subDir("media") }
    static var firstFramesDir: URL { subDir("first-frames") }

    private static func subDir(_ name: String) -> URL {
        let d = cacheRoot.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func totalCacheBytes() -> Int64 {
        let dirs = [postersDir, mediaDir, firstFramesDir]
        var total: Int64 = 0
        let fm = FileManager.default
        for d in dirs {
            guard let files = try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.fileSizeKey]) else { continue }
            for f in files {
                if let size = (try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    static func clearAllCaches() -> Int64 {
        let before = totalCacheBytes()
        let fm = FileManager.default
        for d in [postersDir, mediaDir, firstFramesDir] {
            if let files = try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: nil) {
                for f in files { try? fm.removeItem(at: f) }
            }
        }
        return before
    }

    static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    // MARK: - Keychain Helpers

    private func readKeychain(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func writeKeychain(account: String, value: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account
        ]
        let attrs: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }
}
