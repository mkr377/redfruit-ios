import Foundation

final class RedfruitApi {
    static let base = "https://api5-normal-lq.fqnovel.com"
    static let registerUrl = "https://log.snssdk.com/service/2/device_register/"
    static let webBase = "https://hongguoduanju.com"
    static let passportCommonQuery = "aid=513755&passport_jssdk_version=3.4.10&passport_jssdk_type=normal&account_sdk_source=web&is_from_ttaccountsdk=1&language=zh"

    private static let lock = NSLock()
    private static var searchVariantIndex = 0
    private static var creatorWorksVariantIndex = 0

    static func commonSignedHeaders(state: AccountState, signed: Sign.Signed, isPost: Bool) -> [String: String] {
        var headers: [String: String] = [
            "User-Agent": DeviceProfile.ua,
            "Accept": "application/json",
            "Accept-Encoding": "identity",
            "X-XS-From-Web": "0",
            "Sdk-Version": "2",
            "Passport-Sdk-Version": "6031190",
            "X-SS-DP": DeviceProfile.aid,
            "X-Tt-Store-Region": state.session.cookies["store-region"] ?? "cn",
            "X-Tt-Store-Region-Src": "did"
        ]
        if !state.cookieHeader.isEmpty { headers["Cookie"] = state.cookieHeader }
        if let tok = state.session.token, !tok.isEmpty { headers["X-Tt-Token"] = tok }
        if isPost { headers["Content-Type"] = "application/json; charset=utf-8" }
        for (k, v) in signed.headers { headers[k] = v }
        return headers
    }

    // MARK: - Device Registration

    static func registerDevice(state: AccountState) async throws -> AccountState {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let ts = nowMs / 1000
        let regBody = try SessionManager.registrationBody(state: state, stamp: nowMs)
        var params = Dictionary(uniqueKeysWithValues: DeviceProfile.commonQuery(
            did: "", iid: "", cdid: state.cdid, openudid: state.openudid
        ))
        params["tt_data"] = "a"
        params["ts"] = String(ts)
        params["_rticket"] = String(nowMs)
        params["package"] = DeviceProfile.packageName
        let q = Sign.sortedQuery(params)
        let nonce = Int(ByteUtils.rdLE32(ByteUtils.randomBytes(4), 0) & 0xffff)
        let headers: [String: String] = [
            "User-Agent": DeviceProfile.ua,
            "Content-Type": "application/octet-stream;tt-data=a",
            "Accept": "application/json; charset=utf-8,application/x-protobuf",
            "Content-Encoding": "gzip",
            "X-Tt-Request-Tag": "t=0;n=1",
            "Log-Encode-Type": "gzip",
            "Lc": "102",
            "Sdk-Version": "2",
            "Passport-Sdk-Version": "60755",
            "Passport-Sdk-Settings": "device_transfer_s_0,device_transfer_ab_1",
            "X-SS-DP": DeviceProfile.aid,
            "X-Vc-Bdturing-Sdk-Version": "4.0.3.cn",
            "X-Tt-Store-Region": "cn",
            "X-Tt-Store-Region-Src": "did",
            "X-Khronos": String(ts),
            "X-Argus": ByteUtils.base64Encode(ByteUtils.le32(ts)),
            "X-SS-Req-Ticket": String(nowMs),
            "X-SS-STUB": ByteUtils.hex(ByteUtils.md5(regBody)),
            "X-Gorgon": Sign.gorgon(query: q, body: regBody, ts: ts, nonce: nonce)
        ]
        let resp = try await RedfruitHttp.request(url: "\(registerUrl)?\(q)", headers: headers, body: regBody, timeoutSeconds: 15)
        guard resp.status == 200 else {
            throw NSError(domain: "RedfruitApi", code: resp.status, userInfo: [NSLocalizedDescriptionKey: "设备注册失败 HTTP \(resp.status)"])
        }
        let cookies = RedfruitHttp.parseSetCookies(from: resp)
        return try SessionManager.applyRegistration(state: state, responseBody: resp.body, cookies: cookies)
    }

    private static var registerTask: Task<AccountState, Error>?
    private static var lastPlaybackRegAttemptMs: Int64 = 0

    static func ensureRegistered(_ state: AccountState) async throws -> AccountState {
        if state.session.registered && !state.deviceId.isEmpty && !state.installId.isEmpty {
            return state
        }
        lock.lock()
        if let existing = registerTask {
            lock.unlock()
            return try await existing.value
        }
        let task = Task<AccountState, Error> {
            defer {
                lock.lock()
                registerTask = nil
                lock.unlock()
            }
            let reg = try await registerDevice(state: state)
            RedfruitStore.shared.saveState(reg)
            return reg
        }
        registerTask = task
        lock.unlock()
        return try await task.value
    }

    // MARK: - Signed API Call

