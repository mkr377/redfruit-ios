import Foundation

enum WebMedia {
    private static let allowedMethods: Set<String> = ["11", "22", "appdevice", "webdevice", "app_v2", "web_v2"]

    static func webAccessKey(_ value: String) throws -> String {
        guard value.count <= 1024, let raw = ByteUtils.base64Decode(value), raw.count >= 8 else {
            throw NSError(domain: "WebMedia", code: 1, userInfo: [NSLocalizedDescriptionKey: "Web 密钥无效"])
        }
        let tail = Int(raw[0] ^ raw[1] ^ raw[2]) - 48
        let n = raw.count - tail - 1
        guard tail >= 1 && tail <= 16 && n >= 17 && n < raw.count else {
            throw NSError(domain: "WebMedia", code: 2, userInfo: [NSLocalizedDescriptionKey: "Web 密钥结构无效"])
        }
        let mask = raw[raw.count - tail - 2] ^ raw[raw.count - tail - 1]
        var methodBytes = [UInt8]()
        for i in (raw.count - tail)..<raw.count {
            methodBytes.append(raw[i] ^ mask)
        }
        let method = ByteUtils.str(methodBytes)
        guard allowedMethods.contains(method) else {
            throw NSError(domain: "WebMedia", code: 3, userInfo: [NSLocalizedDescriptionKey: "不支持的 Web 密钥方式: \(method)"])
        }
        var data = Array(raw[1..<(1 + n)])
        let second = method.hasSuffix("_v2")
        let direction = (method == "11" || method == "appdevice" || method == "app_v2") ? -1 : 1
        if second { swapPairs(&data) }

        var previous = [250, 85]
        for i in 0..<data.count {
            let bits = i.nonzeroBitCount
            let current = Int(data[i])
            let other = previous[1 - (i % 2)]
            let val = (previous[i % 2] ^ current) + direction * (21 + bits) - (second ? other : 0)
            data[i] = UInt8(truncatingIfNeeded: val)
            previous[i % 2] = current
        }
        if second { swapPairs(&data) }

        guard let padChar = UnicodeScalar(data[0]).map(String.init),
              let padding = Int(padChar, radix: 36) else {
            throw NSError(domain: "WebMedia", code: 4, userInfo: [NSLocalizedDescriptionKey: "Web 密钥填充无效"])
        }
        let length = n - padding - 1
        guard length >= 1 && length <= 64 && (1 + length) <= data.count else {
            throw NSError(domain: "WebMedia", code: 5, userInfo: [NSLocalizedDescriptionKey: "Web 密钥长度无效"])
        }
        let keyBytes = Array(data[1..<(1 + length)])
        if keyBytes.count == 16 {
            return ByteUtils.hex(keyBytes)
        }
        let keyStr = ByteUtils.str(keyBytes)
        if keyStr.count == 32 && keyStr.allSatisfy({ $0.isHexDigit }) {
            return keyStr.lowercased()
        }
        if keyStr.count == 24 && keyStr.hasSuffix("=="), let b64 = ByteUtils.base64Decode(keyStr), b64.count == 16 {
            return ByteUtils.hex(b64)
        }
        throw NSError(domain: "WebMedia", code: 6, userInfo: [NSLocalizedDescriptionKey: "Web 密钥格式无法识别"])
    }

    private static func swapPairs(_ data: inout [UInt8]) {
        var i = 0
        while i + 1 < data.count {
            data.swapAt(i, i + 1)
            i += 2
        }
    }

    static func fetchSources(seriesId: String, vid: String) async -> [MediaSource] {
        guard !seriesId.isEmpty && !vid.isEmpty else { return [] }
        let defs = [("720p", 720), ("360p", 360), ("1080p", 1080)]
        var out = [MediaSource]()
        var seen = Set<String>()

        for (defName, fallbackQuality) in defs {
            do {
                let bodyObj: [String: Any] = ["series_id": seriesId, "item_id": vid, "definition": defName]
                let bodyData = try JSONSerialization.data(withJSONObject: bodyObj)
                let headers: [String: String] = [
                    "Content-Type": "application/json; charset=utf-8",
                    "User-Agent": DeviceProfile.uaWebView,
                    "Referer": "https://hongguoduanju.com/",
                    "Accept": "application/json"
                ]
                let resp = try await RedfruitHttp.request(
                    url: "https://hongguoduanju.com/api/video/protected/play-info?aid=8662",
                    headers: headers,
                    body: Array(bodyData),
                    timeoutSeconds: 10
                )
                guard resp.status == 200,
                      let root = try JSONSerialization.jsonObject(with: Data(resp.body)) as? [String: Any] else { continue }
                let data = (root["data"] as? [String: Any]) ?? root

                if let legacy = data["legacy_play_info"] as? [String: Any],
                   let mainUrl = upgradeHttps(legacy["main_url"] as? String), !mainUrl.isEmpty {
                    let q = parseQuality(legacy["definition"] as? String) ?? fallbackQuality
                    let size = (legacy["size"] as? NSNumber)?.int64Value ?? 0
                    let keyId = "direct:\(q):h264"
                    if seen.insert(keyId).inserted {
                        out.append(MediaSource(
                            url: mainUrl,
                            backupUrl: upgradeHttps(legacy["backup_url_1"] as? String) ?? "",
                            audioUrl: "",
                            quality: q,
                            definition: "\(q)P",
                            codec: "h264",
                            size: size,
                            audioSize: 0,
                            key: "",
                            encrypted: false,
                            isWeb: false,
                            userAgent: DeviceProfile.uaWebView
                        ))
                    }
                    continue
                }

                if let play = data["play_info"] as? [String: Any],
                   let audio = play["audio"] as? [String: Any],
                   let vUrl = upgradeHttps((play["main_url"] as? String) ?? (play["url"] as? String)),
                   let aUrl = upgradeHttps((audio["main_url"] as? String) ?? (audio["url"] as? String)),
                   let rawKey = (play["player_access_key"] as? String) ?? (data["player_access_key"] as? String),
                   let hexKey = try? webAccessKey(rawKey) {
                    let vSize = (play["size"] as? NSNumber)?.int64Value ?? 0
                    let aSize = (audio["size"] as? NSNumber)?.int64Value ?? 0
                    guard vSize + aSize <= PlaybackPolicy.maxMediaBytes else { continue }
                    let q = parseQuality(play["definition"] as? String) ?? fallbackQuality
                    let codec = (play["codec_type"] as? String) ?? (play["codec"] as? String) ?? "h264"
                    let keyId = "web:\(q):\(PlaybackPolicy.codecFamily(codec))"
                    if seen.insert(keyId).inserted {
                        out.append(MediaSource(
                            url: vUrl,
                            backupUrl: upgradeHttps(play["backup_url_1"] as? String) ?? "",
                            audioUrl: aUrl,
                            quality: q,
                            definition: "\(q)P",
                            codec: codec,
                            size: vSize,
                            audioSize: aSize,
                            key: hexKey,
                            encrypted: true,
                            isWeb: true,
                            userAgent: DeviceProfile.uaWebView
                        ))
                    }
                }
            } catch {
                continue
            }
        }
        return out.sorted { $0.quality < $1.quality }
    }

    private static func upgradeHttps(_ raw: String?) -> String? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasPrefix("http://") { return "https://" + s.dropFirst(7) }
        if s.hasPrefix("https://") { return s }
        return nil
    }

    private static func parseQuality(_ def: String?) -> Int? {
        guard let def = def?.lowercased() else { return nil }
        let digits = def.filter { $0.isNumber }
        if let v = Int(digits), v > 0 { return v }
        return nil
    }
}
