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
        let padChar = String(UnicodeScalar(decoded[0]))
        guard let keyLength = Int(padChar, radix: 36) else {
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

    private static func biz(_ platform: Int) -> [String: Any] {
        [
            "detail_page_version": 0,
            "device_level": 3,
            "disable_digg_stat": false,
            "need_all_video_definition": true,
            "need_mp4_align": false,
            "use_os_player": false,
            "use_server_dns": false,
            "video_platform": platform
        ]
    }

    private static func sessionCookie(iid: String) -> String {
        "store-region=cn-gd; store-region-src=did; install_id=\(iid)"
    }

    private static func routeCookie(state: AccountState) -> String {
        var parts = [String]()
        for name in ["store-region", "store-region-src"] {
            if let v = state.session.cookies[name], !v.isEmpty, !v.contains("\r"), !v.contains("\n") {
                parts.append("\(name)=\(v)")
            }
        }
        parts.append("install_id=\(state.installId)")
        return parts.joined(separator: "; ")
    }

    func fetchAppSources(anonState: AccountState, vid: String, seriesId: String) async -> [MediaSource] {
        let state = SessionManager.anonymousPlayback(anonState)
        guard !state.deviceId.isEmpty, !state.installId.isEmpty else { return [] }
        let idKey = identityKey(state)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let routes = orderedRoutes(for: idKey, nowMs: nowMs)
        let deadline = Date().addingTimeInterval(8.5)

        for route in routes {
            if Date() >= deadline || Task.isCancelled { break }
            do {
                guard let (resp, ua) = try await executeRoute(route: route, state: state, vid: vid) else { continue }
                let cls = RedfruitHttp.classifyPlayback(resp)
                switch cls {
                case .rejected, .unexpected:
                    recordFailure(idKey: idKey, route: route, empty: false, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
                    return []
                case .empty:
                    if route < 2 { MedusaV5.clearSdiToken(did: state.deviceId, iid: state.installId, cdid: state.cdid) }
                    recordFailure(idKey: idKey, route: route, empty: true, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
                    continue
                case .httpError:
                    recordFailure(idKey: idKey, route: route, empty: false, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
                    continue
                case .jsonCandidate:
                    let parsed = await parseVideoModelResponse(resp.body, vid: vid, userAgent: ua)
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

    private func executeRoute(route: Int, state: AccountState, vid: String) async throws -> (RedfruitHttp.Resp, String)? {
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
            var options = Self.biz(1024)
            options["detail_page_version"] = 18
            options["device_level"] = 4
            let payload: [String: Any] = [
                "biz_param": options,
                "dr_scene": "player",
                "mixed_video_id_map": ["1004": [vid]]
            ]
            let rawJson = try JSONSerialization.data(withJSONObject: payload)
            let gzBody = ByteUtils.gzipUnix(Array(rawJson))
            let signed = try MedusaV5.signPlay(iid: iid, cdid: cdid, did: did, xttdt: xttdt, body: gzBody, stamp: nowMs)
            var headers: [String: String] = [
                "Content-Type": "application/json; charset=utf-8",
                "Content-Encoding": "gzip",
                "Accept-Encoding": "gzip",
                "Accept": "application/json; charset=utf-8,application/x-protobuf",
                "x-vc-bdturing-sdk-version": "4.0.3.cn",
                "X-SS-DP": "8662",
                "lc": "101",
                "x-tt-store-region": "cn-gd",
                "x-tt-store-region-src": "did",
                "Cookie": Self.sessionCookie(iid: iid),
                "x-xs-from-web": "0",
                "Sdk-Version": "2",
                "passport-sdk-version": "5051452",
                "x-reading-request": "\(signed.ticketMs)-1",
                "User-Agent": MedusaV5.uaSession
            ]
            for (k, v) in signed.headers { headers[k] = v }
            let url = "https://\(host)/novel/player/multi_video_model/player/v1?\(signed.query)"
            let resp = try await RedfruitHttp.request(url: url, headers: headers, body: gzBody, timeoutSeconds: 4)
            return (resp, MedusaV5.uaSession)

        case 7, 8:
            let host = route == 7 ? "api5-normal-sinfonlineb.fqnovel.com" : "api5-normal-lq.fqnovel.com"
            let signed = try MedusaV5.signVideoTab(iid: iid, cdid: cdid, did: did, vid: vid, stamp: nowMs)
            var headers: [String: String] = [
                "User-Agent": DeviceProfile.ua,
                "Accept": "application/json"
            ]
            for (k, v) in signed.headers { headers[k] = v }
            let url = "https://\(host)/reading/bookapi/video_tab/multi_video_model/v1/?\(signed.query)"
            let resp = try await RedfruitHttp.request(url: url, headers: headers, body: nil, timeoutSeconds: 4)
            return (resp, DeviceProfile.ua)

        case 6:
            // Normal batch model route (/novel/player/multi_video_model/v1/)
            var bizParam = Self.biz(1024)
            bizParam["device_level"] = 4
            let payload: [String: Any] = [
                "mixed_video_id_map": ["1004": [vid]],
                "biz_param": bizParam
            ]
            let body = Array(try JSONSerialization.data(withJSONObject: payload))
            let params = Dictionary(uniqueKeysWithValues: DeviceProfile.commonQuery(did: did, iid: iid, cdid: cdid, openudid: openudid))
            let sig = Sign.sign(values: params, body: body, stamp: nowMs, deviceID: did)
            var headers = RedfruitApi.commonSignedHeaders(state: state, signed: sig, isPost: true)
            headers.removeValue(forKey: "X-Tt-Token")
            let url = "https://api5-normal-lq.fqnovel.com/novel/player/multi_video_model/v1/?\(sig.query)"
            let resp = try await RedfruitHttp.request(url: url, headers: headers, body: body, timeoutSeconds: 4)
            return (resp, DeviceProfile.ua)

        case 2:
            // Single-video route
            var params = Dictionary(uniqueKeysWithValues: DeviceProfile.commonQuery(did: did, iid: iid, cdid: cdid, openudid: nil))
            params["_rticket"] = String(nowMs)
            let q = Sign.sortedQuery(params)
            let payload: [String: Any] = [
                "biz_param": [
                    "need_all_video_definition": true,
                    "video_platform": 3
                ],
                "content_type": 1,
                "video_id": vid
            ]
            let body = Array(try JSONSerialization.data(withJSONObject: payload))
            let sig = try PlayerSign.singleHeaders(query: q, body: body, device: did, now: nowMs)
            var headers: [String: String] = [
                "User-Agent": DeviceProfile.ua,
                "Accept": "application/json; charset=utf-8,application/x-protobuf",
                "Content-Type": "application/json; charset=utf-8",
                "Sdk-Version": "2",
                "X-XS-From-Web": "0"
            ]
            for (k, v) in sig { headers[k] = v }
            let url = "https://api5-normal-sinfonlineb.fqnovel.com/novel/player/video_model/v1/?\(q)"
            let resp = try await RedfruitHttp.request(url: url, headers: headers, body: body, timeoutSeconds: 4)
            return (resp, DeviceProfile.ua)

        case 3:
            // Shortplay route
            var pairs = DeviceProfile.commonQuery(did: did, iid: iid, cdid: cdid, openudid: nil)
            pairs.append(("_rticket", String(nowMs)))
            let q = Sign.orderedQuery(pairs)
            var b = Self.biz(3)
            b["disable_video_relate_book"] = false
            b["from_video_id"] = ""
            b["source"] = 4
            let payload: [String: Any] = [
                "video_id": vid,
                "content_type": 1004,
                "biz_param": b
            ]
            let body = Array(try JSONSerialization.data(withJSONObject: payload))
            let sig = try PlayerSign.openHeaders(query: q, body: body, now: nowMs)
            var headers: [String: String] = [
                "User-Agent": DeviceProfile.ua,
                "Accept": "application/json; charset=utf-8,application/x-protobuf",
                "Content-Type": "application/json; charset=utf-8",
                "Sdk-Version": "2",
                "X-XS-From-Web": "0",
                "Cookie": Self.routeCookie(state: state)
            ]
            for (k, v) in sig { headers[k] = v }
            let url = "https://api3-normal-sinfonlinea.fqnovel.com/novel/player/video_model/v1/?\(q)"
            let resp = try await RedfruitHttp.request(url: url, headers: headers, body: body, timeoutSeconds: 4)
            return (resp, DeviceProfile.ua)

        case 4:
            // Legacy preload POST route
            let params = Dictionary(uniqueKeysWithValues: DeviceProfile.commonQuery(did: did, iid: iid, cdid: cdid, openudid: openudid))
            let payload: [String: Any] = [
                "mixed_video_id_map": ["1004": [vid]],
                "biz_param": Self.biz(1024),
                "dr_scene": "preload"
            ]
            let body = Array(try JSONSerialization.data(withJSONObject: payload))
            let sig = Sign.sign(values: params, body: body, stamp: nowMs, deviceID: did)
            var headers = RedfruitApi.commonSignedHeaders(state: state, signed: sig, isPost: true)
            headers.removeValue(forKey: "X-Tt-Token")
            let url = "https://api5-normal-sinfonlineb.fqnovel.com/novel/player/multi_video_model/preload/v1?\(sig.query)"
            let resp = try await RedfruitHttp.request(url: url, headers: headers, body: body, timeoutSeconds: 4)
            return (resp, DeviceProfile.ua)

        case 5:
            // Legacy GET route
            var params = Dictionary(uniqueKeysWithValues: DeviceProfile.commonQuery(did: did, iid: iid, cdid: cdid, openudid: openudid))
            params["video_id"] = vid
            params["video_platform"] = "1024"
            params["video_id_type"] = "0"
            params["device_level"] = "1"
            params["need_all_video_definition"] = "1"
            params["need_mp4_align"] = "0"
            params["source"] = "7"
            params["use_os_player"] = "1"
            let sig = Sign.sign(values: params, body: [], stamp: nowMs, deviceID: did)
            var headers = RedfruitApi.commonSignedHeaders(state: state, signed: sig, isPost: false)
            headers.removeValue(forKey: "X-Tt-Token")
            let url = "https://api5-normal-lq.fqnovel.com/reading/bookapi/video_tab/multi_video_model/v/?\(sig.query)"
            let resp = try await RedfruitHttp.request(url: url, headers: headers, body: nil, timeoutSeconds: 4)
            return (resp, DeviceProfile.ua)

        default:
            return nil
        }
    }

    private func parseVideoModelResponse(_ body: [UInt8], vid: String, userAgent: String) async -> [MediaSource] {
        guard let root = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any] else { return [] }
        let code = (root["code"] as? NSNumber)?.intValue ?? (root["Code"] as? NSNumber)?.intValue ?? -1
        guard code == 0 else { return [] }
        let data = (root["data"] as? [String: Any]) ?? root
        let rows = (data["video_model_data"] as? [String: Any]) ?? data

        var entry: [String: Any]? = rows[vid] as? [String: Any]
        if entry == nil && rows["video_model"] != nil {
            entry = rows
        }
        guard let matchedEntry = entry, let rawModel = matchedEntry["video_model"] else { return [] }

        var modelObj: [String: Any]?
        if let dict = rawModel as? [String: Any] {
            modelObj = dict
        } else if let str = rawModel as? String {
            if let d = str.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                modelObj = parsed
            } else if let decoded = ByteUtils.base64Decode(str),
                      let parsed = try? JSONSerialization.jsonObject(with: Data(decoded)) as? [String: Any] {
                modelObj = parsed
            }
        }
        guard let model = modelObj else { return [] }
        if let modelItem = model["item_id"] as? String, !modelItem.isEmpty, modelItem != vid {
            return []
        }

        var sources = parseVideoList(from: model, userAgent: userAgent)
        let supported = PlaybackPolicy.supportedCodecs()
        let hasUnsupported = sources.isEmpty || sources.contains(where: { !supported.contains($0.codecFamily) })
        if hasUnsupported {
            let recipe = extractFallbackRecipe(model["fallback_api"])
            if !recipe.isEmpty {
                let videoModelId = (model["video_id"] as? String) ?? ""
                let extra = await fetchFallbackSources(recipe: recipe, videoModelId: videoModelId, primary: sources, userAgent: userAgent)
                for s in extra {
                    if !sources.contains(where: { $0.quality == s.quality && $0.codecFamily == s.codecFamily }) {
                        sources.append(s)
                    }
                }
            }
        }
        return sources.sorted { a, b in
            if a.quality != b.quality { return a.quality < b.quality }
            return a.size < b.size
        }
    }

    private func parseVideoList(from model: [String: Any], userAgent: String) -> [MediaSource] {
        var rows: [[String: Any]] = []
        if let arr = model["video_list"] as? [[String: Any]] {
            rows = arr
        } else if let arrAny = model["video_list"] as? [Any] {
            rows = arrAny.compactMap { $0 as? [String: Any] }
        } else if let map = model["video_list"] as? [String: Any] {
            rows = map.values.compactMap { $0 as? [String: Any] }
        }
        guard !rows.isEmpty else { return [] }

        let seed = (model["key_seed"] as? String) ?? ""
        var out = [MediaSource]()
        var seen = Set<String>()

        for item in rows {
            let meta = (item["video_meta"] as? [String: Any]) ?? [:]
            let rawMain = (item["main_url"] as? String) ?? ""
            let rawBackup = (item["backup_url"] as? String) ?? (item["backup_url_1"] as? String) ?? ""
            let rawCandidate = rawMain.isEmpty ? rawBackup : rawMain

            let mainUrl: String
            if !seed.isEmpty && !rawCandidate.hasPrefix("https://") {
                guard let decoded = try? FallbackUrl.decode(envelope: rawCandidate, seed: seed),
                      decoded.hasPrefix("https://") else { continue }
                mainUrl = decoded
            } else if let decoded = decodePlayUrl(rawCandidate) {
                mainUrl = decoded
            } else {
                continue
            }

            let backupUrl = decodePlayUrl(rawBackup) ?? ""
            let label = firstNonEmpty(
                item["quality_desc"] as? String,
                item["definition"] as? String,
                meta["quality_desc"] as? String,
                meta["definition"] as? String
            )
            let width = intNum(item["vwidth"]) ?? intNum(item["width"]) ?? intNum(meta["vwidth"]) ?? intNum(meta["width"]) ?? 0
            let height = intNum(item["vheight"]) ?? intNum(item["height"]) ?? intNum(meta["vheight"]) ?? intNum(meta["height"]) ?? 0
            let q = parseQuality(label, height: height, width: width)
            if q <= 0 { continue }

            let codec = firstNonEmpty(
                item["codec_type"] as? String,
                meta["codec_type"] as? String,
                item["vtype"] as? String
            ).lowercased()

            let size = int64Num(item["size"]) ?? int64Num(item["file_size"]) ?? int64Num(meta["size"]) ?? 0

            let encInfo = item["encrypt_info"] as? [String: Any]
            let spadeRaw = firstNonEmpty(
                encInfo?["spade_a"] as? String,
                item["spade_a"] as? String
            )
            let isMarkedEncrypted = boolNum(encInfo?["encrypt"]) ?? boolNum(item["encrypt"]) ?? false
            if isMarkedEncrypted && spadeRaw.isEmpty { continue }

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
                    codec: codec.isEmpty ? "h264" : codec,
                    size: size,
                    audioSize: 0,
                    key: hexKey,
                    encrypted: encrypted,
                    isWeb: false,
                    userAgent: userAgent
                ))
            }
        }
        return out
    }

    private func extractFallbackRecipe(_ raw: Any?) -> String {
        var value: Any? = raw
        for _ in 0..<5 {
            if let dict = value as? [String: Any] {
                value = dict["fallback_api"]
            } else if let arr = value as? [Any] {
                value = arr.first
            } else if let str = value as? String {
                let s = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if s.hasPrefix("https://") { return s }
                if let d = s.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: d) {
                    value = parsed
                } else {
                    return ""
                }
            } else {
                return ""
            }
        }
        return ""
    }

    private func fallbackHevcRecipe(_ recipe: String) -> String {
        guard !recipe.isEmpty else { return "" }
        if let range = recipe.range(of: #"([?&]codec_type=)[^&#]*"#, options: .regularExpression) {
            let matched = String(recipe[range])
            let prefix = matched.components(separatedBy: "=").first ?? ""
            return recipe.replacingCharacters(in: range, with: "\(prefix)=3")
        }
        return recipe + (recipe.contains("?") ? "&" : "?") + "codec_type=3"
    }

    private func fetchFallbackSources(recipe: String, videoModelId: String, primary: [MediaSource], userAgent: String) async -> [MediaSource] {
        do {
            try RedfruitHttp.assertHost(recipe, allowed: ["vas-lf-x.snssdk.com", "vas-hl-x.snssdk.com"])
            let headers = ["User-Agent": DeviceProfile.uaPlayer, "Accept": "application/json"]
            let resp = try await RedfruitHttp.request(url: recipe, headers: headers, body: nil, timeoutSeconds: 4)
            guard resp.status == 200 else { return [] }
            var extra = parseFallbackBody(resp.body, videoModelId: videoModelId, userAgent: userAgent)

            let supported = PlaybackPolicy.supportedCodecs()
            let missingQuality = primary.contains { orig in
                !supported.contains(orig.codecFamily) && !extra.contains(where: { $0.quality == orig.quality && supported.contains($0.codecFamily) })
            }
            if missingQuality {
                let hevcUrl = fallbackHevcRecipe(recipe)
                if hevcUrl != recipe {
                    try RedfruitHttp.assertHost(hevcUrl, allowed: ["vas-lf-x.snssdk.com", "vas-hl-x.snssdk.com"])
                    let hResp = try await RedfruitHttp.request(url: hevcUrl, headers: headers, body: nil, timeoutSeconds: 4)
                    if hResp.status == 200 {
                        let hevcList = parseFallbackBody(hResp.body, videoModelId: videoModelId, userAgent: userAgent)
                        for s in hevcList where !extra.contains(where: { $0.quality == s.quality && $0.codecFamily == s.codecFamily }) {
                            extra.append(s)
                        }
                    }
                }
            }
            return extra
        } catch {
            return []
        }
    }

    private func parseFallbackBody(_ body: [UInt8], videoModelId: String, userAgent: String) -> [MediaSource] {
        guard let envelope = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any],
              (envelope["code"] as? NSNumber)?.intValue == 0,
              let videoInfo = envelope["video_info"] as? [String: Any],
              (videoInfo["code"] as? NSNumber)?.intValue == 0,
              let model = videoInfo["data"] as? [String: Any] else { return [] }
        let returnedId = (model["video_id"] as? String) ?? ""
        if !videoModelId.isEmpty && !returnedId.isEmpty && returnedId != videoModelId { return [] }
        let seed = (model["key_seed"] as? String) ?? ""
        guard !seed.isEmpty, let rows = model["video_list"] as? [String: Any] else { return [] }

        var normalized = [[String: Any]]()
        for val in rows.values {
            guard var row = val as? [String: Any] else { continue }
            let family = PlaybackPolicy.codecFamily((row["codec_type"] as? String) ?? "")
            guard family == "avc" || family == "hevc" else { continue }
            let spadeVal = (row["spade_a"] as? String) ?? ""
            if (boolNum(row["encrypt"]) ?? false) && spadeVal.isEmpty { continue }
            guard let env = row["main_url"] as? String,
                  let decodedUrl = try? FallbackUrl.decode(envelope: env, seed: seed) else { continue }
            row["main_url"] = decodedUrl
            row["encrypt_info"] = ["spade_a": spadeVal]
            normalized.append(row)
        }
        guard !normalized.isEmpty else { return [] }
        let adapted: [String: Any] = [
            "video_duration": model["video_duration"] ?? 0,
            "video_list": normalized
        ]
        return parseVideoList(from: adapted, userAgent: userAgent)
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
        if let range = def.range(of: #"\d{3,4}"#, options: .regularExpression),
           let v = Int(def[range]), v > 0 {
            return v
        }
        let shortSide = min(width, height)
        return shortSide > 0 ? shortSide : 0
    }

    private func firstNonEmpty(_ vals: String?...) -> String {
        for v in vals {
            if let s = v?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
        }
        return ""
    }

    private func intNum(_ v: Any?) -> Int? {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    private func int64Num(_ v: Any?) -> Int64? {
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String { return Int64(s) }
        return nil
    }

    private func boolNum(_ v: Any?) -> Bool? {
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        if let s = v as? String { return s == "true" || s == "1" }
        return nil
    }
}
