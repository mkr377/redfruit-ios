import Foundation

final class MedusaV5 {
    static let uaSession = DeviceProfile.ua
    private static let emptyMd5 = Sign.md5([])
    private static let zeroPrefix = [UInt8](repeating: 0, count: 8)
    private static let processId = ByteUtils.base64Encode(ByteUtils.randomBytes(18))
    private static let processStart = Int64(Date().timeIntervalSince1970 * 1000)
    private static let pidVal: Int64 = Int64(ProcessInfo.processInfo.processIdentifier)

    private static let commonKey = ByteUtils.unhex("6fda42c82dc6084103cb078972edb06fa33ceb7a623b8a9d045c773a8602486c")
    private static let sdiKey = ByteUtils.unhex("782399bdfacedead3230313030343034")
    private static let sdiHost = "https://mssdk.zijieapi.com/sdi/get_token?"
    private static let sdiTtlMs: Int64 = 4 * 60 * 60 * 1000

    private static let sdiStrIds = [1, 19, 20, 23, 28, 31, 32, 38, 39, 50, 53, 93, 94, 95, 96, 109, 110, 111, 115, 135, 2000, 2001]
    private static let sdiIntIds = [
        13, 29, 30, 36, 37, 41, 42, 43, 49, 51, 52, 56, 57, 58, 59, 60, 61, 62, 63, 64, 66, 67,
        69, 70, 71, 72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 83, 84, 85, 86, 87, 88, 97, 98,
        99, 100, 101, 102, 103, 104, 105, 106, 113, 114, 116, 117, 118
    ]

    static let key = ByteUtils.unhex("b23c2a470a20d105dc3f8c4438f8272ed46d6c89ffdcdedd5108698d26e9489d")
    static let con: [[Int]] = [[2, 0, 3, 1], [1, 3, 2, 0], [3, 2, 1, 0], [2, 3, 1, 0]]
    static let order: [[Int]] = [
        [0, 9, 14, 15, 4, 13, 2, 7, 8, 1, 6, 3, 12, 5, 10, 11],
        [0, 9, 14, 11, 4, 13, 2, 3, 8, 1, 6, 15, 12, 5, 10, 7],
        [0, 9, 14, 3, 4, 13, 2, 15, 8, 1, 6, 11, 12, 5, 10, 7],
        [0, 9, 14, 15, 4, 13, 2, 3, 8, 1, 6, 11, 12, 5, 10, 7]
    ]
    static let initVals: [UInt32] = [3149258354, 3563294043, 2460350267, 2314772937]
    static let fromBits = [6, 5, 3, 4, 2, 7, 1, 0]
    static let toBits = [1, 7, 3, 6, 2, 0, 4, 5]

    private static let crc64App: UInt64 = crc64Ecma(ByteUtils.utf8("646637794"))
    private static let lock = NSLock()
    private static var sessionSeq: Int = 1
    private static var cachedImage: [UInt8]?
    private static var sdiCache: [String: (token: String, expiresAt: Int64)] = [:]
    private static var sdiOrder: [String] = []

    /// Optional explicit path override (used by CLI parity tests).
    static var imageFilePathOverride: String?

    static func loadImage() throws -> [UInt8] {
        lock.lock()
        if let img = cachedImage {
            lock.unlock()
            return img
        }
        lock.unlock()

        let url: URL
        if let overridePath = imageFilePathOverride {
            url = URL(fileURLWithPath: overridePath)
        } else if let bundleUrl = Bundle.main.url(forResource: "player-v5-data", withExtension: "gz") {
            url = bundleUrl
        } else {
            let fallback = URL(fileURLWithPath: "Resources/player-v5-data.gz")
            url = fallback
        }
        let compressed = try Data(contentsOf: url)
        let bytes = try ByteUtils.gunzip(Array(compressed), maxOutput: 0x44ae90 + 16)
        guard bytes.count == 0x44ae90,
              ByteUtils.hex(ByteUtils.sha256(bytes)) == "d77c12cd04ebb8017d45de42afb451a9c6a1d280549d7fded26bd9c35cfba5fc" else {
            throw NSError(domain: "MedusaV5", code: 1, userInfo: [NSLocalizedDescriptionKey: "Player signing data integrity check failed"])
        }
        lock.lock()
        cachedImage = bytes
        lock.unlock()
        return bytes
    }

    static func compact(_ data: [UInt8], _ ts: Int64, _ key: [UInt8], _ boxes: [UInt8]) -> [UInt8] {
        let v = Int(ts & 3)
        let initVal = initVals[v]
        let box = ByteUtils.slice(boxes, v * 256, v * 256 + 256)
        let k = Sign.md5(ByteUtils.slice(key, 0, 16))
        var mk = [UInt8](repeating: 0, count: 48)
        for i in 0..<16 { mk[i] = k[i] ^ UInt8((initVal >> ((i & 3) * 8)) & 255) }
        var n = 8
        for i in 4..<12 {
            var p = ByteUtils.slice(mk, i * 4 - 4, i * 4)
            if (i & 3) == 0 {
                p = [
                    UInt8((initVal >> (n & 24)) & 255) ^ box[Int(p[1])],
                    box[Int(p[2])], box[Int(p[3])], box[Int(p[0])]
                ]
            }
            n += 2
            for j in 0..<4 { mk[i * 4 + j] = p[j] ^ mk[i * 4 + j - 16] }
        }
        var raw = [UInt8](repeating: 0, count: 32)
        for i in 0..<31 where (i + 1) * 8 <= data.count {
            for j in 0..<8 {
                raw[i] |= ((data[i * 8 + j] >> fromBits[j]) & 1) << toBits[j]
            }
        }
        raw[31] = 1
        var prev = Sign.md5(ByteUtils.slice(key, 16, key.count))
        var out = [UInt8](repeating: 0, count: 32)
        for i in stride(from: 0, to: 32, by: 16) {
            for j in 0..<16 { raw[i + j] ^= prev[j] }
            prev = Sign.aesBlock(ByteUtils.slice(raw, i, i + 16), box, con[v], order[v], mk)
            for j in 0..<16 { out[i + j] = prev[j] }
        }
        return out
    }

