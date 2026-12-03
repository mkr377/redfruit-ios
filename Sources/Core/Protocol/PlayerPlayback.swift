import Foundation

final class PlayerPlayback {
    static let shared = PlayerPlayback()

    private static let defaultOrder = [0, 1, 7, 8, 6, 2, 3, 4, 5]
    private static let emptyCooldownMs: Int64 = 30_000
    private static let errorCooldownMs: Int64 = 5_000

    private struct RouteHealth {
        var lastSuccess: Int64 = 0
        var cooldownUntil: Int64 = 0
    }

    private let lock = NSLock()
    private var healthByIdentity: [String: [Int: RouteHealth]] = [:]

    private init() {}

    static func spade(_ value: String) throws -> String {
        guard let raw = ByteUtils.base64Decode(value), raw.count >= 3, raw.count <= 1024 else {
            throw NSError(domain: "PlayerPlayback", code: 1, userInfo: [NSLocalizedDescriptionKey: "媒体密钥外壳无效"])
        }
        let tagLength = Int(raw[0] ^ raw[1] ^ raw[2]) - 48
        let length = raw.count - tagLength - 1
        guard tagLength >= 1, length >= 33, length < raw.count else {
            throw NSError(domain: "PlayerPlayback", code: 2, userInfo: [NSLocalizedDescriptionKey: "媒体密钥结构无效"])
        }
        let seed = raw[raw.count - tagLength - 2] ^ raw[raw.count - tagLength - 1]
        var tagBytes = [UInt8]()
        for i in (raw.count - tagLength)..<raw.count { tagBytes.append(raw[i] ^ seed) }
        let tag = ByteUtils.str(tagBytes)
        if tag == "app_v2" || tag == "web_v2" {
            throw NSError(domain: "PlayerPlayback", code: 3, userInfo: [NSLocalizedDescriptionKey: "不支持的媒体密钥格式"])
        }
        var decoded = [UInt8](repeating: 0, count: length)
        var previous = [250, 85]
        for i in 0..<length {
            let count = i.nonzeroBitCount
            let current = Int(raw[i + 1])
            decoded[i] = UInt8(truncatingIfNeeded: (previous[i % 2] ^ current) - 21 - count)
            previous[i % 2] = current
        }
        guard let padChar = UnicodeScalar(decoded[0]).map(String.init),
              let keyLength = Int(padChar, radix: 36) else {
            throw NSError(domain: "PlayerPlayback", code: 4, userInfo: [NSLocalizedDescriptionKey: "媒体密钥填充无效"])
        }
        let key = ByteUtils.str(ByteUtils.slice(decoded, 1, 33))
        guard length - keyLength - 1 == 32, key.count == 32, key.allSatisfy({ $0.isHexDigit }) else {
            throw NSError(domain: "PlayerPlayback", code: 5, userInfo: [NSLocalizedDescriptionKey: "媒体密钥载荷无效"])
        }
        return key.lowercased()
    }

    private func identityKey(_ state: AccountState) -> String {
        ByteUtils.hex(ByteUtils.md5(ByteUtils.utf8("\(state.deviceId):\(state.installId)")))
    }

    private func orderedRoutes(for idKey: String, nowMs: Int64) -> [Int] {
        lock.lock()
        let map = healthByIdentity[idKey] ?? [:]
        lock.unlock()
        let ready = Self.defaultOrder.filter { (map[$0]?.cooldownUntil ?? 0) <= nowMs }
        let pool = ready.isEmpty ? Self.defaultOrder : ready
        return pool.sorted { a, b in
            let sa = map[a]?.lastSuccess ?? 0
            let sb = map[b]?.lastSuccess ?? 0
            if sa != sb { return sa > sb }
            return (Self.defaultOrder.firstIndex(of: a) ?? 99) < (Self.defaultOrder.firstIndex(of: b) ?? 99)
        }
    }

