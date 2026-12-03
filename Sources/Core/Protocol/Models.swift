import Foundation
import VideoToolbox

struct Drama: Identifiable, Hashable, Codable {
    var id: String { seriesId }
    let seriesId: String
    let title: String
    let cover: String
    let intro: String
    let episodeCount: Int
    let heat: String
    let firstVid: String
    let recommendationId: String

    init(
        seriesId: String, title: String, cover: String = "", intro: String = "",
        episodeCount: Int = 0, heat: String = "", firstVid: String = "", recommendationId: String = ""
    ) {
        self.seriesId = seriesId
        self.title = title
        self.cover = cover
        self.intro = intro
        self.episodeCount = episodeCount
        self.heat = heat
        self.firstVid = firstVid
        self.recommendationId = recommendationId
    }
}

struct Episode: Identifiable, Hashable, Codable {
    var id: String { "\(index):\(vid)" }
    let index: Int
    let vid: String
    let title: String
    let durationMs: Int64
    let playable: Bool

    init(index: Int, vid: String, title: String = "", durationMs: Int64 = 0, playable: Bool = true) {
        self.index = index
        self.vid = vid
        self.title = title
        self.durationMs = durationMs
        self.playable = playable
    }
}

struct Detail: Hashable {
    let seriesId: String
    let title: String
    let cover: String
    let intro: String
    let heat: String
    let episodeCount: Int
    let episodes: [Episode]
    let copyrightName: String
    let cpId: String
}

struct MediaSource: Hashable {
    let url: String
    let backupUrl: String
    let audioUrl: String
    let quality: Int
    let definition: String
    let codec: String
    let size: Int64
    let audioSize: Int64
    let key: String
    let encrypted: Bool
    let isWeb: Bool
    let userAgent: String

    var codecFamily: String { PlaybackPolicy.codecFamily(codec) }
    var failureKey: String { "\(isWeb):\(quality):\(codecFamily)" }
}

struct FeedPage {
    let dramas: [Drama]
    let nextOffset: Int
    let hasMore: Bool
    let sessionId: String
    let cellId: String
    let planId: String
    let creatorMatch: CreatorInfo?
}

struct RankCategory: Identifiable, Hashable {
    let id: String
    let name: String
    let subs: [RankSub]
}

struct RankSub: Identifiable, Hashable {
    let id: String
    let name: String
    let panelGroups: [RankPanelGroup]
}

struct RankPanelGroup: Identifiable, Hashable {
    let id: String
    let name: String
    let options: [RankPanelOption]
}

struct RankPanelOption: Identifiable, Hashable {
    let id: String
    let name: String
}

struct RankItem: Identifiable, Hashable {
    var id: String { "\(rank):\(drama.seriesId)" }
    let rank: Int
    let drama: Drama
    let statusText: String
    let score: String
    let tags: [String]
    let heat: String
}

struct RankPage {
    let items: [RankItem]
    let nextOffset: Int
    let hasMore: Bool
    let sessionId: String
}

struct CreatorInfo: Identifiable, Hashable {
    var id: String { userId.isEmpty ? name : userId }
    let userId: String
    let name: String
    let avatar: String
    let intro: String
    let isAuthor: Bool
    let cpId: String
}

struct RelatedItem: Identifiable, Hashable {
    var id: String { seriesId.isEmpty ? title : seriesId }
    let seriesId: String
    let title: String
    let cover: String
    let episodeCount: Int
    let label: String
    let comingSoon: Bool
    let cpId: String
}

struct CreatorWorksPage {
    let items: [RelatedItem]
    let nextOffset: Int
    let hasMore: Bool
    let sessionId: String
}

struct LibraryRow: Identifiable, Hashable {
    var id: String { seriesId }
    let seriesId: String
    var title: String
    var cover: String
    var episodeCount: Int
    var episodeIndex: Int
    var positionMs: Int64
    var durationMs: Int64
    var vid: String
    var lastReadStamp: Int64
    var isFavorite: Bool
}

struct LocalProgress: Codable, Hashable {
    let episodeIndex: Int
    let positionMs: Int64
    let durationMs: Int64
    let vid: String
    let timestampMs: Int64

    var csv: String {
        "\(episodeIndex),\(positionMs),\(durationMs),\(vid),\(timestampMs)"
    }

    static func parse(_ raw: String) -> LocalProgress? {
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 5,
              let idx = Int(parts[0]), idx >= 1,
              let pos = Int64(parts[1]), pos >= 0,
              let dur = Int64(parts[2]), dur > 0,
              pos <= dur + 2000,
              let ts = Int64(parts[4]) else { return nil }
        return LocalProgress(episodeIndex: idx, positionMs: pos, durationMs: dur, vid: parts[3], timestampMs: ts)
    }
}

struct FeedContext {
    let filterIds: [String]
    let sessionUuid: String
    let firstScreenImpressions: [String]
    let latestImpressions: [String]
    let refreshType: Int
    let coldStart: Bool
    let lastViewSeriesId: String
}

enum PlaybackPolicy {
    static let maxMediaBytes: Int64 = 256 * 1024 * 1024

    static func codecFamily(_ raw: String) -> String {
        let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if low.isEmpty { return "" }
        if low.hasPrefix("h264") || low == "avc" || low == "avc1" || low == "h.264" || low == "avc3" { return "avc" }
        if low.hasPrefix("h265") || low == "hevc" || low == "hvc1" || low == "hev1" || low == "bytevc1" || low == "h.265" { return "hevc" }
        return "other"
    }

    static func supportedCodecs() -> Set<String> {
        var set: Set<String> = ["", "avc"]
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) {
            set.insert("hevc")
        }
        return set
    }

    static func rank(_ q: Int, wanted: Int) -> Int {
        q <= wanted ? (wanted - q) : (100_000 + q)
    }

    static func codecRank(_ family: String) -> Int {
        switch family {
        case "avc": return 0
        case "hevc": return 1
        default: return 2
        }
    }

    static func choose(all: [MediaSource], preferred: Int, supported: Set<String> = supportedCodecs()) -> MediaSource? {
        let valid = all.filter {
            $0.quality > 0 && $0.size <= maxMediaBytes && supported.contains($0.codecFamily)
        }
        return valid.min { a, b in
            let ra = rank(a.quality, wanted: preferred)
            let rb = rank(b.quality, wanted: preferred)
            if ra != rb { return ra < rb }
            let ca = codecRank(a.codecFamily)
            let cb = codecRank(b.codecFamily)
            if ca != cb { return ca < cb }
            return a.isWeb == false && b.isWeb == true
        }
    }

    static func available(_ episodes: [Episode], wantedIndex: Int) -> Episode? {
        if let exact = episodes.first(where: { $0.index == wantedIndex && $0.playable }) { return exact }
        if let after = episodes.first(where: { $0.index >= wantedIndex && $0.playable }) { return after }
        return episodes.first(where: { $0.playable }) ?? episodes.first
    }

    static func pipAspect(width: CGFloat, height: CGFloat) -> CGSize {
        guard width > 0 && height > 0 else { return CGSize(width: 9, height: 16) }
        let ratio = width / height
        let clamped = min(max(ratio, 0.42), 2.38)
        return CGSize(width: clamped * 100, height: 100)
    }
}