    static func seal(
        proto: [UInt8], magic: [UInt8], prefix: [UInt8], signKey: [UInt8], sbox: [UInt8],
        ts: Int64, hr: Int32, xr: Int32, q0: UInt8, f0: UInt8
    ) -> [UInt8] {
        let hrU32 = UInt32(bitPattern: hr)
        let k = Sign.sm3(ByteUtils.cat(signKey, ByteUtils.le32(hrU32), signKey))
        let d = (hrU32 >> 16) & 255
        let seedVal = ~(((d << 11) | (hrU32 >> 24)) ^ (d >> 5) ^ d)
        let seed = ByteUtils.le32(seedVal)
        var p = Sign.reverse(ByteUtils.cat(prefix, Sign.xmxor(proto, k)))
        for i in 0..<p.count { p[i] ^= seed[(~i) & 3] }
        let h = ByteUtils.le32(hrU32)
        let chk: UInt32 = 0x18000001 | (UInt32(q0 & 63) << 14) | (UInt32(f0 & 63) << 8)
        var body = ByteUtils.cat([0xca], ByteUtils.le32(UInt32(bitPattern: xr)), ByteUtils.le32(chk), p, [h[2], h[3]])
        let cipher = compact(body, ts, signKey, sbox)
        for i in 0..<31 {
            for j in 0..<8 {
                let fb = fromBits[j]
                let tb = toBits[j]
                body[i * 8 + j] = (body[i * 8 + j] & ~(1 << fb)) | (((cipher[i] >> tb) & 1) << fb)
            }
        }
        var header = ByteUtils.cat(ByteUtils.le32(UInt32(truncatingIfNeeded: ts) ^ 5), magic)
        let tsU32 = UInt32(truncatingIfNeeded: ts)
        for i in 4..<20 {
            header[i] ^= UInt8((tsU32 >> ((i & 3) * 8)) & 255)
        }
        return ByteUtils.cat(header, [h[0], h[1], 0, 1, cipher[31]], body)
    }

    private static func nextSeq() -> Int {
        lock.lock()
        sessionSeq += 1
        let v = max(2, sessionSeq)
        lock.unlock()
        return v
    }

    private static func randomInt32() -> Int32 {
        Int32(bitPattern: ByteUtils.rdLE32(ByteUtils.randomBytes(4), 0))
    }

    private static func randomUInt64() -> UInt64 {
        let b = ByteUtils.randomBytes(8)
        return UInt64(ByteUtils.rdLE32(b, 0)) | (UInt64(ByteUtils.rdLE32(b, 4)) << 32)
    }

    static func signPlay(iid: String, cdid: String, did: String, xttdt: String, body: [UInt8], stamp: Int64) throws -> Sign.Signed {
        let seq = nextSeq()
        var kv = sessionPlayPairs(iid: iid, cdid: cdid, did: did)
        let signed = try signSessionRequest(kv: &kv, rticketIdx: 3, doubleHostAbi: true, body: body, stamp: stamp, did: did, xttdt: xttdt, count16: 0x0504, seq: seq)
        var headers = signed.headers
        headers["X-SS-Req-Ticket"] = String(signed.ticketMs)
        return Sign.Signed(query: signed.query, ticketMs: signed.ticketMs, headers: headers)
    }

    // MARK: - SDI Cache & Exchange

    struct SdiResult {
        let innerStatus: Int
        let token: String
    }

    static func sdiKey(_ did: String, _ iid: String, _ cdid: String) -> String {
        "\(did):\(iid):\(cdid)"
    }

    static func cachedSdiToken(did: String, iid: String, cdid: String = "") -> String {
        lock.lock()
        defer { lock.unlock() }
        let k = sdiKey(did, iid, cdid)
        guard let entry = sdiCache[k] else { return "" }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        if now >= entry.expiresAt {
            sdiCache.removeValue(forKey: k)
            sdiOrder.removeAll { $0 == k }
            return ""
        }
        return entry.token
    }

    static func clearSdiToken(did: String, iid: String, cdid: String = "") {
        lock.lock()
        let k = sdiKey(did, iid, cdid)
        sdiCache.removeValue(forKey: k)
        sdiOrder.removeAll { $0 == k }
        lock.unlock()
    }

    static func resetSdiCache() {
        lock.lock()
        sdiCache.removeAll()
        sdiOrder.removeAll()
        lock.unlock()
    }

    static func clearSdiToken(did: String, iid: String, cdid: String) {
        let key = "\(did):\(iid):\(cdid)"
        lock.lock()
        sdiCache.removeValue(forKey: key)
        sdiOrder.removeAll { $0 == key }
        lock.unlock()
    }

