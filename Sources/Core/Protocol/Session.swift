import Foundation

struct DeviceIdentity: Codable, Hashable {
    var cdid: String
    var clientudid: String
    var openudid: String
    var created: Int64
}

struct UserProfile: Codable, Hashable {
    var uid: String
    var name: String
    var avatar: String
}

struct SessionData: Codable, Hashable {
    var device_id: String
    var install_id: String
    var registered: Bool
    var token: String?
    var cookies: [String: String]
    var device: DeviceIdentity
}

struct AccountState: Codable, Hashable {
    var version: Int
    var session: SessionData
    var profile: UserProfile?

    var isLoggedIn: Bool {
        guard let uid = profile?.uid, !uid.isEmpty else { return false }
        let c = session.cookies
        return !(c["sessionid"] ?? "").isEmpty || !(c["sessionid_ss"] ?? "").isEmpty
    }

    var uid: String { profile?.uid ?? "" }
    var deviceId: String { session.device_id }
    var installId: String { session.install_id }
    var cdid: String { session.device.cdid }
    var openudid: String { session.device.openudid }

    var cookieHeader: String {
        session.cookies.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; ")
    }

    func toJSON() -> String {
        guard let d = try? JSONEncoder().encode(self) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }

    static func fromJSON(_ json: String) -> AccountState? {
        guard let d = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(AccountState.self, from: d)
    }
}

enum SessionManager {
    private static let salt = FallbackUrl.salt

    static func newUUID() -> String {
        let b = ByteUtils.randomBytes(16)
        var arr = b
        arr[6] = (arr[6] & 15) | 64
        arr[8] = (arr[8] & 63) | 128
        let h = ByteUtils.hex(arr)
        return "\(h.prefix(8))-\(h.dropFirst(8).prefix(4))-\(h.dropFirst(12).prefix(4))-\(h.dropFirst(16).prefix(4))-\(h.dropFirst(20))"
    }

