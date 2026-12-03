import Foundation

enum PlayerSign {
    private static func pad16(_ b: [UInt8]) -> [UInt8] {
        let n = 16 - (b.count % 16)
        var out = b
        out.append(contentsOf: repeatElement(UInt8(n), count: n))
        return out
    }

    @inline(__always)
    private static func wordLE(_ b: [UInt8], _ at: Int) -> UInt64 {
        UInt64(ByteUtils.rdLE32(b, at)) | (UInt64(ByteUtils.rdLE32(b, at + 4)) << 32)
    }

    @inline(__always)
    private static func le64(_ v: UInt64) -> [UInt8] {
        ByteUtils.cat(ByteUtils.le32(UInt32(truncatingIfNeeded: v)), ByteUtils.le32(UInt32(truncatingIfNeeded: v >> 32)))
    }

    @inline(__always)
    private static func rotl64(_ v: UInt64, _ n: Int) -> UInt64 {
        let s = UInt64(n & 63)
        return s == 0 ? v : ((v << s) | (v >> (64 - s)))
    }

    @inline(__always)
    private static func rotr64(_ v: UInt64, _ n: Int) -> UInt64 {
        let s = UInt64(n & 63)
        return s == 0 ? v : ((v >> s) | (v << (64 - s)))
    }

    final class Proto {
        private var out = [UInt8]()
        private let narrow: Bool
        init(narrow: Bool) { self.narrow = narrow }

        private func writeVar(_ value: Int64) {
            var n = narrow ? (UInt64(bitPattern: value) & 0xffffffff) : UInt64(bitPattern: value)
            while (n & ~127) != 0 {
                out.append(UInt8((n & 127) | 128))
                n >>= 7
            }
            out.append(UInt8(n))
        }

        @discardableResult
        func n(_ tag: Int, _ val: Int64) -> Proto {
            writeVar(Int64(tag << 3))
            writeVar(val)
            return self
        }

        @discardableResult
        func b(_ tag: Int, _ bytes: [UInt8]) -> Proto {
            writeVar(Int64((tag << 3) | 2))
            writeVar(Int64(bytes.count))
            out.append(contentsOf: bytes)
            return self
        }

        @discardableResult
        func s(_ tag: Int, _ str: String) -> Proto {
            b(tag, ByteUtils.utf8(str))
        }

        var bytes: [UInt8] { out }
    }

    static func simon(plain: [UInt8], secret: [UInt8]) -> [UInt8] {
        var keys = [UInt64](repeating: 0, count: 72)
        for i in 0..<4 { keys[i] = wordLE(secret, i * 8) }
        for i in 4..<72 {
            let x = rotr64(keys[i - 1], 3) ^ keys[i - 3]
            let zBit = (UInt64(0x3dc94c3a046d678b) >> UInt64((i - 4) % 62)) & 1
            keys[i] = ~keys[i - 4] ^ x ^ rotr64(x, 1) ^ zBit ^ 3
        }
        let blocks = pad16(plain)
        var out = [UInt8]()
        out.reserveCapacity(blocks.count)
        var at = 0
        while at < blocks.count {
            var a = wordLE(blocks, at)
            var b = wordLE(blocks, at + 8)
            for k in keys {
                let next = a ^ (rotl64(b, 1) & rotl64(b, 8)) ^ rotl64(b, 2) ^ k
                a = b; b = next
            }
            out.append(contentsOf: le64(a))
            out.append(contentsOf: le64(b))
            at += 16
        }
        return out
    }

    static func ladon(ts: Int64, aid: String, salt: [UInt8]) -> String {
        let ascii = ByteUtils.utf8(ByteUtils.hex(ByteUtils.md5(ByteUtils.cat(salt, ByteUtils.utf8(aid)))))
        var q: [UInt64] = [wordLE(ascii, 16), wordLE(ascii, 24)]
        var a = wordLE(ascii, 0)
        var b = wordLE(ascii, 8)
        var keys = [UInt64](repeating: 0, count: 34)
        for i in 0..<34 {
            keys[i] = a
            let next = (rotr64(b, 8) &+ a) ^ UInt64(i)
            q.append(next)
            a = next ^ rotl64(a, 3)
            b = q.removeFirst()
        }
        let data = pad16(ByteUtils.utf8("\(ts)-1611921764-\(aid)"))
        var out = salt
        out.reserveCapacity(salt.count + data.count)
        var at = 0
        while at < data.count {
            var x = wordLE(data, at)
            var y = wordLE(data, at + 8)
            for k in keys {
                y = k ^ (x &+ rotr64(y, 8))
                x = y ^ rotl64(x, 3)
            }
            out.append(contentsOf: le64(x))
            out.append(contentsOf: le64(y))
            at += 16
        }
        return ByteUtils.base64Encode(out)
    }