    static func ensureSdiToken(
        did: String, iid: String, cdid: String,
        transport: (String, [String: String], [UInt8]) async throws -> (Int, [UInt8])
    ) async -> String {
        let cached = cachedSdiToken(did: did, iid: iid, cdid: cdid)
        if !cached.isEmpty { return cached }
        do {
            guard let hop1 = try await exchangeSdi(did: did, iid: iid, cdid: cdid, tokArg: "!notset!", transport: transport) else {
                return ""
            }
            let token: String
            if hop1.innerStatus == 202 && !hop1.token.isEmpty {
                let hop2 = try await exchangeSdi(did: did, iid: iid, cdid: cdid, tokArg: hop1.token, transport: transport)
                token = (hop2?.innerStatus == 200) ? (hop2?.token ?? "") : ""
            } else {
                token = (hop1.innerStatus == 200) ? hop1.token : ""
            }
            if !token.isEmpty {
                let now = Int64(Date().timeIntervalSince1970 * 1000)
                lock.lock()
                let k = sdiKey(did, iid, cdid)
                sdiCache[k] = (token, now + sdiTtlMs)
                sdiOrder.removeAll { $0 == k }
                sdiOrder.append(k)
                while sdiOrder.count > 32 {
                    let evicted = sdiOrder.removeFirst()
                    sdiCache.removeValue(forKey: evicted)
                }
                lock.unlock()
            }
            return token
        } catch {
            return ""
        }
    }

    private static func exchangeSdi(
        did: String, iid: String, cdid: String, tokArg: String,
        transport: (String, [String: String], [UInt8]) async throws -> (Int, [UInt8])
    ) async throws -> SdiResult? {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let raw = buildSdiPayload(did: did, tokArg: tokArg)
        let sdiBody = try encodeSDI(payload: raw, nowMs: nowMs)
        var kv = sdiQueryPairs(did: did, iid: iid, cdid: cdid)
        let signed = try signSessionRequest(kv: &kv, rticketIdx: 19, doubleHostAbi: false, body: sdiBody, stamp: nowMs, did: did, xttdt: "", count16: 0x0002, seq: 1)
        var headers: [String: String] = [
            "Content-Type": "application/octet-stream",
            "Accept": "*/*",
            "x-tt-request-tag": "t=0;n=0",
            "x-ss-dp": DeviceProfile.aid,
            "Cookie": "passport_csrf_token=; passport_csrf_token_default=; store-region=cn-gd; store-region-src=did; install_id=\(iid)",
            "x-vc-bdturing-sdk-version": "4.0.3.cn",
            "User-Agent": uaSession
        ]
        for (k, v) in signed.headers { headers[k] = v }
        let url = sdiHost + signed.query
        let (status, respBody) = try await transport(url, headers, sdiBody)
        guard status == 200, !respBody.isEmpty else { return nil }
        return decodeSDI(respBody)
    }

    private static func sessionPlayPairs(iid: String, cdid: String, did: String) -> [(String, String)] {
        [
            ("device_platform", DeviceProfile.os), ("os", DeviceProfile.os), ("ssmix", "a"), ("_rticket", ""),
            ("cdid", cdid), ("channel", DeviceProfile.channel), ("aid", DeviceProfile.aid), ("app_name", DeviceProfile.appName),
            ("version_code", DeviceProfile.versionCode), ("version_name", DeviceProfile.versionName),
            ("manifest_version_code", DeviceProfile.versionCode), ("update_version_code", DeviceProfile.versionCode),
            ("resolution", DeviceProfile.resolutionQuery), ("dpi", String(DeviceProfile.dpi)),
            ("device_type", DeviceProfile.model), ("device_brand", DeviceProfile.brand), ("language", DeviceProfile.language),
            ("os_api", String(DeviceProfile.osApi)), ("os_version", DeviceProfile.osVersion), ("ac", "wifi"),
            ("host_abi", DeviceProfile.cpuAbi), ("dragon_device_type", "phone"),
            ("pv_player", DeviceProfile.versionCode), ("compliance_status", "0"),
            ("need_personal_recommend", "1"), ("player_so_load", "1"), ("is_android_pad_screen", "0"),
            ("rom_version", DeviceProfile.buildId), ("iid", iid), ("device_id", did), ("klink_egdi", "")
        ]
    }

    private static func sdiQueryPairs(did: String, iid: String, cdid: String) -> [(String, String)] {
        [
            ("lc_id", "646637794"), ("platform", DeviceProfile.os), ("device_platform", DeviceProfile.os),
            ("sdk_ver", "v04.10.03-ml-android"), ("sdk_ver_code", "67764992"), ("app_ver", DeviceProfile.versionName),
            ("version_code", DeviceProfile.versionCode), ("aid", DeviceProfile.aid), ("sdkid", ""), ("subaid", ""), ("iid", iid),
            ("did", did), ("bd_did", ""), ("client_type", "inhouse"), ("region_type", "ml"),
            ("mode", "2"), ("full_update_version_code", DeviceProfile.versionCode), ("os", DeviceProfile.os), ("ssmix", "a"),
            ("_rticket", ""), ("cdid", cdid), ("channel", DeviceProfile.channel), ("app_name", DeviceProfile.appName),
            ("version_name", DeviceProfile.versionName), ("manifest_version_code", DeviceProfile.versionCode),
            ("update_version_code", DeviceProfile.versionCode), ("resolution", DeviceProfile.resolutionQuery),
            ("dpi", String(DeviceProfile.dpi)), ("device_type", DeviceProfile.model),
            ("device_brand", DeviceProfile.brand), ("language", DeviceProfile.language),
            ("os_api", String(DeviceProfile.osApi)), ("os_version", DeviceProfile.osVersion),
            ("ac", "wifi"), ("host_abi", DeviceProfile.cpuAbi), ("dragon_device_type", "phone"),
            ("pv_player", DeviceProfile.versionCode), ("compliance_status", "0"), ("need_personal_recommend", "1"),
            ("player_so_load", "1"), ("is_android_pad_screen", "0"), ("rom_version", DeviceProfile.buildId),
            ("device_id", did), ("klink_egdi", "")
        ]
    }