    private func recordSuccess(idKey: String, route: Int, nowMs: Int64) {
        lock.lock()
        var map = healthByIdentity[idKey] ?? [:]
        var h = map[route] ?? RouteHealth()
        h.lastSuccess = nowMs
        h.cooldownUntil = 0
        map[route] = h
        healthByIdentity[idKey] = map
        if healthByIdentity.count > 8, let firstKey = healthByIdentity.keys.first(where: { $0 != idKey }) {
            healthByIdentity.removeValue(forKey: firstKey)
        }
        lock.unlock()
    }

    private func recordFailure(idKey: String, route: Int, empty: Bool, nowMs: Int64) {
        lock.lock()
        var map = healthByIdentity[idKey] ?? [:]
        var h = map[route] ?? RouteHealth()
        h.cooldownUntil = nowMs + (empty ? Self.emptyCooldownMs : Self.errorCooldownMs)
        map[route] = h
        healthByIdentity[idKey] = map
        lock.unlock()
    }

    func fetchAppSources(anonState: AccountState, vid: String, seriesId: String) async -> [MediaSource] {
        let state = SessionManager.anonymousPlayback(anonState)
        guard !state.deviceId.isEmpty, !state.installId.isEmpty else { return [] }
        let idKey = identityKey(state)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let routes = orderedRoutes(for: idKey, nowMs: nowMs)
        let deadline = Date().addingTimeInterval(12.0)

        for route in routes {
            if Date() >= deadline || Task.isCancelled { break }
            do {
                guard let resp = try await executeRoute(route: route, state: state, vid: vid) else { continue }
                let cls = RedfruitHttp.classifyPlayback(resp)
                switch cls {
                case .rejected, .unexpected:
                    recordFailure(idKey: idKey, route: route, empty: false, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
                    return []
                case .empty:
                    recordFailure(idKey: idKey, route: route, empty: true, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
                    continue
                case .httpError:
                    recordFailure(idKey: idKey, route: route, empty: false, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
                    continue
                case .jsonCandidate:
                    let parsed = await parseVideoModelResponse(resp.body, vid: vid)
                    if !parsed.isEmpty {
                        recordSuccess(idKey: idKey, route: route, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
                        return parsed
                    }
                    recordFailure(idKey: idKey, route: route, empty: true, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
                }
            } catch {
                recordFailure(idKey: idKey, route: route, empty: false, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
                continue
            }
        }
        return []
    }

    private func executeRoute(route: Int, state: AccountState, vid: String) async throws -> RedfruitHttp.Resp? {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let did = state.deviceId
        let iid = state.installId
        let cdid = state.cdid
        let openudid = state.openudid

        switch route {
        case 0, 1:
            let host = route == 0 ? "api5-normal-lq.fqnovel.com" : "api5-normal-sinfonlinea.fqnovel.com"
            let xttdt = await MedusaV5.ensureSdiToken(did: did, iid: iid, cdid: cdid) { url, headers, body in
                let r = try await RedfruitHttp.request(url: url, headers: headers, body: body, timeoutSeconds: 5)
                return (r.status, r.body)
            }
            let payload: [String: Any] = [
                "biz_param": [
                    "detail_page_version": 0,
                    "device_level": 4,
                    "need_all_video_definition": true,
                    "need_mp4_align": false,
                    "source": 7,
                    "use_os_player": false,
                    "use_server_dns": false,
                    "video_platform": 1024
                ],
                "video_id": vid,
                "video_id_type": 0
            ]
            let rawJson = try JSONSerialization.data(withJSONObject: payload)
            let gzBody = ByteUtils.gzipUnix(Array(rawJson))
            let signed = try MedusaV5.signPlay(iid: iid, cdid: cdid, did: did, xttdt: xttdt, body: gzBody, stamp: nowMs)
            var headers: [String: String] = [
                "User-Agent": MedusaV5.uaSession,
                "Content-Type": "application/json; charset=utf-8",
                "Content-Encoding": "gzip",
                "Accept": "application/json",
                "Accept-Encoding": "identity",
                "Cookie": "store-region=cn-gd; store-region-src=did; install_id=\(iid)"
            ]
            for (k, v) in signed.headers { headers[k] = v }
            let url = "https://\(host)/novel/player/multi_video_model/player/v1?\(signed.query)"
            return try await RedfruitHttp.request(url: url, headers: headers, body: gzBody, timeoutSeconds: 8)

        case 7, 8:
            let host = route == 7 ? "api5-normal-sinfonlineb.fqnovel.com" : "api5-normal-lq.fqnovel.com"
            let signed = try MedusaV5.signVideoTab(iid: iid, cdid: cdid, did: did, vid: vid, stamp: nowMs)
            var headers: [String: String] = [
                "User-Agent": MedusaV5.uaSession,
                "Accept": "application/json",
                "Accept-Encoding": "identity"
            ]
            for (k, v) in signed.headers { headers[k] = v }
            let url = "https://\(host)/reading/bookapi/video_tab/multi_video_model/v1/?\(signed.query)"
            return try await RedfruitHttp.request(url: url, headers: headers, body: nil, timeoutSeconds: 8)

        case 6:
            var params = Dictionary(uniqueKeysWithValues: DeviceProfile.commonQuery(
                did: did, iid: iid, cdid: cdid, openudid: openudid,
                versionCode: DeviceProfile.fallbackVersionCode, versionName: DeviceProfile.fallbackVersionName
            ))
            params["_r"] = String(nowMs)
            let q = Sign.sortedQuery(params)
            let payload: [String: Any] = ["video_id": vid, "video_id_type": 0, "need_all_video_definition": true, "use_os_player": false]
            let body = Array(try JSONSerialization.data(withJSONObject: payload))
            let headers: [String: String] = [
                "User-Agent": DeviceProfile.uaPlayer,
                "Content-Type": "application/json; charset=utf-8",
                "Accept": "application/json",
                "Accept-Encoding": "identity"
            ]
            let url = "https://api5-normal-sinfonlineb.fqnovel.com/novel/player/multi_video_model/v1/?\(q)"
            return try await RedfruitHttp.request(url: url, headers: headers, body: body, timeoutSeconds: 8)

        case 2:
            var params = Dictionary(uniqueKeysWithValues: DeviceProfile.commonQuery(did: did, iid: iid, cdid: cdid, openudid: openudid))
            params["video_id"] = vid
            let q = Sign.sortedQuery(params)
            let payload: [String: Any] = ["video_id": vid, "video_id_type": 0, "need_all_video_definition": true, "use_os_player": false]
            let body = Array(try JSONSerialization.data(withJSONObject: payload))
            let sig = try PlayerSign.singleHeaders(query: q, body: body, device: did, now: nowMs)
            var headers: [String: String] = [
                "User-Agent": DeviceProfile.ua,
                "Content-Type": "application/json; charset=utf-8",
                "Accept": "application/json",
                "Accept-Encoding": "identity"
            ]
            for (k, v) in sig { headers[k] = v }
            let url = "https://api5-normal-sinfonlineb.fqnovel.com/novel/player/video_model/v1/?\(q)"
            return try await RedfruitHttp.request(url: url, headers: headers, body: body, timeoutSeconds: 8)

        case 3:
            var pairs = DeviceProfile.commonQuery(did: did, iid: iid, cdid: cdid, openudid: openudid)
            pairs.append(("video_id", vid))
            let q = Sign.orderedQuery(pairs)
            let payload: [String: Any] = ["video_id": vid, "video_id_type": 0, "need_all_video_definition": true]
            let body = Array(try JSONSerialization.data(withJSONObject: payload))
            let sig = try PlayerSign.openHeaders(query: q, body: body, now: nowMs)
            var headers: [String: String] = [
                "User-Agent": DeviceProfile.ua,
                "Content-Type": "application/json; charset=utf-8",
                "Accept": "application/json",
                "Accept-Encoding": "identity",
                "Cookie": "install_id=\(iid)"
            ]
            for (k, v) in sig { headers[k] = v }
            let url = "https://api3-normal-sinfonlinea.fqnovel.com/novel/player/video_model/v1/?\(q)"
            return try await RedfruitHttp.request(url: url, headers: headers, body: body, timeoutSeconds: 8)

        case 4:
            let params = Dictionary(uniqueKeysWithValues: DeviceProfile.commonQuery(did: did, iid: iid, cdid: cdid, openudid: openudid))
            let payload: [String: Any] = ["video_id": vid, "video_id_type": 0, "need_all_video_definition": true, "use_os_player": false]
            let body = Array(try JSONSerialization.data(withJSONObject: payload))
            let sig = Sign.sign(values: params, body: body, stamp: nowMs, deviceID: did)
            var headers = RedfruitApi.commonSignedHeaders(state: state, signed: sig, isPost: true)
            headers.removeValue(forKey: "X-Tt-Token")
            let url = "https://api5-normal-sinfonlineb.fqnovel.com/novel/player/multi_video_model/preload/v1?\(sig.query)"
            return try await RedfruitHttp.request(url: url, headers: headers, body: body, timeoutSeconds: 8)

        case 5:
            var params = Dictionary(uniqueKeysWithValues: DeviceProfile.commonQuery(did: did, iid: iid, cdid: cdid, openudid: openudid))
            params["video_id"] = vid
            params["need_all_video_definition"] = "1"
            let sig = Sign.sign(values: params, body: [], stamp: nowMs, deviceID: did)
            var headers = RedfruitApi.commonSignedHeaders(state: state, signed: sig, isPost: false)
            headers.removeValue(forKey: "X-Tt-Token")
            let url = "https://api5-normal-lq.fqnovel.com/reading/bookapi/video_tab/multi_video_model/v/?\(sig.query)"
            return try await RedfruitHttp.request(url: url, headers: headers, body: nil, timeoutSeconds: 8)

        default:
            return nil
        }
    }

    private func parseVideoModelResponse(_ body: [UInt8], vid: String) async -> [MediaSource] {
        guard let root = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any] else { return [] }
        let data = (root["data"] as? [String: Any]) ?? root

        var modelObj: [String: Any]?
        if let entry = data[vid] as? [String: Any] {
            modelObj = extractVideoModel(entry)
        }
        if modelObj == nil {
            modelObj = extractVideoModel(data)
        }
        if modelObj == nil {
            for (_, v) in data {
                if let sub = v as? [String: Any], let m = extractVideoModel(sub) {
                    modelObj = m; break
                }
            }
        }
        guard let model = modelObj else { return [] }

        var sources = parseVideoList(from: model)
        let supported = PlaybackPolicy.supportedCodecs()
        if !sources.contains(where: { supported.contains($0.codecFamily) }),
           let fallbackApi = model["fallback_api"] as? String, !fallbackApi.isEmpty {
            let fb = await fetchFallbackSources(fallbackApi)
            sources.append(contentsOf: fb)
        }
        return sources.sorted { $0.quality < $1.quality }
    }

    private func extractVideoModel(_ node: [String: Any]) -> [String: Any]? {
        if node["video_list"] is [String: Any] { return node }
        if let rawStr = node["video_model"] as? String,
           let d = rawStr.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            return parsed
        }
        if let obj = node["video_model"] as? [String: Any] { return obj }
        if let inner = node["data"] as? [String: Any] { return extractVideoModel(inner) }
        return nil
    }

    private func parseVideoList(from model: [String: Any]) -> [MediaSource] {
        guard let videoList = model["video_list"] as? [String: Any] else { return [] }
        var out = [MediaSource]()
        var seen = Set<String>()
        for (_, val) in videoList {
            guard let item = val as? [String: Any] else { continue }
            guard let mainUrl = decodePlayUrl(item["main_url"] as? String) else { continue }
            let backupUrl = decodePlayUrl(item["backup_url_1"] as? String) ?? ""
            let def = (item["definition"] as? String) ?? ""
            let q = parseQuality(def, height: (item["vheight"] as? NSNumber)?.intValue ?? 0, width: (item["vwidth"] as? NSNumber)?.intValue ?? 0)
            let codec = (item["codec_type"] as? String) ?? (item["vtype"] as? String) ?? "h264"
            let size = (item["size"] as? NSNumber)?.int64Value ?? 0
            let spadeRaw = (item["spade_a"] as? String) ?? ""
            var hexKey = ""
            var encrypted = false
            if !spadeRaw.isEmpty {
                if let k = try? Self.spade(spadeRaw) {
                    hexKey = k
                    encrypted = true
                } else {
                    continue
                }
            }
            let dedup = "\(q):\(PlaybackPolicy.codecFamily(codec)):\(encrypted)"
            if seen.insert(dedup).inserted {
                out.append(MediaSource(
                    url: mainUrl,
                    backupUrl: backupUrl,
                    audioUrl: "",
                    quality: q,
                    definition: "\(q)P",
                    codec: codec,
                    size: size,
                    audioSize: 0,
                    key: hexKey,
                    encrypted: encrypted,
                    isWeb: false,
                    userAgent: DeviceProfile.ua
                ))
            }
        }
        return out
    }

    private func fetchFallbackSources(_ rawApi: String) async -> [MediaSource] {
        let baseUrl = rawApi.hasPrefix("https://") ? rawApi : "https://vas-lf-x.snssdk.com\(rawApi)"
        let urlStr = baseUrl.contains("codec_type=") ? baseUrl.replacingOccurrences(of: #"codec_type=\d+"#, with: "codec_type=3", options: .regularExpression) : baseUrl
        do {
            try RedfruitHttp.assertHost(urlStr, allowed: ["vas-lf-x.snssdk.com", "vas-hl-x.snssdk.com"])
            let resp = try await RedfruitHttp.request(url: urlStr, headers: ["User-Agent": DeviceProfile.ua, "Accept": "application/json"], body: nil, timeoutSeconds: 8)
            guard resp.status == 200,
                  let root = try JSONSerialization.jsonObject(with: Data(resp.body)) as? [String: Any] else { return [] }
            let seed = (root["key_seed"] as? String) ?? ((root["data"] as? [String: Any])?["key_seed"] as? String) ?? ""
            guard let model = extractVideoModel(root),
                  let vlist = model["video_list"] as? [String: Any] else { return [] }
            var out = [MediaSource]()
            for (_, v) in vlist {
                guard let item = v as? [String: Any],
                      let env = item["main_url"] as? String, !env.isEmpty else { continue }
                let decodedUrl: String
                if !seed.isEmpty, let u = try? FallbackUrl.decode(envelope: env, seed: seed) {
                    decodedUrl = u
                } else if let u = decodePlayUrl(env) {
                    decodedUrl = u
                } else { continue }
                let q = parseQuality((item["definition"] as? String) ?? "", height: (item["vheight"] as? NSNumber)?.intValue ?? 0, width: (item["vwidth"] as? NSNumber)?.intValue ?? 0)
                let codec = (item["codec_type"] as? String) ?? "h264"
                let size = (item["size"] as? NSNumber)?.int64Value ?? 0
                out.append(MediaSource(
                    url: decodedUrl, backupUrl: "", audioUrl: "",
                    quality: q, definition: "\(q)P", codec: codec,
                    size: size, audioSize: 0, key: "", encrypted: false,
                    isWeb: false, userAgent: DeviceProfile.ua
                ))
            }
            return out
        } catch {
            return []
        }
    }

    private func decodePlayUrl(_ raw: String?) -> String? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasPrefix("https://") { return s }
        if s.hasPrefix("http://") { return "https://" + s.dropFirst(7) }
        if let decoded = ByteUtils.base64Decode(s) {
            let u = ByteUtils.str(decoded).trimmingCharacters(in: .whitespacesAndNewlines)
            if u.hasPrefix("https://") { return u }
            if u.hasPrefix("http://") { return "https://" + u.dropFirst(7) }
        }
        return nil
    }

    private func parseQuality(_ def: String, height: Int, width: Int) -> Int {
        let digits = def.filter { $0.isNumber }
        if let v = Int(digits), v > 0 { return v }
        let shortSide = min(width, height)
        if shortSide >= 1000 { return 1080 }
        if shortSide >= 680 { return 720 }
        if shortSide >= 460 { return 480 }
        if shortSide >= 300 { return 360 }
        return 720
    }
}