    static func newEmptyState(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> AccountState {
        let dev = DeviceIdentity(
            cdid: newUUID(),
            clientudid: newUUID(),
            openudid: ByteUtils.hex(ByteUtils.randomBytes(8)),
            created: nowMs
        )
        let sess = SessionData(
            device_id: "",
            install_id: "",
            registered: false,
            token: nil,
            cookies: [:],
            device: dev
        )
        return AccountState(version: 1, session: sess, profile: nil)
    }

    static func anonymousPlayback(_ state: AccountState) -> AccountState {
        var copy = state
        copy.profile = nil
        copy.session.token = nil
        let keep = Set(["store-region", "store-region-src", "odin_tt", "ttwid", "device_token", "install_id"])
        copy.session.cookies = copy.session.cookies.filter { keep.contains($0.key) }
        return copy
    }

    static func clearedForLogout(_ state: AccountState) -> AccountState {
        var copy = state
        copy.profile = nil
        copy.session.token = nil
        var kept = [String: String]()
        if let iid = state.session.cookies["install_id"], !iid.isEmpty {
            kept["install_id"] = iid
        }
        copy.session.cookies = kept
        return copy
    }

    static func clientIpv4(cdid: String) -> String {
        let d = ByteUtils.md5(ByteUtils.utf8(cdid))
        let oct3 = 2 + Int(d[0] & 3)
        let oct4 = 2 + (Int(d[1]) % 250)
        return "192.168.\(oct3).\(oct4)"
    }

    static func registrationBody(state: AccountState, stamp: Int64, seed32: [UInt8]? = nil) throws -> [UInt8] {
        let seed = seed32 ?? ByteUtils.randomBytes(32)
        precondition(seed.count == 32, "需要 32 字节设备种子")
        let d = state.session.device

        let custom: [String: Any] = [
            "is_android_fold": 0,
            "filter_warn": 0,
            "web_ua": DeviceProfile.uaWebView,
            "is_android_pad": 0,
            "client_ipv4": clientIpv4(cdid: d.cdid)
        ]
        let header: [String: Any] = [
            "aid": DeviceProfile.aidNum,
            "access": "wifi",
            "app_version": DeviceProfile.versionName,
            "app_version_minor": "",
            "channel": DeviceProfile.channel,
            "device_brand": DeviceProfile.brand,
            "device_manufacturer": DeviceProfile.manufacturer,
            "device_model": DeviceProfile.model,
            "device_category": "phone",
            "device_platform": DeviceProfile.os,
            "os": DeviceProfile.osDisplay,
            "os_api": DeviceProfile.osApi,
            "os_version": DeviceProfile.osVersion,
            "density_dpi": DeviceProfile.dpi,
            "display_density": DeviceProfile.displayDensity,
            "resolution": DeviceProfile.resolutionRegister,
            "language": DeviceProfile.language,
            "timezone": 8,
            "tz_name": DeviceProfile.tzName,
            "tz_offset": 28800,
            "region": DeviceProfile.region,
            "package": DeviceProfile.packageName,
            "version_code": DeviceProfile.versionCodeNum,
            "manifest_version_code": DeviceProfile.versionCodeNum,
            "update_version_code": DeviceProfile.versionCodeNum,
            "apk_first_install_time": d.created > 0 ? d.created : stamp,
            "cdid": d.cdid,
            "clientudid": d.clientudid,
            "openudid": d.openudid,
            "cpu_abi": DeviceProfile.cpuAbi,
            "display_name": DeviceProfile.displayName,
            "sdk_version": "3.7.2",
            "sdk_target_version": 29,
            "sdk_flavor": "china",
            "guest_mode": 0,
            "is_system_app": 0,
            "not_request_sender": 0,
            "oaid_may_support": true,
            "ipv6_list": [String](),
            "sim_serial_number": [String](),
            "custom": custom
        ]
        let body: [String: Any] = [
            "magic_tag": "ss_app_log",
            "header": header,
            "_gen_time": stamp
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: body, options: [])
        let zipped = ByteUtils.gzip(Array(jsonData))
        let hash = ByteUtils.sha512(zipped)
        let joined = ByteUtils.cat(hash, zipped)
        let material = ByteUtils.sha512(ByteUtils.cat(ByteUtils.sha512(seed), salt))
        let cipherText = try ByteUtils.aesCbcEncrypt(
            key: ByteUtils.slice(material, 0, 16),
            iv: ByteUtils.slice(material, 16, 32),
            data: joined,
            pkcs7: true
        )
        return ByteUtils.cat([0x74, 0x63, 0x05, 0x10, 0x00, 0x00], seed, cipherText)
    }

    static func applyRegistration(state: AccountState, responseBody: [UInt8], cookies: [String: String]) throws -> AccountState {
        var jsonBytes = responseBody
        if responseBody.count > 38 && responseBody[0] == 0x74 && responseBody[1] == 0x63 {
            let seed = ByteUtils.slice(responseBody, 6, 38)
            let ct = ByteUtils.slice(responseBody, 38, responseBody.count)
            let material = ByteUtils.sha512(ByteUtils.cat(ByteUtils.sha512(seed), salt))
            let plain = try ByteUtils.aesCbcDecrypt(
                key: ByteUtils.slice(material, 0, 16),
                iv: ByteUtils.slice(material, 16, 32),
                data: ct,
                pkcs7: true
            )
            guard plain.count > 64 else {
                throw NSError(domain: "Session", code: 1, userInfo: [NSLocalizedDescriptionKey: "设备注册解密内容过短"])
            }
            let expectedHash = ByteUtils.slice(plain, 0, 64)
            let zipped = ByteUtils.slice(plain, 64, plain.count)
            guard ByteUtils.sha512(zipped) == expectedHash else {
                throw NSError(domain: "Session", code: 2, userInfo: [NSLocalizedDescriptionKey: "设备注册校验失败"])
            }
            jsonBytes = try ByteUtils.gunzip(zipped)
        }

        guard let obj = try JSONSerialization.jsonObject(with: Data(jsonBytes)) as? [String: Any] else {
            throw NSError(domain: "Session", code: 3, userInfo: [NSLocalizedDescriptionKey: "设备注册响应非 JSON"])
        }
        let did = strId(obj["device_id_str"]) ?? strId(obj["device_id"]) ?? ""
        let iid = strId(obj["install_id_str"]) ?? strId(obj["install_id"]) ?? ""
        guard isValidNumericId(did), isValidNumericId(iid) else {
            throw NSError(domain: "Session", code: 4, userInfo: [NSLocalizedDescriptionKey: "设备注册未返回有效 device_id/install_id"])
        }
        var next = state
        next.session.device_id = did
        next.session.install_id = iid
        next.session.registered = true
        for (k, v) in cookies { next.session.cookies[k] = v }
        next.session.cookies["install_id"] = iid
        return next
    }

    static func finishAccount(state: AccountState, infoText: String, cookies: [String: String]) throws -> AccountState {
        guard let root = try JSONSerialization.jsonObject(with: Data(infoText.utf8)) as? [String: Any] else {
            throw NSError(domain: "Session", code: 5, userInfo: [NSLocalizedDescriptionKey: "账号响应格式错误"])
        }
        let msg = (root["message"] as? String) ?? ""
        let data = root["data"] as? [String: Any] ?? [:]
        let errCode = (data["error_code"] as? NSNumber)?.intValue ?? 0
        guard msg == "success", errCode == 0 else {
            throw NSError(domain: "Session", code: 6, userInfo: [NSLocalizedDescriptionKey: (data["description"] as? String) ?? "登录校验失败"])
        }
        let uid = strId(data["user_id_str"]) ?? strId(data["user_id"]) ?? ""
        guard isValidNumericId(uid) else {
            throw NSError(domain: "Session", code: 7, userInfo: [NSLocalizedDescriptionKey: "账号未返回有效 UID"])
        }
        var merged = [String: String]()
        if !state.installId.isEmpty { merged["install_id"] = state.installId }
        for (k, v) in cookies { merged[k] = v }
        guard !(merged["sessionid"] ?? "").isEmpty || !(merged["sessionid_ss"] ?? "").isEmpty else {
            throw NSError(domain: "Session", code: 8, userInfo: [NSLocalizedDescriptionKey: "未获取到登录凭据"])
        }
        let name = ((data["name"] as? String) ?? (data["screen_name"] as? String) ?? (data["user_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAvatar = (data["avatar_url"] as? String) ?? (data["avatar"] as? String) ?? (data["user_avatar"] as? String) ?? ""
        let avatar = normalizeHttps(rawAvatar)
        var next = state
        next.session.cookies = merged
        next.session.token = nil
        next.profile = UserProfile(uid: uid, name: name.isEmpty ? "红果用户" : String(name.prefix(80)), avatar: avatar)
        return next
    }

    static func updateProfile(state: AccountState, infoText: String) -> AccountState {
        guard let root = try? JSONSerialization.jsonObject(with: Data(infoText.utf8)) as? [String: Any],
              let data = root["data"] as? [String: Any],
              var profile = state.profile else { return state }
        let code = (root["code"] as? NSNumber)?.intValue ?? -1
        let msg = (root["message"] as? String) ?? ""
        guard code == 0 || msg == "success" else { return state }
        let reqId = strId(data["req_id"]) ?? strId(data["user_id_str"]) ?? strId(data["user_id"]) ?? ""
        if !reqId.isEmpty && reqId != profile.uid { return state }
        let name = firstNonEmpty(
            data["user_name"] as? String,
            data["name"] as? String,
            data["screen_name"] as? String
        )
        let avatar = normalizeHttps(firstNonEmpty(
            data["user_avatar"] as? String,
            data["avatar_url"] as? String,
            data["avatar"] as? String
        ))
        if !name.isEmpty { profile.name = String(name.prefix(80)) }
        if !avatar.isEmpty { profile.avatar = avatar }
        var next = state
        next.profile = profile
        return next
    }

    private static func firstNonEmpty(_ vals: String?...) -> String {
        for v in vals {
            if let s = v?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
        }
        return ""
    }

    private static func normalizeHttps(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("http://") { return "https://" + s.dropFirst(7) }
        return s
    }

    static func isValidNumericId(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 32, let first = s.first, first >= "1" && first <= "9" else { return false }
        return s.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    private static func strId(_ val: Any?) -> String? {
        if let s = val as? String, !s.isEmpty { return s }
        if let n = val as? NSNumber {
            let v = n.int64Value
            return v > 0 ? String(v) : nil
        }
        return nil
    }
}