    private static func signSessionRequest(
        kv: inout [(String, String)], rticketIdx: Int, doubleHostAbi: Bool,
        body: [UInt8], stamp: Int64, did: String, xttdt: String, count16: Int, seq: Int
    ) throws -> Sign.Signed {
        let image = try loadImage()
        let md5b = Sign.md5(body)
        var ts = stamp / 1000
        var chosenQuery: String?
        var chosenSm3: [UInt8]?
        var pickedStamp = stamp

        for i in 0..<512 {
            let candidateStamp = stamp + Int64(i)
            let candidateTs = candidateStamp / 1000
            kv[rticketIdx].1 = String(candidateStamp)
            let candidateQuery = joinPairs(kv, doubleHostAbi: doubleHostAbi)
            let candidateSm3 = Sign.sm3(ByteUtils.utf8(candidateQuery))
            if (Sign.passportIV(ByteUtils.cat(candidateSm3, md5b, ByteUtils.le32(candidateTs)), 0x20230928) & 15) == 12 {
                chosenQuery = candidateQuery
                chosenSm3 = candidateSm3
                pickedStamp = candidateStamp
                ts = candidateTs
                break
            }
        }
        guard let query = chosenQuery, let sm3q = chosenSm3 else {
            throw NSError(domain: "MedusaV5", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法生成播放签名"])
        }
        let f13 = try MetasecVm(image: image).digest(q: sm3q, m: md5b, ts: ts)
        let magic = ByteUtils.slice(image, 0x665f0, 0x66600)
        let sbox = ByteUtils.slice(image, 0xffcf9, 0x1000f9)
        let count8: [UInt8] = [UInt8(count16 & 255), UInt8((count16 >> 8) & 255), 0, 0, 0, 0, 0, 0]
        let signingDev = buildSigningDevice(did: did, nowMs: pickedStamp)

        var sub4 = [UInt8]()
        uvarint(&sub4, 1, UInt64(seq))
        Sign.sint(&sub4, 2, 694367)
        Sign.sint(&sub4, 3, 694367)
        Sign.sint(&sub4, 5, 694367)

        var env = [UInt8]()
        uvarint(&env, 1, UInt64(seq))
        Sign.text(&env, 6, "v04.10.03.04-bugfix")
        Sign.sint(&env, 7, pidVal)
        Sign.text(&env, 8, DeviceProfile.channel)
        Sign.blob(&env, 12, signingDev)
        env.append(0x6a)
        env.append(0x00)
        Sign.text(&env, 14, DeviceProfile.versionName)
        Sign.sint(&env, 15, 2114)
        Sign.sint(&env, 19, pickedStamp)

        var outer = [UInt8]()
        Sign.blob(&outer, 1, magic)
        Sign.sint(&outer, 2, 5)
        Sign.sint(&outer, 3, Int64(UInt32(bitPattern: randomInt32())))
        Sign.text(&outer, 4, DeviceProfile.aid)
        Sign.text(&outer, 5, did)
        Sign.text(&outer, 6, "646637794")
        Sign.text(&outer, 7, DeviceProfile.versionName)
        Sign.text(&outer, 8, "v04.10.03-ml-android")
        Sign.sint(&outer, 9, 0x040a0300)
        Sign.blob(&outer, 10, count8)
        Sign.sint(&outer, 12, ts & 0xffffffff)
        Sign.blob(&outer, 13, f13)
        Sign.blob(&outer, 14, ByteUtils.slice(sm3q, 0, 6))
        Sign.blob(&outer, 15, sub4)
        Sign.text(&outer, 16, xttdt)
        Sign.sint(&outer, 17, ts & 0xffffffff)
        Sign.text(&outer, 20, "none")
        Sign.sint(&outer, 21, 369)
        Sign.blob(&outer, 23, env)
        Sign.text(&outer, 24, "{\"cmr\":16777216,\"cmr2\":16777216,\"do\":0,\"dyn\":\"\",\"kd\":0,\"tk\":true,\"vpn\":0}")

        let sealed = seal(
            proto: outer, magic: magic, prefix: count8, signKey: key, sbox: sbox,
            ts: ts, hr: randomInt32(), xr: randomInt32(), q0: sm3q[0], f0: md5b[0]
        )
        let ladon = advanceSessionLadon(prev: 0, rand64: randomUInt64(), ts: UInt32(truncatingIfNeeded: ts))
        let traceId = String(format: "00-%016llx%016llx-%016llx-01", randomUInt64(), randomUInt64(), randomUInt64())

        var headers: [String: String] = [
            "X-Khronos": String(ts),
            "X-Argus": ByteUtils.base64Encode(ByteUtils.le32(ts)),
            "X-Ladon": ByteUtils.base64Encode(ByteUtils.be32(ladon)),
            "X-Gorgon": sessionGorgon(query: query, body: body, ts: ts, digest0: f13[0], digest1: f13[1], nonce16: count16),
            "X-Helios": Sign.heliosFor(ts: ts, nonce: randomInt32(), aid: "8662", license: 646637794),
            "X-Medusa": ByteUtils.base64Encode(sealed),
            "X-SS-STUB": ByteUtils.hexUp(md5b),
            "x-tt-trace-id": traceId
        ]
        if !xttdt.isEmpty { headers["x-tt-dt"] = xttdt }
        return Sign.Signed(query: query, ticketMs: pickedStamp, headers: headers)
    }

    private static func escapeGet(_ value: String) -> String {
        var out = [UInt8]()
        let hexUp = Array("0123456789ABCDEF".utf8)
        for b in ByteUtils.utf8(value) {
            let unreserved = (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57)
                || b == 45 || b == 95 || b == 46 || b == 42 // URLEncoder keeps - _ . *
            if unreserved {
                out.append(b)
            } else if b == 32 {
                out.append(contentsOf: [37, 50, 48]) // %20
            } else {
                out.append(37)
                out.append(hexUp[Int((b >> 4) & 0xf)])
                out.append(hexUp[Int(b & 0xf)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func joinPairs(_ kv: [(String, String)], doubleHostAbi: Bool) -> String {
        var parts = ""
        for (i, pair) in kv.enumerated() {
            if i > 0 { parts.append("&") }
            if doubleHostAbi && pair.0 == "host_abi" { parts.append("&") }
            parts.append(escapeGet(pair.0))
            parts.append("=")
            parts.append(escapeGet(pair.1))
        }
        return parts
    }

    private static func uvarint(_ out: inout [UInt8], _ field: Int, _ value: UInt64) {
        Sign.varint(&out, UInt64(field << 3))
        Sign.varint(&out, value)
    }

    private static func crc64Ecma(_ data: [UInt8]) -> UInt64 {
        let poly: UInt64 = 0x95ac9329ac4bc9b5
        var tab = [UInt64](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt64(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? ((c >> 1) ^ poly) : (c >> 1) }
            tab[i] = c
        }
        var crc: UInt64 = 0
        for b in data {
            crc = (crc >> 8) ^ tab[Int((crc ^ UInt64(b)) & 0xff)]
        }
        return crc
    }

    private static func advanceSessionLadon(prev: UInt32, rand64: UInt64, ts: UInt32) -> UInt32 {
        let v = (rand64 & ~0xf) ^ crc64App ^ UInt64(ts)
        let rot = (v << 4) | (v >> 60)
        return UInt32(truncatingIfNeeded: rot ^ UInt64(prev))
    }

    private static func buildSigningDevice(did: String, nowMs: Int64) -> [UInt8] {
        let upper = Array(ByteUtils.hexUp(Sign.md5(ByteUtils.utf8(did))).utf8)
        let alpha = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789".utf8)
        var fidBytes = [UInt8]()
        fidBytes.reserveCapacity(26)
        for i in 0..<26 {
            let c = Int(upper[i % upper.count])
            fidBytes.append(alpha[(c ^ ((i * 31) & 0xff)) % alpha.count])
        }
        let fid = String(decoding: fidBytes, as: UTF8.self)
        var out = [UInt8]()
        Sign.sint(&out, 1, 2); Sign.sint(&out, 2, 3); Sign.text(&out, 3, "8662")
        Sign.text(&out, 4, did); Sign.text(&out, 5, fid); Sign.text(&out, 6, "!noperm!")
        Sign.sint(&out, 7, 0); Sign.sint(&out, 8, 0); Sign.sint(&out, 9, 3); Sign.sint(&out, 10, 0)
        Sign.text(&out, 11, "!notset!"); Sign.text(&out, 12, "Asia/Shanghai,8"); Sign.text(&out, 13, "zh_CN")
        Sign.sint(&out, 14, 4)
        let flts: [Double] = [255.25, 35.586, 3.467, 3.467, 255.175, 42.175]
        for (i, f) in flts.enumerated() { Sign.flt(&out, 16 + i, f) }
        Sign.text(&out, 22, DeviceProfile.osVersion); Sign.sint(&out, 23, 48); Sign.sint(&out, 24, Int64(DeviceProfile.osApi))
        Sign.sint(&out, 25, nowMs - 86400_000); Sign.sint(&out, 26, nowMs - 86400_000)
        Sign.sint(&out, 27, nowMs - 86400_000); Sign.sint(&out, 28, processStart - 86400_000 + 2)
        Sign.sint(&out, 29, -1)
        DeviceProfile.writeProtoDeviceNames(&out)
        Sign.sint(&out, 38, 31)
        return out
    }

    private static func buildSdiPayload(did: String, tokArg: String) -> [UInt8] {
        var entries: [(id: Int, strVal: String?, intVal: Int64, isInt: Bool)] = []
        for id in sdiStrIds { entries.append((id, "!notset!", 0, false)) }
        for id in sdiIntIds { entries.append((id, nil, -999999, true)) }
        entries.append((2, DeviceProfile.brand, 0, false))
        entries.append((3, DeviceProfile.model, 0, false))
        entries.append((5, DeviceProfile.osDisplay, 0, false))
        entries.append((6, DeviceProfile.osVersion, 0, false))
        entries.append((7, DeviceProfile.resolutionQuery, 0, false))
        entries.append((8, nil, Int64(DeviceProfile.dpi), true))
        entries.append((9, DeviceProfile.buildId, 0, false))
        entries.append((12, "Asia/Shanghai,8", 0, false))
        entries.append((48, nil, Int64(DeviceProfile.osApi), true))
        entries.sort { $0.id < $1.id }

        var sub = [UInt8]()
        for e in entries {
            if e.isInt { Sign.sint(&sub, e.id, e.intVal) }
            else { Sign.text(&sub, e.id, e.strVal ?? "") }
        }
        var outer = [UInt8]()
        Sign.blob(&outer, 1, sub)
        Sign.text(&outer, 2, tokArg)
        Sign.text(&outer, 3, DeviceProfile.os)
        Sign.text(&outer, 4, "v04.10.03-ml-android")
        Sign.sint(&outer, 5, 0x040a0300)
        Sign.text(&outer, 6, DeviceProfile.aid)
        Sign.text(&outer, 7, DeviceProfile.versionName)
        Sign.text(&outer, 8, did)
        Sign.sint(&outer, 11, -999999)
        Sign.sint(&outer, 16, -999999)
        Sign.text(&outer, 17, "!notset!")
        return outer
    }

    private static func crc16ccitt(_ b: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0
        for v in b {
            crc ^= UInt16(v) << 8
            for _ in 0..<8 {
                crc = (crc & 0x8000) != 0 ? ((crc << 1) ^ 0x1021) : (crc << 1)
            }
        }
        return crc
    }

    private static func sdiXtea(_ buf: [UInt8], key: [UInt8], rand4: [UInt8], decrypt: Bool) -> [UInt8] {
        var k = [UInt32](repeating: 0, count: 4)
        for i in 0..<4 { k[i] = ByteUtils.rdBE32(key, i * 4) }
        let r4 = ByteUtils.rdLE32(rand4, 0)
        let rounds = 32 + Int(r4 % 5) * 8
        var iv: [UInt8] = [rand4[0], rand4[1], rand4[2], rand4[3], 0x27, 0x04, 0x20, 0x20]
        var out = buf
        var off = 0
        while off < out.count {
            if !decrypt {
                for i in 0..<8 { out[off + i] ^= iv[i] }
            }
            var v0 = ByteUtils.rdBE32(out, off)
            var v1 = ByteUtils.rdBE32(out, off + 4)
            if decrypt {
                var sum = UInt32(0x9e3779b9) &* UInt32(rounds)
                for _ in 0..<rounds {
                    v1 = v1 &- ((((v0 << 4) ^ (v0 >> 5)) &+ v0) ^ (sum &+ k[Int((sum >> 11) & 3)]))
                    sum = sum &- 0x9e3779b9
                    v0 = v0 &- ((((v1 << 4) ^ (v1 >> 5)) &+ v1) ^ (sum &+ k[Int(sum & 3)]))
                }
                var dec = ByteUtils.cat(ByteUtils.be32(v0), ByteUtils.be32(v1))
                for i in 0..<8 { dec[i] ^= iv[i] }
                iv = Array(buf[off..<(off + 8)])
                out.replaceSubrange(off..<(off + 8), with: dec)
            } else {
                var sum: UInt32 = 0
                for _ in 0..<rounds {
                    v0 = v0 &+ ((((v1 << 4) ^ (v1 >> 5)) &+ v1) ^ (sum &+ k[Int(sum & 3)]))
                    sum = sum &- 0x61c88647
                    v1 = v1 &+ ((((v0 << 4) ^ (v0 >> 5)) &+ v0) ^ (sum &+ k[Int((sum >> 11) & 3)]))
                }
                let enc = ByteUtils.cat(ByteUtils.be32(v0), ByteUtils.be32(v1))
                out.replaceSubrange(off..<(off + 8), with: enc)
                iv = enc
            }
            off += 8
        }
        return out
    }

    static func encodeSDI(payload: [UInt8], nowMs: Int64) throws -> [UInt8] {
        var comp = ByteUtils.deflateZlib(payload)
        if comp.count > 1 { comp[1] = 1 }
        var plain = [UInt8](repeating: 0, count: 4 + comp.count)
        ByteUtils.wrLE32(&plain, 0, UInt32(truncatingIfNeeded: payload.count))
        plain.replaceSubrange(4..<(4 + comp.count), with: comp)
        let pad = (-plain.count) & 7
        let pre = (pad - 1) & 3
        let rand = ByteUtils.randomBytes(5)
        var buf = [UInt8](repeating: 0, count: plain.count + pad + 8)
        buf[0] = (rand[4] & 0xf8) | UInt8(pad)
        buf.replaceSubrange((pre + 1)..<(pre + 1 + plain.count), with: plain)
        let crc = crc16ccitt(plain)
        let crcPos = (pre + 1 >= 3) ? 1 : (pre + 1 + plain.count)
        buf[crcPos] = UInt8(crc >> 8)
        buf[crcPos + 1] = UInt8(crc & 0xff)
        let enc = sdiXtea(buf, key: sdiKey, rand4: rand, decrypt: false)
        let aesIn = ByteUtils.cat([enc[0] ^ 3], enc, ByteUtils.slice(rand, 0, 4))
        let ct = try ByteUtils.aesCbcEncrypt(
            key: ByteUtils.slice(commonKey, 0, 16),
            iv: ByteUtils.slice(commonKey, 16, 32),
            data: aesIn,
            pkcs7: true
        )
        var out = [UInt8]()
        uvarint(&out, 1, 0x40400844)
        uvarint(&out, 2, 2)
        uvarint(&out, 3, 2)
        Sign.blob(&out, 4, ct)
        Sign.sint(&out, 5, nowMs)
        return out
    }

    static func decodeSDI(_ body: [UInt8]) -> SdiResult? {
        guard body.count >= 4, (body[0] & 7) == 0 else { return nil }
        do {
            var i = 0
            var topVersion: UInt64 = 0
            var ct: [UInt8]?
            while i < body.count {
                var t: UInt64 = 0; var s: UInt64 = 0
                while i < body.count {
                    let x = body[i]; i += 1
                    t |= UInt64(x & 0x7f) << s; s += 7
                    if (x & 0x80) == 0 { break }
                }
                let fn = Int(t >> 3), wt = Int(t & 7)
                if wt == 0 {
                    var v: UInt64 = 0; s = 0
                    while i < body.count {
                        let x = body[i]; i += 1
                        v |= UInt64(x & 0x7f) << s; s += 7
                        if (x & 0x80) == 0 { break }
                    }
                    if fn == 1 { topVersion = v }
                } else if wt == 2 {
                    var ln = 0; var ls = 0
                    while i < body.count {
                        let x = body[i]; i += 1
                        ln |= Int(x & 0x7f) << ls; ls += 7
                        if (x & 0x80) == 0 { break }
                    }
                    guard ln >= 0 && i + ln <= body.count else { return nil }
                    if fn == 6 { ct = Array(body[i..<(i + ln)]) }
                    i += ln
                } else {
                    return nil
                }
            }
            guard topVersion == 0x40240624, let cipherText = ct, (cipherText.count & 15) == 0 else { return nil }
            let pt = try ByteUtils.aesCbcDecrypt(
                key: ByteUtils.slice(commonKey, 0, 16),
                iv: ByteUtils.slice(commonKey, 16, 32),
                data: cipherText,
                pkcs7: true
            )
            guard pt.count >= 13, ((pt.count - 5) & 7) == 0, (pt[0] ^ pt[1]) == 3 else { return nil }
            let raw = sdiXtea(Array(pt[1..<(pt.count - 4)]), key: sdiKey, rand4: Array(pt[(pt.count - 4)..<pt.count]), decrypt: true)
            let pad = Int(raw[0] & 7)
            let pre = (pad - 1) & 3
            let zStart = 1 + pre + 4
            let compLen = raw.count - 8 - pad - 4
            guard compLen > 2 && zStart + compLen <= raw.count else { return nil }
            var z = Array(raw[zStart..<(zStart + compLen)])
            if z[0] == 0x78 && z[1] == 0x01 { z[1] = 0x9c }
            let pb = try ByteUtils.inflateZlib(z)
            var innerStatus = 0
            var token = ""
            i = 0
            while i < pb.count {
                var t: UInt64 = 0; var s: UInt64 = 0
                while i < pb.count {
                    let x = pb[i]; i += 1
                    t |= UInt64(x & 0x7f) << s; s += 7
                    if (x & 0x80) == 0 { break }
                }
                let fn = Int(t >> 3), wt = Int(t & 7)
                if wt == 0 {
                    var v: UInt64 = 0; s = 0
                    while i < pb.count {
                        let x = pb[i]; i += 1
                        v |= UInt64(x & 0x7f) << s; s += 7
                        if (x & 0x80) == 0 { break }
                    }
                    if fn == 2 {
                        let signed = Int64(bitPattern: (v >> 1) ^ (0 &- (v & 1)))
                        innerStatus = Int(signed)
                    }
                } else if wt == 2 {
                    var ln = 0; var ls = 0
                    while i < pb.count {
                        let x = pb[i]; i += 1
                        ln |= Int(x & 0x7f) << ls; ls += 7
                        if (x & 0x80) == 0 { break }
                    }
                    guard ln >= 0 && i + ln <= pb.count else { break }
                    if fn == 1 { token = ByteUtils.str(Array(pb[i..<(i + ln)])) }
                    i += ln
                } else {
                    break
                }
            }
            return SdiResult(innerStatus: innerStatus, token: token)
        } catch {
            return nil
        }
    }

    private static func sessionGorgon(query: String, body: [UInt8], ts: Int64, digest0: UInt8, digest1: UInt8, nonce16: Int) -> String {
        var data = [UInt8](repeating: 0, count: 20)
        let q = Sign.md5(ByteUtils.utf8(query))
        let m = body.isEmpty ? [UInt8](repeating: 0, count: 16) : Sign.md5(body)
        for i in 0..<4 { data[i] = q[i]; data[4 + i] = m[i] }
        ByteUtils.wrLE32(&data, 12, 0x040a0300)
        ByteUtils.wrBE32(&data, 16, UInt32(truncatingIfNeeded: ts))
        let n0 = nonce16 & 255, n1 = (nonce16 >> 8) & 255
        let key: [Int] = [0x4a, Int(digest0), 0x16, n1, 0x47, 0x6c, Int(digest1), n0]
        var s = [Int](0..<256)
        var j = 0
        for i in 0..<256 {
            j = (j + s[i] + key[i & 7]) & 255
            s[i] = s[j]
        }
        j = 0
        for i in 0..<20 {
            j += s[i + 1]
            let y = s[j & 255]
            s[i + 1] = y
            data[i] ^= UInt8(s[(y * 2) & 255] & 255)
        }
        for i in 0..<20 {
            let next = data[i == 19 ? 0 : i + 1]
            data[i] = ~(Sign.rev8(Sign.rol8(data[i], 4) ^ next) ^ 20)
        }
        let head: [UInt8] = [0x84, 4, UInt8(n0), UInt8(n1), digest0, digest1]
        return ByteUtils.hex(ByteUtils.cat(head, data))
    }

    static func branchLow(_ query: String, _ ts: Int64) -> Int {
        Int(Sign.passportIV(ByteUtils.cat(Sign.sm3(ByteUtils.utf8(query)), emptyMd5, ByteUtils.le32(ts)), 0x20230928) & 15)
    }

    static func videoTabQuery(iid: String, cdid: String, did: String, vid: String, rticket: Int64, platform: String = "android") -> String {
        let pairs: [(String, String)] = [
            ("aid", DeviceProfile.aid), ("app_name", DeviceProfile.appName),
            ("version_code", DeviceProfile.versionCode), ("version_name", DeviceProfile.versionName),
            ("channel", DeviceProfile.channel), ("device_platform", platform.isEmpty ? DeviceProfile.os : platform),
            ("device_type", DeviceProfile.model), ("os_version", DeviceProfile.osVersion),
            ("os_api", String(DeviceProfile.osApi)), ("device_brand", DeviceProfile.brand),
            ("resolution", DeviceProfile.resolutionQuery), ("dpi", String(DeviceProfile.dpi)),
            ("update_version_code", DeviceProfile.versionCode), ("iid", iid), ("cdid", cdid),
            ("device_id", did), ("video_id", vid), ("video_id_type", "0"), ("device_level", "4"),
            ("need_all_video_definition", "1"), ("need_mp4_align", "0"), ("use_os_player", "0"),
            ("video_platform", "1024"), ("source", "0"), ("from_video_id", ""), ("_rticket", String(rticket))
        ]
        return joinPairs(pairs, doubleHostAbi: false)
    }

    private static func protoGet(did: String, ts: Int64, nonce: Int32, q: [UInt8], f13: [UInt8]) -> [UInt8] {
        var device = [UInt8]()
        Sign.sint(&device, 1, 1); Sign.sint(&device, 2, 2); Sign.text(&device, 3, DeviceProfile.aid); Sign.text(&device, 4, did)
        Sign.text(&device, 5, processId); Sign.text(&device, 6, "!noperm!"); Sign.text(&device, 12, "Asia/Shanghai,8")
        Sign.text(&device, 13, DeviceProfile.locale); Sign.text(&device, 22, DeviceProfile.osVersion); Sign.sint(&device, 25, processStart)
        DeviceProfile.writeProtoDeviceNames(&device)

        var env = [UInt8]()
        Sign.text(&env, 6, "v04.10.03.04-bugfix"); Sign.text(&env, 8, DeviceProfile.channel)
        Sign.blob(&env, 12, device); Sign.text(&env, 14, DeviceProfile.versionName)

        var count = [UInt8]()
        Sign.sint(&count, 1, 1); Sign.sint(&count, 2, 1); Sign.sint(&count, 3, 1); Sign.sint(&count, 5, 1)

        var p = [UInt8]()
        Sign.blob(&p, 1, ByteUtils.unhex("2d4b4fca49750d433fb5ae2c226dcc56")); Sign.sint(&p, 2, 5)
        Sign.sint(&p, 3, Int64(UInt32(bitPattern: nonce))); Sign.text(&p, 4, DeviceProfile.aid); Sign.text(&p, 5, did)
        Sign.text(&p, 6, "646637794"); Sign.text(&p, 7, DeviceProfile.versionName); Sign.text(&p, 8, "v04.10.03-ml-android")
        Sign.sint(&p, 9, 67764992); Sign.blob(&p, 10, zeroPrefix); Sign.sint(&p, 12, ts); Sign.blob(&p, 13, f13)
        Sign.blob(&p, 14, ByteUtils.slice(q, 0, 6)); Sign.blob(&p, 15, count); Sign.sint(&p, 17, ts)
        Sign.text(&p, 20, "none"); Sign.sint(&p, 21, 377); Sign.blob(&p, 23, env)
        Sign.text(&p, 24, "{\"cmr\":16777216,\"cmr2\":16777216,\"un_h\":11,\"vpn\":0,\"kd\":0,\"dyn\":\"\",\"do\":1,\"tk\":true}")
        return p
    }

    static func signVideoTab(iid: String, cdid: String, did: String, vid: String, stamp: Int64, platform: String = "android") throws -> Sign.Signed {
        let image = try loadImage()
        let ts = stamp / 1000
        var chosenQuery: String?
        for i in 0..<1024 {
            let candidate = videoTabQuery(iid: iid, cdid: cdid, did: did, vid: vid, rticket: stamp + Int64(i), platform: platform)
            if branchLow(candidate, ts) == 12 { chosenQuery = candidate; break }
        }
        guard let query = chosenQuery else {
            throw NSError(domain: "MedusaV5", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法生成播放签名"])
        }
        let q = Sign.sm3(ByteUtils.utf8(query))
        let digest = try MetasecVm(image: image).digest(q: q, m: emptyMd5, ts: ts)
        let protobuf = protoGet(did: did, ts: ts, nonce: randomInt32(), q: q, f13: digest)
        let medusa = seal(
            proto: protobuf,
            magic: ByteUtils.slice(image, 0x665f0, 0x66600),
            prefix: zeroPrefix,
            signKey: key,
            sbox: ByteUtils.slice(image, 0xffcf9, 0x1000f9),
            ts: ts,
            hr: randomInt32(),
            xr: randomInt32(),
            q0: q[0],
            f0: digest[0]
        )
        return Sign.Signed(
            query: query,
            ticketMs: stamp,
            headers: [
                "X-Khronos": String(ts),
                "X-Helios": Sign.heliosFor(ts: ts, nonce: randomInt32(), aid: "8662", license: 646637794),
                "X-Medusa": ByteUtils.base64Encode(medusa)
            ]
        )
    }

    static func digestForTest(queryHash: [UInt8], bodyHash: [UInt8], timestamp: Int64) throws -> [UInt8] {
        let image = try loadImage()
        return try MetasecVm(image: image).digest(q: queryHash, m: bodyHash, ts: timestamp)
    }
}
