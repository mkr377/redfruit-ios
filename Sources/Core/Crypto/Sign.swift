import Foundation

enum Sign {
    @inline(__always)
    static func rol32(_ x: UInt32, _ n: Int32) -> UInt32 {
        let s = UInt32(bitPattern: n) & 31
        return s == 0 ? x : ((x << s) | (x >> (32 &- s)))
    }

    @inline(__always)
    static func rol8(_ x: UInt8, _ n: Int) -> UInt8 {
        let s = n & 7
        return s == 0 ? x : ((x << s) | (x >> (8 - s)))
    }

    @inline(__always)
    static func rev8(_ x: UInt8) -> UInt8 {
        var y: UInt8 = 0
        for i in 0..<8 {
            y |= ((x >> i) & 1) << (7 - i)
        }
        return y
    }

    static func md5(_ data: [UInt8]) -> [UInt8] { ByteUtils.md5(data) }
    static func sm3(_ data: [UInt8]) -> [UInt8] { Sm3.hash(data) }

    static func reverse(_ b: [UInt8]) -> [UInt8] {
        Array(b.reversed())
    }

    static func b64s(_ b: [UInt8]) -> String {
        ByteUtils.base64Encode(b)
    }

    // MARK: - Query canonicalization

    private static let hexUpChars: [UInt8] = Array("0123456789ABCDEF".utf8)