    private static func parseQueryParams(_ query: String) -> [String: String] {
        var p = [String: String]()
        for part in query.split(separator: "&") {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let k = String(part[..<eq]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(part[..<eq])
            let v = String(part[part.index(after: eq)...]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(part[part.index(after: eq)...])
            p[k] = v
        }
        return p
    }

    static func openHeaders(query: String, body: [UInt8]?, now: Int64, salt: [UInt8]? = nil, random: Int32? = nil) throws -> [String: String] {
        let actualSalt = salt ?? ByteUtils.randomBytes(4)
        let actualRandom = random ?? Int32(bitPattern: ByteUtils.rdLE32(ByteUtils.randomBytes(4), 0))
        let p = parseQueryParams(query)
        let aid = p["aid"] ?? DeviceProfile.aid
        let ts = now / 1000
        var h: [String: String] = [
            "X-SS-Req-Ticket": String(ts * 1000),
            "X-Khronos": String(ts),
            "X-Ladon": ladon(ts: ts, aid: aid, salt: actualSalt),
            "X-Argus": try openArgus(query: query, body: body, ts: ts, aid: aid, p: p, random: actualRandom)
        ]
        if let body = body, !body.isEmpty {
            h["X-SS-STUB"] = ByteUtils.hexUp(ByteUtils.md5(body))
        }
        return h
    }

    static func openArgus(query: String, body: [UInt8]?, ts: Int64, aid: String, p: [String: String], random: Int32) throws -> String {
        let sub = Proto(narrow: true).n(1, 1).n(2, 1).n(3, 1).n(7, 0xc792eccc)
        let env = Proto(narrow: true).s(1, p["device_type"] ?? "NX551J").n(2, 8196).n(4, 0x80e0d800)
        let bodyHashInput = (body == nil || body!.isEmpty) ? [UInt8](repeating: 0, count: 16) : ByteUtils.md5(body!)
        let queryHashInput = query.isEmpty ? [UInt8](repeating: 0, count: 16) : ByteUtils.utf8(query)
        let message = Proto(narrow: true)
            .n(1, 1077940818).n(2, 2).n(3, Int64(random))
            .s(4, aid).s(5, p["device_id"] ?? "").s(6, "1611921764")
            .s(7, p["version_name"] ?? "").s(8, "v04.04.05-ov-android")
            .n(9, 134744640).b(10, [UInt8](repeating: 0, count: 8)).n(11, 0).n(12, ts * 2)
            .b(13, ByteUtils.slice(Sign.sm3(bodyHashInput), 0, 6))
            .b(14, ByteUtils.slice(Sign.sm3(queryHashInput), 0, 6))
            .b(15, sub.bytes).s(16, p["iid"] ?? "").s(20, "none").n(21, 738)
            .b(23, env.bytes).n(25, 2).bytes

        let enc = simon(plain: message, secret: ByteUtils.unhex("fc78e0a9657a0c748ce51559903ccf03510e51d3cff232d71343e88a321c5304"))
        let mask = ByteUtils.unhex("f2f7fcfff2f7fcff")
        var container = ByteUtils.cat(mask, enc, ByteUtils.unhex("eafb2cfe8568519154"))
        for i in 8..<container.count { container[i] ^= mask[i % 8] }
        let ct = try ByteUtils.aesCbcEncrypt(
            key: ByteUtils.unhex("d31e3718288a1027baab59f146a09a9c"),
            iv: ByteUtils.unhex("ea180a0336ed352fcd24e4d50018ae54"),
            data: ByteUtils.cat(Array(container.reversed()), ByteUtils.unhex("616f")),
            pkcs7: true
        )
        return ByteUtils.base64Encode(ByteUtils.cat(ByteUtils.unhex("f281"), ct))
    }

    static func singleHeaders(query: String, body: [UInt8]?, device: String, now: Int64, nonce: [UInt8]? = nil) throws -> [String: String] {
        let actualNonce = nonce ?? ByteUtils.randomBytes(11)
        precondition(actualNonce.count == 11, "nonce")
        let ts = now / 1000
        var input = ByteUtils.cat(
            ByteUtils.slice(ByteUtils.md5(ByteUtils.utf8(query)), 0, 4),
            body == nil ? [UInt8](repeating: 0, count: 4) : ByteUtils.slice(ByteUtils.md5(body!), 0, 4),
            [UInt8](repeating: 0, count: 4),
            ByteUtils.unhex("00060b1c"),
            ByteUtils.be32(ts)
        )
        let key = ByteUtils.unhex("44b9b9d9a4aef9fca493aa757ca3c2c4a496938f")
        for i in 0..<input.count { input[i] ^= key[i] }
        for i in 0..<input.count {
            let v = input[i]
            let swapped = (v << 4) | (v >> 4)
            let next = input[(i + 1) % input.count]
            input[i] = Sign.rev8(swapped ^ next) ^ 0xeb
        }
        var h: [String: String] = [
            "X-Gorgon": ByteUtils.hex(ByteUtils.cat(ByteUtils.unhex("8404401c0000"), input)),
            "X-Khronos": String(ts),
            "X-SS-Req-Ticket": String(now),
            "X-Argus": try singleArgus(query: query, body: body, device: device, ts: ts, nonce: actualNonce),
            "X-Ladon": ladon(ts: ts, aid: "8662", salt: ByteUtils.slice(actualNonce, 2, 6))
        ]
        if let body = body {
            h["X-SS-STUB"] = ByteUtils.hexUp(ByteUtils.md5(body))
        }
        return h
    }

    static func singleArgus(query: String, body: [UInt8]?, device: String, ts: Int64, nonce: [UInt8]) throws -> String {
        let random = Int64(ByteUtils.rdLE32(nonce, 6) & 0x7fffffff)
        let nested = Proto(narrow: false).n(1, 1).n(2, 1).n(3, 1).n(7, 3348294860).bytes
        let env = Proto(narrow: false).s(1, "25053RT47C").s(2, "16").s(3, "update_64").n(4, 2147483648).bytes
        let bodyHashInput = body == nil ? [UInt8](repeating: 0, count: 16) : ByteUtils.md5(body!)
        let message = Proto(narrow: false)
            .n(1, 0x40401252).n(2, 2).n(3, random)
            .s(4, "8662").s(5, device).s(6, "1611921764")
            .s(7, "7.3.5.32").s(8, "v04.07.01-ml-android")
            .n(9, 135135744).b(10, [UInt8](repeating: 0, count: 8)).n(11, 0).n(12, ts * 2)
            .b(13, ByteUtils.slice(Sign.sm3(bodyHashInput), 0, 6))
            .b(14, ByteUtils.slice(Sign.sm3(ByteUtils.utf8(query)), 0, 6))
            .b(15, nested).b(16, []).s(20, "none").n(21, 738)
            .b(23, env).n(25, 2).bytes

        let secret = ByteUtils.unhex("ac1adaae95a7af94a5114ab3b3a97dd80050aa0a39314c40528caec95256c28c")
        var enc = simon(plain: message, secret: Sign.sm3(ByteUtils.cat(secret, ByteUtils.unhex("3ccc567b"), secret)))
        let mask = ByteUtils.unhex("d04ffdffd04ffdff")
        for i in 0..<enc.count { enc[i] ^= mask[i % 8] }
        let container = ByteUtils.cat(ByteUtils.unhex("a6e783ee7001100918"), Array(ByteUtils.cat(mask, enc).reversed()), ByteUtils.unhex("567b"))
        let ct = try ByteUtils.aesCbcEncrypt(
            key: ByteUtils.md5(ByteUtils.slice(secret, 0, 16)),
            iv: ByteUtils.md5(ByteUtils.slice(secret, 16, 32)),
            data: container,
            pkcs7: true
        )
        return ByteUtils.base64Encode(ByteUtils.cat(ByteUtils.unhex("3ccc"), ct))
    }
}