    static func callText(
        state: AccountState,
        path: String,
        query: [String: String] = [:],
        body: String? = nil,
        isWrite: Bool = false
    ) async throws -> String {
        var params = Dictionary(uniqueKeysWithValues: DeviceProfile.commonQuery(
            did: state.deviceId, iid: state.installId, cdid: state.cdid, openudid: state.openudid
        ))
        for (k, v) in query { params[k] = v }
        let bodyBytes = body.map { ByteUtils.utf8($0) } ?? []
        let attempts = isWrite ? 1 : 3
        let delays: [UInt64] = [300_000_000, 900_000_000]

        for attempt in 0..<attempts {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let signed = Sign.sign(values: params, body: bodyBytes, stamp: nowMs, deviceID: state.deviceId)
            let headers = commonSignedHeaders(state: state, signed: signed, isPost: body != nil)
            let url = "\(base)\(path)?\(signed.query)"
            let resp = try await RedfruitHttp.request(url: url, headers: headers, body: body != nil ? bodyBytes : nil, timeoutSeconds: 18)
            if resp.stopsRetry {
                throw NSError(domain: "RedfruitApi", code: resp.status, userInfo: [NSLocalizedDescriptionKey: "请求受限 HTTP \(resp.status)"])
            }
            if resp.status != 200 {
                if attempt + 1 < attempts {
                    try? await Task.sleep(nanoseconds: delays[min(attempt, delays.count - 1)])
                    continue
                }
                throw NSError(domain: "RedfruitApi", code: resp.status, userInfo: [NSLocalizedDescriptionKey: "服务响应异常 HTTP \(resp.status)"])
            }
            let text = resp.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                if attempt + 1 < attempts {
                    try? await Task.sleep(nanoseconds: delays[min(attempt, delays.count - 1)])
                    continue
                }
                throw NSError(domain: "RedfruitApi", code: -10, userInfo: [NSLocalizedDescriptionKey: "服务返回空响应"])
            }
            return text
        }
        throw NSError(domain: "RedfruitApi", code: -11, userInfo: [NSLocalizedDescriptionKey: "请求失败"])
    }

    // MARK: - Login (QR Code & Account Info)

    struct QrLoginPayload {
        let token: String
        let qrBase64: String
        let expireTime: Int64
        let title: String
        let desc: String
    }

    static func getLoginQrCode() async throws -> QrLoginPayload {
        let url = "\(webBase)/passport/web/get_qrcode/?\(passportCommonQuery)&next=https%3A%2F%2Fhongguoduanju.com%2F"
        let headers = ["User-Agent": DeviceProfile.uaWebView, "Referer": "\(webBase)/", "Accept": "application/json"]
        let resp = try await RedfruitHttp.request(url: url, headers: headers, body: nil, timeoutSeconds: 15)
        guard resp.status == 200,
              let root = try JSONSerialization.jsonObject(with: Data(resp.body)) as? [String: Any],
              let data = root["data"] as? [String: Any],
              let token = data["token"] as? String, !token.isEmpty,
              let qr = data["qrcode"] as? String, !qr.isEmpty else {
            throw NSError(domain: "RedfruitApi", code: 100, userInfo: [NSLocalizedDescriptionKey: "获取二维码失败"])
        }
        var title = "请使用红果App扫码登录"
        var desc = ""
        if let cwRaw = data["copywriting"] as? String,
           let cwData = cwRaw.data(using: .utf8),
           let cw = try? JSONSerialization.jsonObject(with: cwData) as? [String: Any] {
            if let t = cw["title"] as? String, !t.isEmpty { title = t }
            if let d = cw["desc"] as? String {
                desc = d.replacingOccurrences(of: #"\[/?color[^\]]*\]"#, with: "", options: .regularExpression)
            }
        }
        let expire = (data["expire_time"] as? NSNumber)?.int64Value ?? 0
        return QrLoginPayload(token: token, qrBase64: qr, expireTime: expire, title: title, desc: desc)
    }

    enum QrPollStatus {
        case waiting
        case scanned
        case expired
        case confirmed(cookies: [String: String])
    }

    static func pollLoginQrCode(token: String) async throws -> QrPollStatus {
        let encToken = Sign.esc(token)
        let url = "\(webBase)/passport/web/check_qrconnect/?\(passportCommonQuery)&next=https%3A%2F%2Fhongguoduanju.com%2F&token=\(encToken)"
        let headers = ["User-Agent": DeviceProfile.uaWebView, "Referer": "\(webBase)/", "Accept": "application/json"]
        let resp = try await RedfruitHttp.request(url: url, headers: headers, body: nil, timeoutSeconds: 12)
        guard resp.status == 200,
              let root = try JSONSerialization.jsonObject(with: Data(resp.body)) as? [String: Any],
              let data = root["data"] as? [String: Any] else {
            return .waiting
        }
        let statusStr = "\(data["status"] ?? "")".lowercased()
        if statusStr == "2" || statusStr == "scanned" { return .scanned }
        if statusStr == "5" || statusStr == "expired" { return .expired }
        if statusStr == "3" || statusStr == "confirmed" {
            var cookies = RedfruitHttp.parseSetCookies(from: resp)
            if (cookies["sessionid"] ?? "").isEmpty && (cookies["sessionid_ss"] ?? "").isEmpty,
               let redirect = data["redirect_url"] as? String,
               redirect.hasPrefix("https://hongguoduanju.com/") {
                var rHeaders = headers
                if !cookies.isEmpty {
                    rHeaders["Cookie"] = cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
                }
                if let rResp = try? await RedfruitHttp.request(url: redirect, headers: rHeaders, body: nil, timeoutSeconds: 12) {
                    for (k, v) in RedfruitHttp.parseSetCookies(from: rResp) { cookies[k] = v }
                }
            }
            return .confirmed(cookies: cookies)
        }
        return .waiting
    }

    static func verifyAccount(state: AccountState, cookies: [String: String]) async throws -> AccountState {
        let regState = try await ensureRegistered(state)
        let url = "\(webBase)/passport/account/info/v2/?\(passportCommonQuery)"
        let cookieHeader = cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
        let headers = [
            "User-Agent": DeviceProfile.uaWebView,
            "Referer": "\(webBase)/",
            "Accept": "application/json",
            "Cookie": cookieHeader
        ]
        let resp = try await RedfruitHttp.request(url: url, headers: headers, body: nil, timeoutSeconds: 15)
        var merged = cookies
        for (k, v) in RedfruitHttp.parseSetCookies(from: resp) { merged[k] = v }
        return try SessionManager.finishAccount(state: regState, infoText: resp.text, cookies: merged)
    }

    static func refreshProfile(state: AccountState) async -> AccountState {
        guard state.isLoggedIn else { return state }
        var current = state
        if let text = try? await callText(state: current, path: "/reading/user/info/v") {
            current = SessionManager.updateProfile(state: current, infoText: text)
        }
        if (current.profile?.avatar ?? "").isEmpty {
            let url = "\(webBase)/passport/account/info/v2/?\(passportCommonQuery)"
            let headers = ["User-Agent": DeviceProfile.uaWebView, "Referer": "\(webBase)/", "Cookie": current.cookieHeader]
            if let resp = try? await RedfruitHttp.request(url: url, headers: headers, body: nil, timeoutSeconds: 10) {
                current = SessionManager.updateProfile(state: current, infoText: resp.text)
            }
        }
        return current
    }

    // MARK: - Feed / Recommendations

    private static let defaultCellIds: [String: String] = [
        "16": "7294257141911650341",
        "36": "7597343008509411390",
        "39": "7650476176527343678"
    ]

    private static func buildFeedQuery(
        channel: String,
        offset: Int,
        sessionId: String,
        cellId: String,
        planId: String,
        context: FeedContext?,
        isNext: Bool
    ) -> [String: String] {
        var q: [String: String] = [
            "bottom_tab_type": "7",
            "need_personal_recommend": "1",
            "video_type_preferences_str": "[]",
            "tab_type": channel,
            "offset": String(offset),
            "session_id": sessionId
        ]
        if let ctx = context {
            q["client_template"] = "7"
            q["filter_ids"] = ctx.filterIds.prefix(80).joined(separator: ",")
            if !ctx.sessionUuid.isEmpty { q["session_uuid"] = ctx.sessionUuid }
            let firstScreenNums = ctx.firstScreenImpressions.compactMap { Int64($0) }
            let latestStr = ctx.latestImpressions.prefix(30).joined(separator: ",")
            var refreshObj: [String: Any] = [
                "first_screen_impression_gids": firstScreenNums,
                "latest_impression_gids": latestStr,
                "has_active_refresh": false
            ]
            if ctx.refreshType > 0 { refreshObj["refresh_type"] = ctx.refreshType }
            if let d = try? JSONSerialization.data(withJSONObject: refreshObj) {
                q["refresh_action_info"] = String(decoding: d, as: UTF8.self)
            }
            if !isNext {
                q["is_video_feed_tab_first_request_cold_start"] = (ctx.refreshType == 3) ? "true" : "false"
                if !ctx.lastViewSeriesId.isEmpty { q["last_view_series_id"] = ctx.lastViewSeriesId }
            } else if let d = try? JSONSerialization.data(withJSONObject: firstScreenNums) {
                q["first_screen_impression_gids"] = String(decoding: d, as: UTF8.self)
            }
        }
        if isNext {
            q["client_req_type"] = (context?.coldStart == true) ? "1" : "2"
            q["client_template"] = "7"
            q["change_type"] = "0"
            q["category_id"] = "0"
            q["cell_sub_id"] = "0"
            q["limit"] = "0"
            q["cell_id"] = cellId.isEmpty ? (defaultCellIds[channel] ?? "7294257141911650341") : cellId
            q["plan_id"] = planId.isEmpty ? (channel == "16" ? "7294257258253254693" : "0") : planId
            return q
        }
        q["landing_bottom_tab_type"] = "7"
        q["device_level"] = "1"
        q["screen_width_px"] = "466"
        q["is_horizontal_screen"] = "false"
        q["disable_digg_stat"] = "false"
        q["auth_aweme"] = "true"
        q["auth_backward"] = "true"
        q["has_video_cache"] = "false"
        q["last_tab_type"] = "0"
        q["last_tab_index"] = "0"
        q["tab_index"] = "0"
        q["req_rank_category_id"] = "0"
        q["client_req_type"] = context == nil ? "1" : (context!.coldStart ? "3" : "2")
        return q
    }

    static func feed(
        state: AccountState,
        channel: String,
        offset: Int = 0,
        sessionId: String = "",
        cellId: String = "",
        planId: String = "",
        context: FeedContext? = nil
    ) async throws -> FeedPage {
        let isNext = offset > 0 || !cellId.isEmpty
        let path = isNext ? "/reading/bookapi/bookmall/cell/change/v" : "/reading/bookapi/bookmall/tab/v"
        let q = buildFeedQuery(channel: channel, offset: offset, sessionId: sessionId, cellId: cellId, planId: planId, context: context, isNext: isNext)
        let text = try await callText(state: state, path: path, query: q)
        let page = parseFeedPage(text: text, channel: channel, offset: offset, fallbackCellId: cellId, fallbackPlanId: planId)
        // Official 2-step opening flow: tab/v gives landing cell_id/plan_id, then cell/change/v fetches personalized feed.
        if !isNext, let ctx = context, ctx.coldStart, !page.cellId.isEmpty {
            let q2 = buildFeedQuery(channel: channel, offset: 0, sessionId: page.sessionId, cellId: page.cellId, planId: page.planId, context: ctx, isNext: true)
            if let text2 = try? await callText(state: state, path: "/reading/bookapi/bookmall/cell/change/v", query: q2) {
                let next = parseFeedPage(text: text2, channel: channel, offset: 0, fallbackCellId: page.cellId, fallbackPlanId: page.planId)
                if !next.dramas.isEmpty {
                    return FeedPage(
                        dramas: next.dramas,
                        nextOffset: next.nextOffset,
                        hasMore: next.hasMore,
                        sessionId: next.sessionId.isEmpty ? page.sessionId : next.sessionId,
                        cellId: page.cellId,
                        planId: page.planId.isEmpty ? next.planId : page.planId,
                        creatorMatch: next.creatorMatch
                    )
                }
            }
        }
        return page
    }

    private static func parseFeedPage(text: String, channel: String, offset: Int, fallbackCellId: String, fallbackPlanId: String) -> FeedPage {
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let data = root["data"] as? [String: Any] else {
            return FeedPage(dramas: [], nextOffset: offset, hasMore: false, sessionId: "", cellId: fallbackCellId, planId: fallbackPlanId, creatorMatch: nil)
        }
        var cellId = fallbackCellId
        var planId = fallbackPlanId
        var sessionId = strVal(data["session_id"])
        var meta: [String: Any] = data
        var dramas = [Drama]()
        var seen = Set<String>()

        if let cellView = data["cell_view"] as? [String: Any] {
            let cid = strVal(cellView["cell_id_str"]).isEmpty ? strVal(cellView["cell_id"]) : strVal(cellView["cell_id_str"])
            if !cid.isEmpty { cellId = cid }
            let pid = strVal(cellView["plan_id"])
            if !pid.isEmpty { planId = pid }
            collectDramas(from: cellView["cell_data"], into: &dramas, seen: &seen, depth: 0)
        }
        if dramas.isEmpty, let tabs = data["tab_item"] as? [[String: Any]] {
            let chosen = tabs.first { strVal($0["tab_type"]) == channel } ?? tabs.first
            if let tab = chosen {
                meta = tab
                let tabSess = strVal(tab["session_id"])
                if !tabSess.isEmpty { sessionId = tabSess }
                let tabPlan = strVal(tab["feed_plan"])
                if !tabPlan.isEmpty { planId = tabPlan }
                if let cells = tab["cell_data"] as? [[String: Any]] {
                    for c in cells {
                        let cid = strVal(c["cell_id_str"]).isEmpty ? strVal(c["cell_id"]) : strVal(c["cell_id_str"])
                        let beforeCount = dramas.count
                        collectDramas(from: c, into: &dramas, seen: &seen, depth: 0)
                        if cellId.isEmpty && !cid.isEmpty && dramas.count > beforeCount { cellId = cid }
                        let pid = strVal(c["plan_id"])
                        if planId.isEmpty && !pid.isEmpty { planId = pid }
                    }
                } else {
                    collectDramas(from: tab, into: &dramas, seen: &seen, depth: 0)
                }
            }
        }
        if planId.isEmpty {
            let dp = strVal(data["feed_plan"])
            if !dp.isEmpty { planId = dp }
            else if !strVal(data["bookstore_id"]).isEmpty { planId = strVal(data["bookstore_id"]) }
        }
        if dramas.isEmpty {
            collectDramas(from: data, into: &dramas, seen: &seen, depth: 0)
        }
        let nextOffset = intVal(meta["next_offset"]) ?? intVal(data["next_offset"]) ?? (offset + dramas.count)
        let hasMore = (boolVal(meta["has_more"]) ?? boolVal(meta["bottom_unlimited"]) ?? boolVal(data["has_more"])) ?? !dramas.isEmpty
        return FeedPage(
            dramas: dramas,
            nextOffset: nextOffset,
            hasMore: hasMore,
            sessionId: sessionId,
            cellId: cellId.isEmpty ? (defaultCellIds[channel] ?? "") : cellId,
            planId: planId,
            creatorMatch: nil
        )
    }

    // MARK: - Ranking Categories & Lists

    static func rankCategories(state: AccountState) async throws -> [RankCategory] {
        let q: [String: String] = [
            "tab_type": "26", "client_req_type": "1", "client_template": "1",
            "category_id": "0", "limit": "10", "cell_sub_id": "0", "gender": "1",
            "cell_id": "7470092475068071998", "offset": "0"
        ]
        let text = try await callText(state: state, path: "/reading/bookapi/bookmall/cell/change/v", query: q)
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw NSError(domain: "RedfruitApi", code: -1, userInfo: [NSLocalizedDescriptionKey: "榜单配置解析失败"])
        }
        let code = intVal(root["code"]) ?? 0
        if code != 0 {
            let msg = strVal(root["message"])
            throw NSError(domain: "RedfruitApi", code: code, userInfo: [NSLocalizedDescriptionKey: msg.isEmpty ? "榜单服务异常(\(code))" : msg])
        }
        guard let data = root["data"] as? [String: Any],
              let cellView = data["cell_view"] as? [String: Any],
              let selector = cellView["cell_selector"] as? [String: Any],
              let outer = selector["outer_row"] as? [String: Any],
              let items = outer["items"] as? [[String: Any]] else { return [] }

        return items.compactMap { catObj in
            let cid = firstNonEmpty(strVal(catObj["selector_item_id"]), strVal(catObj["id"]))
            let cname = firstNonEmpty(strVal(catObj["show_name"]), strVal(catObj["name"]))
            guard !cid.isEmpty || !cname.isEmpty else { return nil }
            let subSelector = catObj["sub_cell_selector"] as? [String: Any]
            let subOuter = subSelector?["outer_row"] as? [String: Any]
            let subItems = (subOuter?["items"] as? [[String: Any]])
                ?? ((catObj["sub_row"] as? [String: Any])?["items"] as? [[String: Any]])
                ?? (catObj["sub_items"] as? [[String: Any]])
                ?? []
            let subs: [RankSub] = subItems.compactMap { subObj in
                let sid = firstNonEmpty(strVal(subObj["selector_item_id"]), strVal(subObj["id"]))
                let sname = firstNonEmpty(strVal(subObj["show_name"]), strVal(subObj["name"]))
                guard !sid.isEmpty || !sname.isEmpty else { return nil }
                let panelSelector = subObj["panel_selector"] as? [String: Any]
                let innerRows = (panelSelector?["inner_rows"] as? [[String: Any]])
                    ?? ((subObj["panel"] as? [String: Any])?["groups"] as? [[String: Any]])
                    ?? []
                let groups: [RankPanelGroup] = innerRows.compactMap { gObj in
                    let gname = firstNonEmpty(strVal(gObj["row_name"]), strVal(gObj["name"]))
                    let optsRaw = (gObj["items"] as? [[String: Any]]) ?? []
                    let opts = optsRaw.compactMap { o -> RankPanelOption? in
                        let oid = firstNonEmpty(strVal(o["selector_item_id"]), strVal(o["id"]))
                        let oname = firstNonEmpty(strVal(o["show_name"]), strVal(o["name"]))
                        return (!oid.isEmpty && !oname.isEmpty) ? RankPanelOption(id: oid, name: oname) : nil
                    }
                    return opts.isEmpty ? nil : RankPanelGroup(id: strVal(gObj["id"]).isEmpty ? gname : strVal(gObj["id"]), name: gname, options: opts)
                }
                return RankSub(id: sid, name: sname, panelGroups: groups)
            }
            return RankCategory(id: cid, name: cname, subs: subs)
        }
    }

    static func rankList(
        state: AccountState,
        categoryId: String,
        subId: String,
        panelId: String = "",
        offset: Int = 0,
        sessionId: String = ""
    ) async throws -> RankPage {
        var q: [String: String] = [
            "tab_type": "26",
            "client_req_type": offset == 0 ? "1" : "2",
            "client_template": "1",
            "category_id": "0",
            "limit": "10",
            "cell_sub_id": "0",
            "gender": "1",
            "cell_id": "7470092475068071998",
            "offset": String(offset)
        ]
        if !sessionId.isEmpty { q["session_id"] = sessionId }
        if !categoryId.isEmpty { q["selected_items"] = categoryId }
        if !subId.isEmpty { q["sub_selected_items"] = subId }
        if !panelId.isEmpty { q["panel_selected_items"] = panelId }
        let text = try await callText(state: state, path: "/reading/bookapi/bookmall/cell/change/v", query: q)
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return RankPage(items: [], nextOffset: offset, hasMore: false, sessionId: sessionId)
        }
        let code = intVal(root["code"]) ?? 0
        if code != 0 {
            let msg = strVal(root["message"])
            throw NSError(domain: "RedfruitApi", code: code, userInfo: [NSLocalizedDescriptionKey: msg.isEmpty ? "榜单请求失败(\(code))" : msg])
        }
        guard let data = root["data"] as? [String: Any] else {
            return RankPage(items: [], nextOffset: offset, hasMore: false, sessionId: sessionId)
        }
        let cellView = (data["cell_view"] as? [String: Any]) ?? data
        let cellData = (cellView["cell_data"] as? [[String: Any]]) ?? []
        var items = [RankItem]()
        for (idx, row) in cellData.enumerated() {
            let vArr = (row["video_data"] as? [[String: Any]]) ?? []
            guard let v = vArr.first ?? (row["video_detail"] as? [String: Any]) ?? row as [String: Any]?,
                  var drama = parseDramaNode(v) else { continue }
            let intro = firstNonEmpty(drama.intro, strVal(v["video_desc"]))
            let cover = drama.cover.hasPrefix("http://") ? "https://" + drama.cover.dropFirst(7) : drama.cover
            var score = strVal(v["score"])
            var tags = [String]()
            if let subList = v["sub_title_list"] as? [[String: Any]] {
                for s in subList {
                    let dt = intVal(s["data_type"]) ?? 0
                    let t = firstNonEmpty(strVal(s["content"]), strVal(s["text"]))
                    if dt == 3 && !t.isEmpty { tags.append(t) }
                }
            }
            var heat = drama.heat
            if let secList = v["secondary_info_list"] as? [[String: Any]] {
                for s in secList {
                    let t = firstNonEmpty(strVal(s["content"]), strVal(s["text"]))
                    let recType = intVal(s["rec_type"]) ?? -1
                    if recType == 50 || t.contains("热度") {
                        if heat.isEmpty { heat = t }
                    } else if t.contains("分") && score.isEmpty {
                        score = t.replacingOccurrences(of: "评分", with: "")
                    }
                }
            }
            if heat.isEmpty, let recTextItem = v["rec_text_item"] as? [String: Any] {
                heat = strVal(recTextItem["RecommendText"])
            }
            var statusText = strVal(v["series_status_text"])
            if statusText.isEmpty {
                let subTitle = strVal(v["sub_title"])
                for part in subTitle.split(separator: "·") {
                    let trimmed = part.trimmingCharacters(in: .whitespaces)
                    if trimmed.contains("集") { statusText = trimmed; break }
                }
            }
            if statusText.isEmpty && drama.episodeCount > 0 {
                statusText = "全\(drama.episodeCount)集"
            }
            drama = Drama(
                seriesId: drama.seriesId, title: drama.title, cover: cover, intro: intro,
                episodeCount: drama.episodeCount, heat: heat, firstVid: drama.firstVid, recommendationId: drama.recommendationId
            )
            items.append(RankItem(rank: offset + idx + 1, drama: drama, statusText: statusText, score: score, tags: Array(tags.prefix(2)), heat: heat))
        }
        let nextOff = intVal(cellView["next_offset"]) ?? intVal(data["next_offset"]) ?? (offset + items.count)
        let hasMore = boolVal(cellView["has_more"]) ?? boolVal(data["has_more"]) ?? (items.count >= 10)
        let nextSid = firstNonEmpty(strVal(cellView["session_id"]), strVal(data["session_id"]))
        return RankPage(items: items, nextOffset: nextOff, hasMore: hasMore, sessionId: nextSid)
    }

    // MARK: - Search

    static func search(state: AccountState, keyword: String, offset: Int = 0) async throws -> FeedPage {
        let variants: [[String: String]] = [
            ["query": keyword, "tab_type": "0", "offset": String(offset), "count": "20"],
            ["query": keyword, "offset": String(offset), "count": "20"],
            ["query": keyword, "tab_type": "0", "search_source": "search_result", "enter_from": "search_result", "correct_query": keyword, "offset": String(offset), "count": "20"],
            ["keyword": keyword, "tab_type": "0", "offset": String(offset), "count": "20"]
        ]
        lock.lock()
        let startIdx = searchVariantIndex
        lock.unlock()

        for step in 0..<variants.count {
            let vi = (startIdx + step) % variants.count
            let text = try await callText(state: state, path: "/reading/bookapi/search/tab/v", query: variants[vi])
            guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { continue }
            if intVal(root["code"]) == 101 {
                return FeedPage(dramas: [], nextOffset: offset, hasMore: false, sessionId: "", cellId: "", planId: "", creatorMatch: nil)
            }
            var dramas = [Drama]()
            var seen = Set<String>()
            collectDramas(from: root["data"] ?? root, into: &dramas, seen: &seen, depth: 0)
            let creator = findCreatorCard(in: root["data"] ?? root, keyword: keyword, depth: 0)
            if !dramas.isEmpty || creator != nil || step == variants.count - 1 {
                lock.lock(); searchVariantIndex = vi; lock.unlock()
                let data = root["data"] as? [String: Any]
                let hasMore = boolVal(data?["has_more"]) ?? (dramas.count >= 15)
                return FeedPage(dramas: dramas, nextOffset: offset + max(dramas.count, 20), hasMore: hasMore, sessionId: "", cellId: "", planId: "", creatorMatch: creator)
            }
        }
        return FeedPage(dramas: [], nextOffset: offset, hasMore: false, sessionId: "", cellId: "", planId: "", creatorMatch: nil)
    }

    // MARK: - Series Detail & Episodes

    static func detail(state: AccountState, seriesId: String) async throws -> Detail {
        do {
            let map = try await batchDetail(state: state, seriesIds: [seriesId])
            if let d = map[seriesId] { return d }
        } catch {
            if let fallback = try? await detailViaVideoTab(state: state, seriesId: seriesId) {
                return fallback
            }
            throw error
        }
        if let fallback = try? await detailViaVideoTab(state: state, seriesId: seriesId) {
            return fallback
        }
        throw NSError(domain: "RedfruitApi", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到剧集详情"])
    }

    private static func detailViaVideoTab(state: AccountState, seriesId: String) async throws -> Detail? {
        let q: [String: String] = [
            "vs_id_type": "1", "video_series_id": seriesId,
            "source": "0", "is_horizontal_screen": "false", "screen_width_px": "466"
        ]
        let text = try await callText(state: state, path: "/reading/bookapi/video_tab/video_detail/v", query: q)
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let data = root["data"] as? [String: Any] else { return nil }
        let vdata = (data["video_data"] as? [String: Any])
            ?? (data["video_detail"] as? [String: Any])
            ?? data
        return parseDetailObject(vdata, entry: data, fallbackSeriesId: seriesId)
    }

    private static func parseDetailObject(_ vdata: [String: Any], entry: [String: Any], fallbackSeriesId: String) -> Detail? {
        let id = firstNonEmpty(strVal(vdata["series_id_str"]), strVal(vdata["series_id"]), fallbackSeriesId)
        let title = firstNonEmpty(strVal(vdata["series_title"]), strVal(vdata["title"]))
        let cover = firstNonEmpty(strVal(vdata["series_cover"]), strVal(vdata["thumb_url"]), strVal(vdata["cover"]))
        let intro = firstNonEmpty(strVal(vdata["series_intro"]), strVal(vdata["abstract"]))
        let heat = formatHeat(vdata["hot_score"] ?? vdata["read_count"])
        let cpName = firstNonEmpty(strVal(vdata["copyright_name"]), strVal(vdata["cp_name"]), strVal(entry["copyright_name"]))
        let cpId = strVal(vdata["cp_id"])

        var episodes = [Episode]()
        var seenVids = Set<String>()
        let rawList = (vdata["video_list"] as? [Any]) ?? (entry["video_list"] as? [Any]) ?? []
        for (i, item) in rawList.enumerated() {
            guard let ep = item as? [String: Any] else { continue }
            let idx = intVal(ep["vid_index"]) ?? (i + 1)
            let vid = firstNonEmpty(strVal(ep["vid"]), strVal(ep["item_id"]))
            guard SessionManager.isValidNumericId(vid), idx >= 1, seenVids.insert(vid).inserted else { continue }
            let durSec = doubleVal(ep["duration"]) ?? 0
            let durMs = durSec > 10000 ? Int64(durSec) : Int64(durSec * 1000)
            let disabled = (intVal(ep["disable_play"]) == 1) || (boolVal(ep["disable_play"]) == true)
            let epTitle = strVal(ep["title"]).isEmpty ? "第\(idx)集" : strVal(ep["title"])
            episodes.append(Episode(index: idx, vid: vid, title: epTitle, durationMs: durMs, playable: !disabled))
        }
        guard !episodes.isEmpty else { return nil }
        episodes.sort { $0.index < $1.index }
        let epCount = max(intVal(vdata["episode_cnt"]) ?? episodes.count, episodes.count)
        return Detail(seriesId: id, title: title, cover: cover, intro: intro, heat: heat, episodeCount: epCount, episodes: episodes, copyrightName: cpName, cpId: cpId)
    }

    static func batchDetail(state: AccountState, seriesIds: [String]) async throws -> [String: Detail] {
        guard !seriesIds.isEmpty else { return [:] }
        // Deterministic key ordering matching Android Api.detail
        let joinedIds = seriesIds.joined(separator: ",")
        let bodyStr = "{\"dr_scene\":\"preload\",\"series_id\":\"\(joinedIds)\",\"biz_param\":{\"detail_page_version\":0,\"disable_digg_stat\":false,\"disable_video_relate_book\":false,\"device_level\":1,\"need_all_video_definition\":false,\"need_mp4_align\":false,\"source\":7,\"use_os_player\":true,\"use_server_dns\":false}}"
        let text = try await callText(state: state, path: "/novel/player/multi_video_detail/preload/v1", body: bodyStr)
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let data = root["data"] as? [String: Any] else { return [:] }

        var out = [String: Detail]()
        for (sid, val) in data {
            guard let entry = val as? [String: Any],
                  let vdata = (entry["video_data"] as? [String: Any]) ?? entry as [String: Any]?,
                  let detail = parseDetailObject(vdata, entry: entry, fallbackSeriesId: sid) else { continue }
            out[detail.seriesId] = detail
            if sid != detail.seriesId { out[sid] = detail }
        }
        return out
    }

    // MARK: - Creator & Related Works

    static func creatorForSeries(state: AccountState, seriesId: String) async -> CreatorInfo? {
        let q: [String: String] = [
            "vs_id_type": "1", "video_series_id": seriesId,
            "source": "0", "is_horizontal_screen": "false", "screen_width_px": "466"
        ]
        guard let text = try? await callText(state: state, path: "/reading/bookapi/video_tab/video_detail/v", query: q),
              let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let data = root["data"] as? [String: Any] else { return nil }
        let creators = (data["main_creator_users"] as? [[String: Any]]) ?? ((data["video_data"] as? [String: Any])?["main_creator_users"] as? [[String: Any]]) ?? []
        let targetTypes = Set(["2", "10", "11", "brand", "producer", "publisher"])
        for c in creators {
            let ct = strVal(c["creator_type"]).lowercased()
            if targetTypes.contains(ct) || creators.count == 1 {
                let uid = strVal(c["user_id"]).isEmpty ? strVal(c["uid"]) : strVal(c["user_id"])
                let name = strVal(c["name"]).isEmpty ? strVal(c["user_name"]) : strVal(c["name"])
                let avatar = strVal(c["avatar_url"]).isEmpty ? strVal(c["avatar"]) : strVal(c["avatar_url"])
                let intro = strVal(c["intro"]).isEmpty ? strVal(c["signature"]) : strVal(c["intro"])
                if !name.isEmpty {
                    return CreatorInfo(userId: uid, name: name, avatar: avatar, intro: intro, isAuthor: ct == "10", cpId: strVal(c["cp_id"]))
                }
            }
        }
        return nil
    }

    static func creatorProfile(state: AccountState, userId: String) async -> CreatorInfo? {
        guard !userId.isEmpty,
              let text = try? await callText(state: state, path: "/reading/user/profile/get/v", query: ["user_id": userId]),
              let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let data = root["data"] as? [String: Any],
              let ugc = data["ugc_user"] as? [String: Any],
              let base = ugc["base_info"] as? [String: Any] else { return nil }
        return CreatorInfo(
            userId: userId,
            name: strVal(base["user_name"]).isEmpty ? strVal(base["name"]) : strVal(base["user_name"]),
            avatar: strVal(base["avatar_url"]).isEmpty ? strVal(base["user_avatar"]) : strVal(base["avatar_url"]),
            intro: strVal(base["signature"]).isEmpty ? strVal(base["intro"]) : strVal(base["signature"]),
            isAuthor: boolVal(base["is_author"]) ?? false,
            cpId: strVal(base["cp_id"])
        )
    }

    static func creatorWorks(state: AccountState, userId: String, offset: Int = 0, sessionId: String = "") async -> CreatorWorksPage {
        let combos: [(Int, Int)] = [(0, 0), (1, 0), (0, 1), (1, 1), (0, 2), (1, 2), (0, 3), (1, 3), (0, 4), (1, 4), (0, 5), (1, 5)]
        lock.lock(); let start = creatorWorksVariantIndex; lock.unlock()
        for step in 0..<combos.count {
            let idx = (start + step) % combos.count
            let (uType, tabType) = combos[idx]
            let bodyObj: [String: Any] = [
                "profile_user_id": userId, "profile_user_type": uType,
                "tab_type": tabType, "sub_tab_type": 0,
                "offset": offset, "count": 20, "session_id": sessionId
            ]
            guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj),
                  let text = try? await callText(state: state, path: "/reading/ugc/person/get_mixed/v", body: String(decoding: bodyData, as: UTF8.self)),
                  let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  let data = root["data"] as? [String: Any] else { continue }
            var dramas = [Drama]()
            var seen = Set<String>()
            collectDramas(from: data["compatiable_list"] ?? data["compatible_list"] ?? data["video_data_list"] ?? data, into: &dramas, seen: &seen, depth: 0)
            if !dramas.isEmpty {
                lock.lock(); creatorWorksVariantIndex = idx; lock.unlock()
                let items = dramas.map { RelatedItem(seriesId: $0.seriesId, title: $0.title, cover: $0.cover, episodeCount: $0.episodeCount, label: "", comingSoon: false, cpId: "") }
                let hasMore = boolVal(data["has_more"]) ?? (items.count >= 15)
                return CreatorWorksPage(items: items, nextOffset: offset + items.count, hasMore: hasMore, sessionId: strVal(data["session_id"]))
            }
        }
        return CreatorWorksPage(items: [], nextOffset: offset, hasMore: false, sessionId: sessionId)
    }

    static func relatedSeries(state: AccountState, seriesId: String) async -> [RelatedItem] {
        let q: [String: String] = [
            "scene": "10", "from": "series_short_play_info", "offset": "0", "limit": "0",
            "total_chapter_num": "0", "current_chapter_num": "0", "post_id": "0",
            "is_horizontal_screen": "false", "bookstore_tab": "0", "bookstore_tab_type": "0",
            "book_id": seriesId, "filter_ids": seriesId
        ]
        guard let text = try? await callText(state: state, path: "/reading/bookapi/plan/v", query: q),
              let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return [] }
        var dramas = [Drama]()
        var seen = Set<String>()
        collectDramas(from: root["data"] ?? root, into: &dramas, seen: &seen, depth: 0)
        return dramas.filter { $0.seriesId != seriesId }.map {
            RelatedItem(seriesId: $0.seriesId, title: $0.title, cover: $0.cover, episodeCount: $0.episodeCount, label: $0.heat, comingSoon: $0.episodeCount <= 0, cpId: "")
        }
    }

    // MARK: - Playback Sources (App 9-Route + Fresh Anonymous + Web Fallback)

    static func sources(state: AccountState, vid: String, seriesId: String, allowDeviceRegister: Bool = true) async -> [MediaSource] {
        let owner = state.uid.isEmpty ? "guest" : state.uid
        var candidates: [AccountState] = []
        if let saved = RedfruitStore.shared.loadPlaybackState(owner: owner), saved.session.registered {
            candidates.append(saved)
        }
        if state.session.registered {
            let anon = SessionManager.anonymousPlayback(state)
            if !candidates.contains(where: { $0.deviceId == anon.deviceId && $0.installId == anon.installId }) {
                candidates.append(anon)
            }
        }
        for cand in candidates {
            let res = await PlayerPlayback.shared.fetchAppSources(anonState: cand, vid: vid, seriesId: seriesId)
            if !res.isEmpty {
                RedfruitStore.shared.savePlaybackState(cand, owner: owner)
                return res
            }
        }
        // Only allow a fresh anonymous device registration in foreground & with a strict 60s cooldown (matching Android refreshPlaybackDevice)
        if allowDeviceRegister {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            lock.lock()
            let canReg = (nowMs - lastPlaybackRegAttemptMs) >= 60_000
            if canReg { lastPlaybackRegAttemptMs = nowMs }
            lock.unlock()
            if canReg, let fresh = try? await registerDevice(state: SessionManager.newEmptyState()) {
                let res = await PlayerPlayback.shared.fetchAppSources(anonState: fresh, vid: vid, seriesId: seriesId)
                if !res.isEmpty {
                    RedfruitStore.shared.savePlaybackState(fresh, owner: owner)
                    return res
                }
            }
        }
        // Web DASH / legacy fallback
        return await WebMedia.fetchSources(seriesId: seriesId, vid: vid)
    }

    static func recoverSources(state: AccountState, vid: String, seriesId: String, failedWeb: Bool) async -> [MediaSource] {
        if failedWeb {
            return await sources(state: state, vid: vid, seriesId: seriesId)
        } else {
            return await WebMedia.fetchSources(seriesId: seriesId, vid: vid)
        }
    }

    // MARK: - Library (Favorites & History) & Writes

    static func library(state: AccountState, favorites: Bool, offset: Int = 0, count: Int = 20) async throws -> (rows: [LibraryRow], nextOffset: Int, hasMore: Bool) {
        guard state.isLoggedIn else { return ([], offset, false) }
        let route = favorites ? "/reading/bookapi/bookshelf/video/info/v" : "/reading/bookapi/read_history/list/v"
        let q: [String: String]
        if favorites {
            q = ["target_user_id": state.uid, "count": String(count), "offset": String(offset)]
        } else {
            q = [
                "limit": String(count), "offset": String(offset), "book_type": "2",
                "full_field": "false", "query_soft_deleted": "false",
                "last_min_read_timestamp_ms": "0", "is_first_load": offset == 0 ? "true" : "false"
            ]
        }
        let text = try await callText(state: state, path: route, query: q)
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              (intVal(root["code"]) ?? -1) == 0,
              let data = root["data"] as? [String: Any] else {
            return ([], offset, false)
        }
        let listKey = favorites ? "video_shelf_info" : "data_list"
        guard let list = data[listKey] as? [[String: Any]] else { return ([], offset, false) }

        let rows: [LibraryRow] = list.compactMap { r in
            if boolVal(r["is_delete"]) == true { return nil }
            let v = (r["video_data"] as? [String: Any]) ?? r
            let detail = (v["video_detail"] as? [String: Any]) ?? v
            let sid = firstNonEmpty(
                strVal(detail["series_id_str"]),
                strVal(detail["series_id"]),
                strVal(r["series_id"]),
                strVal(r["book_id_str"]),
                strVal(r["book_id"])
            )
            guard SessionManager.isValidNumericId(sid) else { return nil }

            let vids = detail["vid_list"] as? [Any]
            let firstListVid = vids?.first.map { strVal($0) } ?? ""
            let vid = firstNonEmpty(
                strVal(r["vid"]),
                strVal(v["vid"]),
                strVal(detail["vid"]),
                strVal(detail["video_id"]),
                strVal(detail["first_vid"]),
                firstListVid
            )
            let title = firstNonEmpty(
                strVal(r["series_title"]),
                strVal(r["book_name"]),
                strVal(detail["series_title"]),
                strVal(detail["series_name"]),
                strVal(detail["title"])
            )
            let cover = firstNonEmpty(
                strVal(r["series_cover_url"]),
                strVal(r["thumb_url"]),
                strVal(detail["series_cover"]),
                strVal(detail["cover"]),
                strVal(r["series_cover"])
            )
            let epCount = intVal(detail["episode_cnt"])
                ?? intVal(detail["episode_total_cnt"])
                ?? intVal(r["episode_cnt"])
                ?? (vids?.count ?? 0)

            let rawIndex: Int
            if r["vid_index"] != nil {
                rawIndex = intVal(r["vid_index"]) ?? 1
            } else if v["vid_index"] != nil {
                rawIndex = intVal(v["vid_index"]) ?? 1
            } else {
                rawIndex = intVal(detail["vid_index"]) ?? 1
            }
            let rawPos: Int64
            if r["current_play_position"] != nil {
                rawPos = int64Val(r["current_play_position"]) ?? 0
            } else if v["current_play_position"] != nil {
                rawPos = int64Val(v["current_play_position"]) ?? 0
            } else {
                rawPos = int64Val(detail["current_play_position"]) ?? 0
            }
            let durationMs = int64Val(r["duration"]) ?? int64Val(v["duration"]) ?? int64Val(detail["duration"]) ?? 0
            var stamp = int64Val(r["read_timestamp_ms"]) ?? 0
            if stamp <= 0 && boolVal(r["is_fake_progress"]) != true {
                let op = int64Val(r["last_operate_time"]) ?? int64Val(r["update_timestamp_ms"]) ?? int64Val(r["modify_time"]) ?? 0
                if op > 0 { stamp = op < 100_000_000_000 ? op * 1000 : op }
            }
            return LibraryRow(
                seriesId: sid,
                title: title,
                cover: cover,
                episodeCount: epCount,
                episodeIndex: max(1, rawIndex),
                positionMs: rawPos,
                durationMs: durationMs,
                vid: vid,
                lastReadStamp: stamp,
                isFavorite: favorites
            )
        }
        let hasMore = boolVal(data["has_more"]) ?? false
        let rawNext = intVal(data["next_offset"]) ?? 0
        let nextOffset = rawNext > 0 ? rawNext : (offset + rows.count)
        return (rows, nextOffset, hasMore)
    }

    static func setFavorite(state: AccountState, seriesId: String, collected: Bool) async throws {
        guard state.isLoggedIn else {
            throw NSError(domain: "RedfruitApi", code: 401, userInfo: [NSLocalizedDescriptionKey: "请先登录红果账号"])
        }
        let bodyObj: [String: Any] = [
            "is_cancelled": false,
            "shark_extra": [
                "enter_from": "0", "previous_page": "0", "page_list": "0",
                "is_active_behavior": "1", "inactive_type": "0"
            ],
            "update_bookshelf_video_list": [[
                "book_id": seriesId,
                "book_type": 2,
                "modify_time": Int64(Date().timeIntervalSince1970 * 1000),
                "video_shelf_operate_type": collected ? 0 : 1
            ]]
        ]
        let bodyStr = String(decoding: try JSONSerialization.data(withJSONObject: bodyObj), as: UTF8.self)
        _ = try await callText(state: state, path: "/reading/bookapi/bookshelf/video/update/v", body: bodyStr, isWrite: true)
    }

    static func syncProgress(
        state: AccountState,
        seriesId: String,
        vid: String,
        index: Int,
        count: Int,
        positionSec: Double,
        durationSec: Double,
        watchedSec: Double,
        capturedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) async throws {
        guard state.isLoggedIn,
              SessionManager.isValidNumericId(seriesId),
              SessionManager.isValidNumericId(vid),
              index >= 1, index <= max(count, index), count <= 10000,
              durationSec > 0, positionSec >= 0, positionSec <= durationSec + 2,
              watchedSec >= 5 else { return }

        let pos = Int64((min(positionSec, durationSec) * 1000).rounded())
        let dur = Int64((durationSec * 1000).rounded())
        let acc = Int64((watchedSec * 1000).rounded())

        let histRow: [String: Any] = [
            "book_id": seriesId,
            "book_type": 2,
            "vid": vid,
            "vid_index": index,
            "episode_cnt": max(count, index),
            "current_play_position": pos,
            "duration": dur,
            "player_accumulate_total_time": acc,
            "read_timestamp_ms": capturedAt,
            "update_timestamp_ms": capturedAt,
            "is_delete": false,
            "is_interactive_game": false,
            "is_listen_mode": false
        ]
        var histText = String(decoding: try JSONSerialization.data(withJSONObject: ["update_datas": [histRow]]), as: UTF8.self)
        // book_id & vid must be unquoted i64 literals for read_history/update/v
        histText = histText.replacingOccurrences(of: #""(book_id|vid)"\s*:\s*"([0-9]+)""#, with: #""$1":$2"#, options: .regularExpression)

        let progItem: [String: Any] = [
            "book_id": seriesId,
            "book_type": 2,
            "item_id": vid,
            "vid_index": index,
            "current_play_time": pos,
            "player_cumulative_total_duration": acc,
            "read_timestamp_ms": capturedAt,
            "progress_type": 0,
            "check_timestamp": false,
            "is_listen_mode": false,
            "is_local_book": false,
            "listen_and_read": false
        ]
        let progText = String(decoding: try JSONSerialization.data(withJSONObject: ["books": [progItem]]), as: UTF8.self)

        let r1 = try await callText(state: state, path: "/reading/bookapi/read_history/update/v", body: histText, isWrite: true)
        try verifyProgressAck(r1)
        let r2 = try await callText(state: state, path: "/reading/bookapi/read_progress/upload/v", body: progText, isWrite: true)
        try verifyProgressAck(r2)
    }

    private static func verifyProgressAck(_ text: String) throws {
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        let data = (root["data"] as? [String: Any]) ?? root
        if let failed = data["update_fail_datas"] as? [Any], !failed.isEmpty {
            throw NSError(domain: "RedfruitApi", code: -20, userInfo: [NSLocalizedDescriptionKey: "History update not acknowledged"])
        }
    }

    // MARK: - Recursive JSON Parsers

    private static func collectDramas(from node: Any?, into out: inout [Drama], seen: inout Set<String>, depth: Int) {
        guard depth <= 8, let node = node else { return }
        if let arr = node as? [Any] {
            for el in arr { collectDramas(from: el, into: &out, seen: &seen, depth: depth + 1) }
            return
        }
        guard let dict = node as? [String: Any] else { return }
        if let d = parseDramaNode(dict), seen.insert(d.seriesId).inserted {
            out.append(d)
        }
        for (k, v) in dict where k != "video_list" {
            if v is [String: Any] || v is [Any] {
                collectDramas(from: v, into: &out, seen: &seen, depth: depth + 1)
            }
        }
    }

    private static func parseDramaNode(_ dict: [String: Any]) -> Drama? {
        if boolVal(dict["disable_play"]) == true { return nil }
        let sid = firstNonEmpty(strVal(dict["series_id_str"]), strVal(dict["series_id"]), strVal(dict["book_id"]))
        let title = firstNonEmpty(strVal(dict["series_title"]), strVal(dict["book_name"]), strVal(dict["title"]))
        guard SessionManager.isValidNumericId(sid), !title.isEmpty else { return nil }
        let cover = firstNonEmpty(strVal(dict["series_cover"]), strVal(dict["thumb_url"]), strVal(dict["cover_url"]), strVal(dict["cover"]))
        let intro = firstNonEmpty(strVal(dict["series_intro"]), strVal(dict["abstract"]), strVal(dict["intro"]))
        let epCount = intVal(dict["episode_cnt"]) ?? intVal(dict["total_episode_cnt"]) ?? intVal(dict["serial_count"]) ?? 0
        let heat = formatHeat(dict["hot_score"] ?? dict["read_count"] ?? dict["sub_info"])
        let firstVid = firstNonEmpty(strVal(dict["vid"]), strVal(dict["first_vid"]), strVal(dict["item_id"]))
        let recId = strVal(dict["recommendation_id"])
        return Drama(seriesId: sid, title: title, cover: cover, intro: intro, episodeCount: epCount, heat: heat, firstVid: firstVid, recommendationId: recId)
    }

    private static func findCreatorCard(in node: Any?, keyword: String, depth: Int) -> CreatorInfo? {
        guard depth <= 12, let node = node else { return nil }
        if let arr = node as? [Any] {
            for el in arr {
                if let hit = findCreatorCard(in: el, keyword: keyword, depth: depth + 1) { return hit }
            }
            return nil
        }
        guard let dict = node as? [String: Any] else { return nil }
        if let ugc = dict["ugc_user_info"] as? [String: Any] {
            let isBrand = intVal(ugc["brand_type"]) == 2 || boolVal(ugc["is_cp"]) == true || boolVal(ugc["is_author"]) == true
            let name = firstNonEmpty(strVal(ugc["user_name"]), strVal(ugc["name"]))
            let uid = firstNonEmpty(strVal(ugc["user_id"]), strVal(ugc["uid"]))
            if isBrand && !name.isEmpty && !uid.isEmpty &&
                (name.localizedCaseInsensitiveContains(keyword) || keyword.localizedCaseInsensitiveContains(name)) {
                return CreatorInfo(
                    userId: uid, name: name,
                    avatar: firstNonEmpty(strVal(ugc["avatar_url"]), strVal(ugc["user_avatar"])),
                    intro: firstNonEmpty(strVal(ugc["signature"]), strVal(ugc["intro"])),
                    isAuthor: boolVal(ugc["is_author"]) == true,
                    cpId: strVal(ugc["cp_id"])
                )
            }
        }
        for (_, v) in dict {
            if v is [String: Any] || v is [Any] {
                if let hit = findCreatorCard(in: v, keyword: keyword, depth: depth + 1) { return hit }
            }
        }
        return nil
    }

    // MARK: - JSON Value Helpers

    private static func strVal(_ v: Any?) -> String {
        if let s = v as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = v as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return "" }
            let iv = n.int64Value
            return iv != 0 ? String(iv) : ""
        }
        return ""
    }

    private static func intVal(_ v: Any?) -> Int? {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    private static func int64Val(_ v: Any?) -> Int64? {
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String { return Int64(s) }
        return nil
    }

    private static func doubleVal(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    private static func boolVal(_ v: Any?) -> Bool? {
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        if let s = v as? String { return s == "true" || s == "1" }
        return nil
    }

    private static func firstNonEmpty(_ vals: String...) -> String {
        vals.first(where: { !$0.isEmpty }) ?? ""
    }

    private static func formatHeat(_ raw: Any?) -> String {
        if let s = raw as? String, !s.isEmpty {
            if s.contains("万") || s.contains("亿") { return s }
            if let num = Double(s), num > 0 { return formatNumber(num) }
            return ""
        }
        if let n = raw as? NSNumber {
            let num = n.doubleValue
            return num > 0 ? formatNumber(num) : ""
        }
        return ""
    }

    private static func formatNumber(_ num: Double) -> String {
        if num >= 100_000_000 { return String(format: "%.1f亿", num / 100_000_000.0) }
        if num >= 10_000 { return String(format: "%.1f万", num / 10_000.0) }
        return String(Int(num))
    }
}