    static func esc(_ value: String) -> String {
        var out = [UInt8]()
        let raw = ByteUtils.utf8(value)
        out.reserveCapacity(raw.count + 8)
        for b in raw {
            let unreserved = (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57)
                || b == 45 || b == 95 || b == 46 || b == 126
            if unreserved {
                out.append(b)
            } else if b == 33 { // !
                out.append(contentsOf: [37, 50, 49])
            } else if b == 39 { // '
                out.append(contentsOf: [37, 50, 55])
            } else if b == 40 { // (
                out.append(contentsOf: [37, 50, 56])
            } else if b == 41 { // )
                out.append(contentsOf: [37, 50, 57])
            } else if b == 42 { // *
                out.append(contentsOf: [37, 50, 65])
            } else if b == 32 { // ' '
                out.append(43) // '+'
            } else {
                out.append(37)
                out.append(hexUpChars[Int((b >> 4) & 0xf)])
                out.append(hexUpChars[Int(b & 0xf)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func sortedQuery(_ values: [String: String]) -> String {
        let keys = values.keys.sorted()
        var parts = [String]()
        parts.reserveCapacity(keys.count)
        for k in keys {
            parts.append("\(esc(k))=\(esc(values[k] ?? ""))")
        }
        return parts.joined(separator: "&")
    }

    static func orderedQuery(_ pairs: [(String, String)]) -> String {
        pairs.map { "\(esc($0.0))=\(esc($0.1))" }.joined(separator: "&")
    }

    // MARK: - Passport IV

    static func passportIV(_ data: [UInt8], _ initial: UInt32) -> UInt32 {
        var iv = initial
        for i in 0..<data.count {
            let x = UInt32(data[i])
            if (i & 1) == 0 {
                iv = (iv >> 4) ^ iv ^ (iv << 6) ^ x
            } else {
                iv = ~((iv >> 7) ^ iv ^ (x | (iv << 12)))
            }
        }
        return iv
    }

    struct Branch {
        let iv: UInt32
        let q: [UInt8]
        let m: [UInt8]
    }

    static func branch(_ query: String, _ body: [UInt8], _ ts: Int64) -> Branch {
        let q = sm3(ByteUtils.utf8(query))
        let m = body.isEmpty ? [UInt8](repeating: 0, count: 16) : md5(body)
        let iv = passportIV(ByteUtils.le32(ts), passportIV(m, passportIV(q, 0x20230928)))
        return Branch(iv: iv, q: q, m: m)
    }

    // MARK: - Protobuf helpers

    static func varint(_ out: inout [UInt8], _ value: UInt64) {
        var n = value
        while n > 127 {
            out.append(UInt8((n & 127) | 128))
            n >>= 7
        }
        out.append(UInt8(n & 127))
    }

    static func sint(_ out: inout [UInt8], _ field: Int, _ n: Int64) {
        varint(&out, UInt64(field << 3))
        let zz: UInt64 = n < 0 ? UInt64(bitPattern: (-n &* 2) &- 1) : UInt64(bitPattern: n &* 2)
        varint(&out, zz)
    }

    static func blob(_ out: inout [UInt8], _ field: Int, _ data: [UInt8]) {
        guard !data.isEmpty else { return }
        varint(&out, UInt64((field << 3) | 2))
        varint(&out, UInt64(data.count))
        out.append(contentsOf: data)
    }

    static func text(_ out: inout [UInt8], _ field: Int, _ value: String) {
        blob(&out, field, ByteUtils.utf8(value))
    }

    static func flt(_ out: inout [UInt8], _ field: Int, _ n: Double) {
        varint(&out, UInt64((field << 3) | 5))
        let bits = Float(n).bitPattern
        out.append(UInt8(bits & 255))
        out.append(UInt8((bits >> 8) & 255))
        out.append(UInt8((bits >> 16) & 255))
        out.append(UInt8((bits >> 24) & 255))
    }

    static func deviceProto(_ deviceID: String) -> [UInt8] {
        var d = [UInt8]()
        d.reserveCapacity(512)
        sint(&d, 1, 1)
        sint(&d, 2, 2)
        text(&d, 3, DeviceProfile.aid)
        text(&d, 4, deviceID)
        text(&d, 5, "Ai6svO3PyrwDOUSmO6ZcResxu")
        text(&d, 6, "!noperm!")
        sint(&d, 7, -888888)
        sint(&d, 8, -888888)
        sint(&d, 9, 3)
        sint(&d, 10, -888888)
        text(&d, 11, "!notset!")
        text(&d, 12, "Asia/Shanghai,8")
        text(&d, 13, DeviceProfile.locale)
        sint(&d, 14, 4)
        let floats: [Double] = [
            255.24993896484375, 35.58599090576172, 3.467449188232422,
            3.467449188232422, 255.1754913330078, 42.17544174194336
        ]
        for (i, f) in floats.enumerated() { flt(&d, 16 + i, f) }
        text(&d, 22, DeviceProfile.osVersion)
        sint(&d, 23, 41)
        sint(&d, 24, Int64(DeviceProfile.osApi))
        for f in 25...28 { sint(&d, f, 1728388016635 + (f == 28 ? 2 : 0)) }
        sint(&d, 29, -1)
        DeviceProfile.writeProtoDeviceNames(&d)
        sint(&d, 38, 31)
        return d
    }

    static func passportProto(
        query: String, ts: Int64, nonce: Int32, deviceID: String,
        q: [UInt8], m: [UInt8], f13: [UInt8]
    ) -> [UInt8] {
        let dev = deviceProto(deviceID)
        var report = [UInt8]()
        sint(&report, 1, ts)
        sint(&report, 2, -2)
        sint(&report, 4, 200)

        var env = [UInt8]()
        sint(&env, 1, 110)
        sint(&env, 2, 146331399)
        sint(&env, 3, 146331396)
        sint(&env, 5, 7)
        text(&env, 6, "v04.06.04.03-bugfix")
        sint(&env, 7, 11001)
        blob(&env, 12, dev)
        blob(&env, 13, report)
        text(&env, 14, DeviceProfile.versionName)

        var count = [UInt8]()
        sint(&count, 1, 111)
        sint(&count, 2, 10)
        sint(&count, 3, 694367)
        sint(&count, 5, 586952199)

        var p = [UInt8]()
        p.reserveCapacity(1024)
        blob(&p, 1, ByteUtils.unhex("f7e85ffad7d7dc3bd62ac87057cf6118"))
        sint(&p, 2, 3)
        sint(&p, 3, Int64(nonce))
        text(&p, 4, DeviceProfile.aid)
        text(&p, 5, deviceID)
        text(&p, 6, "1588093228")
        text(&p, 7, DeviceProfile.versionName)
        text(&p, 8, "v04.06.04-ml-android")
        sint(&p, 9, 67503104)
        blob(&p, 10, ByteUtils.unhex("4001000000000000"))
        sint(&p, 12, ts)
        blob(&p, 13, f13)
        blob(&p, 14, ByteUtils.slice(q, 0, 6))
        blob(&p, 15, count)
        text(&p, 16, "AXYQOS6n2m60x1fVZHIrH3iol")
        sint(&p, 17, ts)
        blob(&p, 19, sm3(ByteUtils.cat(ByteUtils.utf8(query), m, ByteUtils.utf8("none"))))
        text(&p, 20, "none")
        sint(&p, 21, 312)
        blob(&p, 23, env)
        text(&p, 24, "{\"cmr\":16777216,\"cmr2\":16777216,\"un_h\":1879194040,\"vpn\":0,\"kd\":0,\"fkd\":3672518972,\"pd\":-1872573247,\"dyn\":\"\",\"do\":0,\"tk\":true}")
        return p
    }

    // MARK: - f13

    static func passportF13(iv: UInt32, ts: Int64, q: [UInt8], m: [UInt8]) -> [UInt8] {
        let group = Int(iv & 15) / 3 // since (iv & 15) in {2,5,8,11,14}, ((iv & 15) - 2) / 3 == (iv & 15) / 3
        let count = SignConst.f13Seeds[0][group] &+ UInt32(truncatingIfNeeded: ts)
        let shift = (count &+ 5) & 7
        let h = ByteUtils.unhex("8496779dd4150bf8")
        var extra = [UInt8](repeating: 0, count: h.count)
        for i in 0..<h.count {
            extra[i] = UInt8(((UInt32(h[i]) &* 257) >> shift) & 255)
        }
        let msg = ByteUtils.cat(q, m, ByteUtils.le32(ts), extra, [0xa0, 1, 0, 0])

        var start = SignConst.aesStart
        var end = SignConst.aesEnd
        for i in 0..<4 { start[i] = rol32(start[i], -Int32(count & 31)) }
        for i in 0..<4 { end[i] = rol32(end[i], -Int32((count &+ 6) & 31)) }
        let shifts: [[Int32]] = [[7, 12, 17, 22], [5, 9, 14, 20], [4, 11, 16, 23], [6, 10, 15, 21]]

        var a = start[0], b = start[1], c = start[2], d = start[3]
        for i in 0..<64 {
            let round = i / 16
            let f: UInt32
            switch round {
            case 0: f = (b & c) | (~b & d)
            case 1: f = (b & d) | (c & ~d)
            case 2: f = b ^ c ^ d
            default: f = c ^ (b | ~d)
            }
            let idx = Int(SignConst.orders[group * 64 + i])
            let word = ByteUtils.rdLE32(msg, idx * 4)
            let x = b &+ rol32(a &+ f &+ word &+ rol32(SignConst.md5c[i], -Int32((count &+ 1) & 31)), shifts[round][i % 4])
            a = d; d = c; c = b; b = x
        }
        var result = [UInt8](repeating: 0, count: 20)
        let vals = [a, b, c, d]
        for i in 0..<4 {
            ByteUtils.wrLE32(&result, i * 4, (start[i] &+ vals[i]) ^ end[i])
        }

        var check: UInt32 = 0x20220420
        for i in 0..<12 {
            let v = UInt32(result[i])
            if (i & 1) != 0 {
                check = (check >> 5) ^ check ^ ~(v | (check << 11))
            } else {
                check = (check >> 3) ^ check ^ v ^ (check << 7)
            }
        }
        ByteUtils.wrLE32(&result, 16, (check | 4) ^ 0x1000000)
        return result
    }

    // MARK: - Helios (64-bit Speck-like)

    @inline(__always)
    private static func readU64LE(_ b: [UInt8], _ o: Int) -> UInt64 {
        UInt64(ByteUtils.rdLE32(b, o)) | (UInt64(ByteUtils.rdLE32(b, o + 4)) << 32)
    }

    @inline(__always)
    private static func writeU64LE(_ b: inout [UInt8], _ o: Int, _ v: UInt64) {
        ByteUtils.wrLE32(&b, o, UInt32(truncatingIfNeeded: v))
        ByteUtils.wrLE32(&b, o + 4, UInt32(truncatingIfNeeded: v >> 32))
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

    static func helios(ts: Int64, nonce: Int32) -> String {
        heliosFor(ts: ts, nonce: nonce, aid: "8662", license: 1588093228)
    }

    static func heliosFor(ts: Int64, nonce: Int32, aid: String, license: Int64) -> String {
        let key = md5(ByteUtils.cat(ByteUtils.le32(UInt32(bitPattern: nonce)), ByteUtils.utf8(aid)))
        let raw = ByteUtils.utf8(ByteUtils.hex(key))
        var k = readU64LE(raw, 0)
        var p0 = readU64LE(raw, 8)
        var p1 = readU64LE(raw, 16)
        var p2 = readU64LE(raw, 24)
        var rounds = [UInt64]()
        rounds.reserveCapacity(34)
        rounds.append(k)
        for i in 0..<33 {
            let x = (rotr64(p0, 8) &+ k) ^ UInt64(i)
            p0 = p1; p1 = p2; p2 = x
            k = x ^ rotl64(k, 3)
            rounds.append(k)
        }
        let textBytes = ByteUtils.utf8("\(ts)-\(license)-\(aid)")
        let pad = 16 - (textBytes.count % 16)
        var plain = textBytes
        plain.append(contentsOf: repeatElement(UInt8(pad), count: pad))
        var out = [UInt8](repeating: 0, count: 4 + plain.count)
        let nb = ByteUtils.le32(UInt32(bitPattern: nonce))
        out[0] = nb[0]; out[1] = nb[1]; out[2] = nb[2]; out[3] = nb[3]
        var at = 0
        while at < plain.count {
            var a = readU64LE(plain, at)
            var b = readU64LE(plain, at + 8)
            for r in rounds {
                b = r ^ (a &+ rotr64(b, 8))
                a = b ^ rotl64(a, 3)
            }
            writeU64LE(&out, 4 + at, a)
            writeU64LE(&out, 12 + at, b)
            at += 16
        }
        return b64s(out)
    }

    // MARK: - Gorgon

    static func gorgon(query: String, body: [UInt8], ts: Int64, nonce: Int) -> String {
        let q = md5(ByteUtils.utf8(query))
        let m = body.isEmpty ? [UInt8](repeating: 0, count: 16) : md5(body)
        var data = [UInt8](repeating: 0, count: 20)
        for i in 0..<4 { data[i] = q[i]; data[4 + i] = m[i] }
        ByteUtils.wrLE32(&data, 12, 67503104)
        ByteUtils.wrBE32(&data, 16, UInt32(truncatingIfNeeded: ts))

        let key: [Int] = [0x4a, 0x40, 0x16, (nonce >> 8) & 255, 0x47, 0x6c, 1, nonce & 255]
        var s = [Int](0..<256)
        var j = 0
        for i in 0..<256 {
            j = (j + s[i] + key[i % 8]) & 255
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
            let cur = rol8(data[i], 4)
            let next = data[(i + 1) % 20]
            data[i] = ~(rev8(cur ^ next) ^ 20)
        }
        let head: [UInt8] = [0x84, 4, UInt8(nonce & 255), UInt8((nonce >> 8) & 255), 0x40, 1]
        return ByteUtils.hex(ByteUtils.cat(head, data))
    }

    // MARK: - xmxor / aesV3

    static func xmxor(_ data: [UInt8], _ key: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: data.count)
        for i in 0..<data.count {
            let k = (i * 4) & 28
            let a = key[k], b = key[k + 1]
            var v = ~(rol8(data[i], 4) &+ a) ^ b
            v = rol8(v, 3) &+ b
            out[out.count - 1 - i] = ~(v ^ a)
        }
        let flag = out[out.count - 1] ^ out[out.count - 2]
        let old = out[0]
        out[0] = out[0] &+ ~flag
        out[1] = out[1] &+ (out[0] ^ out[out.count - 1] ^ 254)
        out[2] = out[2] &+ ((flag &- old) ^ rol8(out[1], 3) ^ 2)
        if out.count > 4 {
            for i in 0..<(out.count - 4) {
                let idx = UInt8(truncatingIfNeeded: i + 3)
                out[i + 3] = out[i + 3] &+ ~(rol8(out[i + 2], 3) ^ out[i + 1] ^ idx)
            }
        }
        out[out.count - 1] ^= out[out.count - 2]
        var sum: UInt8 = 0
        for i in 1..<out.count { sum = sum &+ out[i] }
        out[0] = (out[0] ^ out[1]) &+ sum
        return out
    }

    private static let aesCon: [[Int]] = [[1, 0, 2, 3], [2, 0, 3, 1], [0, 1, 3, 2], [1, 0, 2, 3]]
    private static let aesOrders: [[Int]] = [
        [0, 9, 14, 11, 4, 13, 2, 7, 8, 1, 6, 15, 12, 5, 10, 3],
        [0, 9, 14, 15, 4, 13, 2, 7, 8, 1, 6, 3, 12, 5, 10, 11],
        [0, 9, 14, 7, 4, 13, 2, 11, 8, 1, 6, 3, 12, 5, 10, 15],
        [0, 9, 14, 11, 4, 13, 2, 7, 8, 1, 6, 15, 12, 5, 10, 3]
    ]

    @inline(__always)
    private static func xt(_ x: UInt8) -> UInt8 {
        (x & 128) != 0 ? ((x << 1) ^ 0x1b) : (x << 1)
    }

    private static func xorAdd(_ b: inout [UInt8], _ mk: [UInt8], _ con: [Int], _ base: Int) {
        for z in 0..<b.count {
            b[z] ^= mk[base + (z / 4) * 4 + con[z % 4]]
        }
    }

    static func aesBlock(_ src: [UInt8], _ box: [UInt8], _ con: [Int], _ orders: [Int], _ mk: [UInt8]) -> [UInt8] {
        var b = src
        xorAdd(&b, mk, con, 0)
        for round in 1...2 {
            var prev = b
            for z in 0..<b.count {
                let index = orders[z]
                b[z] = box[Int(prev[con[index / 4] * 4 + index % 4])]
            }
            if round == 1 {
                prev = b
                for z in 0..<b.count { b[z] = prev[(z / 4) * 4 + con[z % 4]] }
                for col in 0..<4 {
                    let aa = b[col], cc = b[4 + col], dd = b[8 + col], ee = b[12 + col]
                    let t = aa ^ cc ^ dd ^ ee
                    b[col] ^= t ^ xt(aa ^ cc)
                    b[4 + col] ^= t ^ xt(cc ^ dd)
                    b[8 + col] ^= t ^ xt(dd ^ ee)
                    b[12 + col] ^= t ^ xt(ee ^ aa)
                }
            }
            xorAdd(&b, mk, con, round * 16)
        }
        for z in 0..<b.count { b[z] ^= mk[16 + z] }
        return b
    }

    static func aesV3(_ src: [UInt8], _ ts: Int64) -> [UInt8] {
        precondition(src.count >= 248, "签名载荷过短")
        let br = Int(ts & 3)
        let box = ByteUtils.slice(SignConst.sbox, br * 256, br * 256 + 256)
        let con = aesCon[br]
        let orders = aesOrders[br]
        let initVal = SignConst.aesInit[br]
        let key = ByteUtils.unhex("f1593376766ea98d34f31b057a9d5be4")
        var mk = [UInt8](repeating: 0, count: 48)
        var r = 8
        for j in 0..<16 { mk[j] = key[j] ^ UInt8((initVal >> ((j % 4) * 8)) & 255) }
        for j in 4..<12 {
            var prev = ByteUtils.slice(mk, j * 4 - 4, j * 4)
            if j % 4 == 0 {
                prev = [
                    UInt8((initVal >> (r & 24)) & 255) ^ box[Int(prev[1])],
                    box[Int(prev[2])], box[Int(prev[3])], box[Int(prev[0])]
                ]
            }
            r += 2
            for k in 0..<4 { mk[j * 4 + k] = prev[k] ^ mk[j * 4 + k - 16] }
        }

        let data = src
        var plain = [UInt8](repeating: 0, count: 32)
        for j in 0..<31 {
            let o = j * 8
            let d0 = data[o], d1 = data[o + 1], d2 = data[o + 2], d3 = data[o + 3]
            let d4 = data[o + 4], d5 = data[o + 5], d6 = data[o + 6], d7 = data[o + 7]
            plain[j] = ((d0 >> 4) & 2) | (d1 & 64) | ((d2 >> 2) & 1) | ((d3 << 3) & 128)
                | ((d4 >> 1) & 4) | ((d5 << 3) & 16) | ((d6 << 5) & 32) | ((d7 >> 4) & 8)
        }
        plain[31] = 1

        var previous = ByteUtils.unhex("1fe109a4125283f418de9e051a969e12")
        var encrypted = [UInt8](repeating: 0, count: 32)
        for j in stride(from: 0, to: 32, by: 16) {
            for k in 0..<16 { plain[j + k] ^= previous[k] }
            previous = aesBlock(ByteUtils.slice(plain, j, j + 16), box, con, orders, mk)
            for k in 0..<16 { encrypted[j + k] = previous[k] }
        }

        var out = [UInt8](repeating: 0, count: 1 + data.count)
        out[0] = encrypted[31]
        out.replaceSubrange(1..<(1 + data.count), with: data)
        for j in 0..<31 {
            let o = 1 + j * 8
            let v = encrypted[j]
            out[o] = (out[o] & ~32) | ((v << 4) & 32)
            out[o + 1] = (out[o + 1] & ~64) | (v & 64)
            out[o + 2] = (out[o + 2] & ~4) | ((v << 2) & 4)
            out[o + 3] = (out[o + 3] & ~16) | ((v >> 3) & 16)
            out[o + 4] = (out[o + 4] & ~8) | ((v << 1) & 8)
            out[o + 5] = (out[o + 5] & ~2) | ((v >> 3) & 2)
            out[o + 6] = (out[o + 6] & ~1) | ((v >> 5) & 1)
            out[o + 7] = (out[o + 7] & 127) | ((v << 4) & 128)
        }
        return out
    }

    // MARK: - Medusa

    static func medusa(
        query: String, ts: Int64, nonce: Int32, hashRand: Int32, xmRand: Int32,
        deviceID: String, iv: UInt32, q: [UInt8], m: [UInt8]
    ) -> [UInt8] {
        let f13 = passportF13(iv: iv, ts: ts, q: q, m: m)
        var p = passportProto(query: query, ts: ts, nonce: nonce, deviceID: deviceID, q: q, m: m, f13: f13)
        let signKey = ByteUtils.unhex("8ebdfa3806ecc5cee79423e6029ed82540bc2218bb7eaef71cb691f7aa8aa2f5")
        let hrU32 = UInt32(bitPattern: hashRand)
        let key = sm3(ByteUtils.cat(signKey, ByteUtils.le32(hrU32), signKey))

        let d1 = (hrU32 >> 16) & 255
        let seedVal = ~(((d1 << 11) | (hrU32 >> 24)) ^ (d1 >> 5) ^ d1)
        let seed = ByteUtils.le32(seedVal)

        p = ByteUtils.cat(ByteUtils.unhex("4001000000000000"), xmxor(p, key))
        p = reverse(p)
        for i in 0..<p.count { p[i] ^= seed[(~i) & 3] }

        let check: UInt32 = 0x18000001 | (UInt32(q[0] & 63) << 14) | (UInt32(f13[0] & 63) << 8)
        let hr = ByteUtils.le32(hrU32)
        let body = ByteUtils.cat([0x35], ByteUtils.le32(UInt32(bitPattern: xmRand)), ByteUtils.le32(check), p, [hr[2], hr[3]])
        let encrypted = aesV3(body, ts)

        var header = ByteUtils.unhex("03000000f7e85ffad7d7dc3bd62ac87057cf6118")
        let tsU32 = UInt32(truncatingIfNeeded: ts)
        for i in stride(from: 0, to: 20, by: 4) {
            ByteUtils.wrLE32(&header, i, ByteUtils.rdLE32(header, i) ^ tsU32)
        }
        return ByteUtils.cat(header, [hr[0], hr[1]], [0, 1], encrypted)
    }

    // MARK: - Public entry

    struct Signed {
        let query: String
        let ticketMs: Int64
        let headers: [String: String]
    }

    static func sign(
        values: [String: String],
        body: [UInt8],
        stamp: Int64,
        deviceID: String,
        entropy: [UInt8]? = nil
    ) -> Signed {
        var params = values
        let pool = entropy ?? ByteUtils.randomBytes(16)
        precondition(pool.count >= 16, "本机随机数不足")

        var chosenBranch: Branch?
        var tunedStamp: Int64 = 0
        var chosenQuery = ""
        for i in 0..<256 {
            let st = stamp + Int64(i)
            params["_rticket"] = String(st)
            let candidate = sortedQuery(params)
            let b = branch(candidate, body, st / 1000)
            if ((b.iv & 15) % 3) == 2 {
                chosenQuery = candidate
                chosenBranch = b
                tunedStamp = st
                break
            }
        }
        guard let br = chosenBranch else {
            fatalError("无法选择签名分支")
        }

        let ts = Int64(UInt32(truncatingIfNeeded: tunedStamp / 1000))
        let n0 = ByteUtils.rdLE32Signed(pool, 0)
        let n1 = ByteUtils.rdLE32Signed(pool, 4)
        let n2 = ByteUtils.rdLE32Signed(pool, 8)
        let n3 = ByteUtils.rdLE32Signed(pool, 12)
        let med = medusa(query: chosenQuery, ts: ts, nonce: n0, hashRand: n1, xmRand: n2, deviceID: deviceID, iv: br.iv, q: br.q, m: br.m)

        var headers: [String: String] = [
            "X-Khronos": String(ts),
            "X-Argus": b64s(ByteUtils.le32(ts)),
            "X-Ladon": b64s(ByteUtils.be32(ts)),
            "X-SS-Req-Ticket": String(tunedStamp),
            "X-Helios": helios(ts: ts, nonce: n3),
            "X-Medusa": b64s(med),
            "X-Gorgon": gorgon(query: chosenQuery, body: body, ts: ts, nonce: Int(UInt32(bitPattern: n0) & 0xffff))
        ]
        if !body.isEmpty {
            headers["X-SS-STUB"] = ByteUtils.hexUp(md5(body))
        }
        return Signed(query: chosenQuery, ticketMs: tunedStamp, headers: headers)
    }
}
