// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Security

/// Portable V5 playback request signer ported from PortableV5.java (hongguo-v1.2.25 portable_v5.go).
enum PortableV5 {
    static let ua =
        "com.phoenix.read/73932 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3; "
        + "Cronet/TTNetVersion:04657795 2026-01-23 QuicVersion:c67e9834 2025-09-08)"
    private static let endpoint =
        "https://api5-normal-sinfonlineb.fqnovel.com/novel/player/multi_video_model/v1/"
    private static let magic = ByteUtils.unhex("2d4b4fca49750d433fb5ae2c226dcc56")
    private static let sbox = ByteUtils.unhex(
        "53290fe9e51f316f90f74a7e034d367784ab49237cd0135cdc632c322fd3be0e2624a417ecd9151a7ff64f60730a87f9445ec6ada2f865d22b696c4188f24c0df37b75510b939f6bc2fe6883e68bc8c722181ba0bdb08c9871b50c9a16b46eea8eed20ba4b8a14e0fcf1468dbbef05a93e5a9d7dcf06898635c1fd99f5de287a80c594daaab19b6279fbd75070cb52eb2555c456e39e7839853874e2f0013ac0b64742d8ca10e4b79c955de8b843ce4ed464a6a72ed508091c92e7b3eedd1e1dd12afac321618fa3d65f9167c982f43d66a53c6a1997585b346dbf9672ff37cdbc073b2dae11453304df00815476b2a13fccdb30b957a8acafe1274002485912"
        + "38922563e36406d37a24100b7902a028044e218453c2a399199c9d13dc40c55ba67e502273850ebdc1a2e2188b8f2d9e3cb909b8c46a2a9f4a6dd93007eafa65b7b3a881aa908cc74f0ad76bbbb58617c37012ca05a469fd44e62eecf1e4272ce860c0ae5eadf99b20d8f0234174006f3f110d7657d01645d4eff8f71471cbfe1cb2f52648727bf3c9de55153e031b4d61757db63dbf7782eeafe9018a8891362fb14759ac32bab03b349aeb5a377c5156be4c8dfbe13a684bda39cf836697c894545fe0f2491acea9fc6252f4ff1e0fe72bd2df6e67a7f635e5bcc6d1a5dd951d89960887a18eb40c785cdb1f80ed42299333ab98cdd67f316cd54346585dcc"
        + "d759fb722789b08807cc0fda293f7e5e1819bb0353517020b31d3d00374952bea2c421e862040a9ec892a05b266b7a0d0cc316f483b81af39715657ffe32ad8de0c13077646035236ee5363e5f900e9a7cf850a81cd9960b6df73317226f99eaa6fff15cec34acb98246639b918ab2851466a7cdfc4ad1b52c2ae95a58d3734e47ddd5b7560193f644ef9c408b7dee39b4d6aabf4de761e3252d4c7ba3843187745d55e6a5db05d42b45caed43c0c5d0b64bfa9d94a4a9d8f2f0e1a108dcfd288fd2bc1fc7bd675412138169cb09249875ba3b68cfb11180afae104fc9789571c6dfce02413886796ae21e3c488cc21b9f423a066c2eabf98e2fdeeb5776e4f5"
        + "d09a515ba58cbbab3e37b09fd4f6d9244df80512e84cd7956be301cf64f1429d58577cc241f3a2c655144f81aaf95a4e108da894b38970561ae9002619fbbac91fa922ed202bfc62cb08e0de2a7f3631435f8b47c8a3c563b4db4071ce74c46da6fa696a9e282d1e825d663b93bfd56c48dce1884bb10fccea063929f746443fd830a4232e53da21a1f2d1bdfebc3a02c10a1b8ad31d04fd616590d272ac737e98eb33af60528716bee78ec0ee8699031177277d9cff32542c67caf5f44591681335ae0e178f3409a7803db83892dde5b9b7f0c750e24aef077badd678a09b850b84ec1597e4963cb5e675df1c0d6fb618496ecd76c35c798325590c2fb27a5e"
    )

    private static let perm8x8: [Int] = [
        47,6,34,19,49,56,28,13,40,7,35,20,50,57,29,14,
        41,0,36,21,51,58,30,15,42,1,37,22,52,59,31,8,
        43,2,38,23,53,60,24,9,44,3,39,16,54,61,25,10,
        45,4,32,17,55,62,26,11,46,5,33,18,48,63,27,12
    ]
    private static let shaR10: [UInt32] = [0xee47628f, 0xfea29f0d, 0xd48bffbe, 0xc463604f, 0x9d4a97c2, 0xe73bef7f]
    private static let shaK: [UInt32] = [
        0xebb64faf, 128638146, 0xcf3187bf, 0xe01138ff, 1829502207, 1513137086, 0xb41ad638, 873991864,
        0xf233eb6f, 0xb1a584cc, 0xccc30dc7, 1204935505, 0xd55653de, 1890078625, 1464286226, 0xf76f0288,
        738688778, 0xda0dcad0, 0xfbb86f6c, 0xfdc4cf00, 1753874957, 0xe676c6a6, 0x8cd6338b, 440175886,
        0xcce8b06b, 1792077067, 0xa0522717, 0xdc71ac83, 579197809, 0xd5b4dda6, 1936688720, 1700802668,
        1635574438, 0xe423417e, 172024131, 1414414386, 0x88dffb2a, 1902910176, 1279687304, 95566771,
        0xe1d0b866, 0xbaa3dcb8, 0xae3374d3, 0xc3381a50, 386070363, 0xfe6da368, 0xf0b4cf48, 1309670328,
        1923797261, 650459709, 0xf2bce0f6, 0xb4557581, 1243971549, 0x8c3182a2, 0xab0b3b86, 1029569300,
        1326462516, 0xd37b52d7, 1146027798, 0xeb0a33d1, 1822977902, 2640807, 137919738, 1605596550
    ]
    private static let shaTail4: [UInt32] = [250, 69, 97, 215]
    private static let shaH0: [UInt32] = [2059030472, 1729520903, 1677982208, 873419055, 984304912, 0xb31d643a, 0xab4fabed, 0x804b3850]
    private static let shaCfg: [[Int]] = [
        [100,4,0,2,5,6,1,3,0,7,7],
        [96,0,5,7,2,1,3,6,5,4,2],
        [94,3,7,0,1,2,5,6,5,4,3],
        [97,2,6,1,5,3,4,7,1,0,4],
        [96,1,3,4,0,6,2,5,0,7,7],
        [99,1,6,0,3,5,2,7,5,4,6]
    ]
    private static let md5R11: [UInt32] = [0x98a37f5b, 0xe6efe002, 0xc11ad40f, 0xdd6c7f72, 0xa2a4da51]
    private static let md5H0: [UInt32] = [2044785403, 0xc8b52570, 0xebc2f8cd, 2081443219]
    private static let md5Fm: [UInt32] = [431900774, 0xe85986b4, 0xe19b326e, 1909577684]
    private static let md5Tail8: [UInt32] = [132, 150, 119, 157, 212, 21, 11, 248]
    private static let md5K: [UInt32] = [
        0xa7aefe20, 1900671446, 1206176263, 0xe9b58f67, 0x93b924de, 0xc614d0f5, 951050479, 0xb2bbad73,
        0xe24444c3, 0x9d3aec9b, 0xdf7b37e4, 0xd8b16d40, 0xf8ac31b8, 1991878923, 836252654, 0x953fce64,
        892704164, 1175044411, 915558408, 0x8c6d0925, 1576386935, 486274347, 0x8a4fa7f0, 290235230,
        0x8193f984, 2054850355, 829076693, 1008783305, 0xa6d84453, 974671884, 2039399546, 0x97a76b28,
        1724186518, 1366385731, 231930939, 0xb5696da7, 0xbbeb3ac5, 1548997124, 0xd32608ce, 1920580076,
        0xf4188ecf, 0xf7d793db, 858571921, 0xab76ae15, 0x9bebe727, 413143940, 1542060199, 1603315540,
        968254400, 912735363, 2090005780, 0x9d7d94d7, 0xe2e8d9aa, 1602133673, 2059224401, 1453196762,
        1084380722, 1039509925, 0xbab37d80, 1161987804, 1063079544, 64468829, 0xb1fe4af7, 0xa5ab26a3
    ]
    private static let md5Shift: [[UInt32]] = [
        [7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22],
        [5,9,14,20,5,9,14,20,5,9,14,20,5,9,14,20],
        [4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23],
        [6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21]
    ]
    private static let md5Idx: [[[Int]]] = [
        [[8,1,12,11,9,6,0,4,13,7,3,2,10,5,14,15],[8,3,6,14,11,9,15,5,0,1,10,13,7,4,2,12],[13,3,11,1,14,11,4,12,6,8,5,7,2,9,15,10],[13,7,15,3,12,0,6,5,5,1,4,11,2,14,9,10]],
        [[9,8,13,6,10,7,14,11,0,1,2,15,12,4,5,3],[9,2,7,5,6,10,3,4,14,8,12,0,1,11,15,13],[0,2,6,8,5,6,11,13,7,9,4,1,15,10,3,12],[0,1,3,2,13,14,7,4,4,8,11,6,15,5,10,12]],
        [[10,11,7,14,9,12,2,13,3,6,15,5,0,8,1,4],[10,15,12,1,14,9,4,8,2,11,0,3,6,13,5,7],[3,15,14,11,1,14,13,7,12,10,8,6,5,9,4,0],[3,6,4,15,7,2,12,8,8,11,13,14,5,1,9,0]],
        [[7,5,11,12,6,1,15,14,13,8,4,3,9,0,10,2],[7,4,1,10,12,6,2,0,15,5,9,13,8,14,3,11],[13,4,12,5,10,12,14,11,1,7,0,8,3,6,2,9],[13,8,2,4,11,15,1,0,0,5,14,12,3,10,6,9]],
        [[5,8,3,6,4,2,0,12,10,7,15,9,13,11,1,14],[5,15,2,1,6,4,14,11,0,8,13,10,7,12,9,3],[10,15,6,8,1,6,12,3,2,5,11,7,9,4,14,13],[10,7,14,15,3,0,2,11,11,8,12,6,9,1,4,13]]
    ]
    private static let aesInit: [UInt32] = [0xbbb5de72, 0xd4638d5b, 0x92a5f73b, 0x89f8a1c9]
    private static let aesCon: [[Int]] = [[2,0,3,1],[1,3,2,0],[3,2,1,0],[2,3,1,0]]
    private static let aesOrder: [[Int]] = [
        [8,13,6,7,0,5,10,3,12,9,2,11,4,1,14,15],
        [4,9,2,11,12,1,6,7,8,5,14,3,0,13,10,15],
        [12,5,2,15,8,1,14,3,4,13,10,7,0,9,6,11],
        [8,5,2,3,12,1,10,11,4,9,14,7,0,13,6,15]
    ]

    private static let seqLock = NSLock()
    private static var seqCounter: Int32 = 1

    private static func nextSeq() -> Int32 {
        seqLock.lock()
        defer { seqLock.unlock() }
        seqCounter &+= 1
        return max(2, seqCounter)
    }

    private static func randomInt(_ bound: Int32) -> Int32 {
        var val: UInt32 = 0
        _ = SecRandomCopyBytes(kSecRandomDefault, 4, &val)
        return Int32(val % UInt32(bound))
    }

    @inline(__always) private static func ror32(_ v: UInt32, _ n: UInt32) -> UInt32 {
        let s = n & 31
        return s == 0 ? v : ((v >> s) | (v << (32 &- s)))
    }

    @inline(__always) private static func rol32(_ v: UInt32, _ n: UInt32) -> UInt32 {
        let s = n & 31
        return s == 0 ? v : ((v << s) | (v >> (32 &- s)))
    }

    private static func iv2022(_ data: [UInt8], _ initial: UInt32) -> UInt32 {
        var iv = initial
        for i in 0..<data.count {
            let x = UInt32(data[i])
            if (i & 1) == 0 {
                iv = (iv >> 3) ^ iv ^ (iv << 7) ^ x
            } else {
                iv = (iv >> 5) ^ iv ^ ~(x | (iv << 11))
            }
        }
        return iv
    }

    private static func pv5Encode(_ s: String) -> String {
        let raw = ByteUtils.utf8(s)
        let digits: [Character] = Array("0123456789ABCDEF")
        var out = ""
        out.reserveCapacity(raw.count + 16)
        for b in raw {
            let c = Int(b)
            if (c >= 0x61 && c <= 0x7a)
                || (c >= 0x41 && c <= 0x5a)
                || (c >= 0x30 && c <= 0x39)
                || c == 0x2d || c == 0x5f || c == 0x2e || c == 0x7e || c == 0x2a {
                out.append(Character(UnicodeScalar(b)))
            } else {
                out.append("%")
                out.append(digits[(c >> 4) & 15])
                out.append(digits[c & 15])
            }
        }
        return out
    }

    private static func shaHead(sm3q: [UInt8], md5b: [UInt8], ts: UInt32, branch: Int) -> [UInt8] {
        let idx = Int(UInt32(bitPattern: Int32(branch)) / 3)
        let r10 = shaR10[idx]
        var K = [UInt32](repeating: 0, count: 64)
        for i in 0..<64 { K[i] = ror32(shaK[i], r10 &+ ts &+ 1) }

        var msg = [UInt8](repeating: 0, count: 64)
        for i in 0..<32 { msg[i] = sm3q[i] }
        for i in 0..<16 { msg[32 + i] = md5b[i] }
        ByteUtils.wrLE32(&msg, 48, ts)
        let sh = (r10 &+ ts &+ 2) & 7
        for i in 0..<4 {
            let v = shaTail4[i]
            msg[52 + i] = UInt8((((v << 8) | v) >> sh) & 255)
        }
        msg[62] = 0x01
        msg[63] = 0xa0

        var W = [UInt32](repeating: 0, count: 128)
        for i in 0..<16 {
            let o = i * 4
            W[i] = (UInt32(msg[o]) << 24) | (UInt32(msg[o + 1]) << 16)
                | (UInt32(msg[o + 2]) << 8) | UInt32(msg[o + 3])
        }
        for i in 0..<112 {
            let w1 = W[i + 1], w14 = W[i + 14]
            let s0 = ror32(w1, 7) ^ ror32(w1, 18) ^ (w1 >> 3)
            let s1 = ror32(w14, 17) ^ ror32(w14, 19) ^ (w14 >> 10)
            W[i + 16] = W[i] &+ s0 &+ W[i + 9] &+ s1
        }
        var H0 = [UInt32](repeating: 0, count: 8)
        for i in 0..<8 { H0[i] = ror32(shaH0[i], ts &+ r10) }
        var S = H0
        let cfg = shaCfg[idx]
        let rounds = cfg[0]
        let ce = cfg[1], ca = cfg[2], cg = cfg[3], cf = cfg[4], ch = cfg[5]
        let cb = cfg[6], cc = cfg[7], cw1 = cfg[8], cd = cfg[9], cw2 = cfg[10]
        for i in 0..<rounds {
            let se = S[ce]
            let s1 = ror32(se, 6) ^ ror32(se, 11) ^ ror32(se, 25)
            let chv = (se & S[cf]) ^ ((~se) & S[cg])
            let kIdx = Int((UInt32(i) &+ r10) & 63)
            let wIdx = Int((UInt32(i) &+ r10) & 127)
            let t1 = S[ch] &+ s1 &+ chv &+ K[kIdx] &+ W[wIdx]
            let sa = S[ca]
            let s0 = ror32(sa, 2) ^ ror32(sa, 13) ^ ror32(sa, 22)
            let maj = (sa & S[cb]) ^ (sa & S[cc]) ^ (S[cb] & S[cc])
            let t2 = s0 &+ maj
            let dVal = S[cd]
            let last = S[7]
            for j in stride(from: 7, through: 1, by: -1) { S[j] = S[j - 1] }
            S[0] = last
            S[cw2] = t1 &+ t2
            S[cw1] = dVal &+ t1
        }
        var full = [UInt8](repeating: 0, count: 32)
        for i in 0..<8 {
            let v = S[i] &+ H0[i]
            full[i * 4] = UInt8((v >> 24) & 255)
            full[i * 4 + 1] = UInt8((v >> 16) & 255)
            full[i * 4 + 2] = UInt8((v >> 8) & 255)
            full[i * 4 + 3] = UInt8(v & 255)
        }
        var out = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { out[i] = full[i] ^ full[16 + i] }
        return out
    }

    private static func md5Head(sm3q: [UInt8], md5b: [UInt8], ts: UInt32, branch: Int) -> [UInt8] {
        let x = (branch & 0xd) * 0x56
        let r10 = ((x >> 15) & 0xff) + ((x >> 8) & 0xff)
        let r11 = md5R11[r10]
        var H0 = [UInt32](repeating: 0, count: 4)
        var FM = [UInt32](repeating: 0, count: 4)
        var K = [UInt32](repeating: 0, count: 64)
        for i in 0..<4 {
            H0[i] = ror32(md5H0[i], ts &+ r11)
            FM[i] = ror32(md5Fm[i], ts &+ r11 &+ 6)
        }
        for i in 0..<64 { K[i] = ror32(md5K[i], ts &+ r11 &+ 1) }

        var msg = [UInt8](repeating: 0, count: 64)
        for i in 0..<32 { msg[i] = sm3q[i] }
        for i in 0..<16 { msg[32 + i] = md5b[i] }
        ByteUtils.wrLE32(&msg, 48, ts)
        let sh = (ts &+ r11 &+ 5) & 7
        for i in 0..<8 {
            let v = md5Tail8[i]
            msg[52 + i] = UInt8((((v << 8) | v) >> sh) & 255)
        }
        msg[60] = 0xa0
        msg[61] = 0x01

        var M = [UInt32](repeating: 0, count: 16)
        for i in 0..<16 {
            let o = i * 4
            M[i] = UInt32(msg[o]) | (UInt32(msg[o + 1]) << 8)
                | (UInt32(msg[o + 2]) << 16) | (UInt32(msg[o + 3]) << 24)
        }
        var a = H0[0], b = H0[1], c = H0[2], d = H0[3]
        for r in 0..<4 {
            for i in 0..<16 {
                let f: UInt32
                if r == 0 { f = (b & c) | ((~b) & d) }
                else if r == 1 { f = (d & b) | ((~d) & c) }
                else if r == 2 { f = b ^ c ^ d }
                else { f = c ^ (b | (~d)) }
                let t = a &+ f &+ M[md5Idx[r10][r][i]] &+ K[r * 16 + i]
                let nb = b &+ rol32(t, md5Shift[r][i])
                a = d; d = c; c = b; b = nb
            }
        }
        var out = [UInt8](repeating: 0, count: 16)
        let st = [a, b, c, d]
        for i in 0..<4 { ByteUtils.wrLE32(&out, i * 4, (H0[i] &+ st[i]) ^ FM[i]) }
        return out
    }

    private static func buildProto(seq: Int32, rnd: Int32, did: String, f13: [UInt8], sm3q: [UInt8], ts: Int32) -> [UInt8] {
        var sub4 = [UInt8]()
        Sign.sint(&sub4, 1, Int64(seq))
        Sign.sint(&sub4, 2, 694367)
        Sign.sint(&sub4, 3, 694367)
        Sign.sint(&sub4, 5, 694367)

        var out = [UInt8]()
        Sign.blob(&out, 1, magic)
        Sign.sint(&out, 2, 5)
        Sign.sint(&out, 3, Int64(rnd))
        Sign.text(&out, 4, "8662")
        Sign.text(&out, 5, did)
        Sign.text(&out, 6, "646637794")
        Sign.text(&out, 8, "v04.10.03-ml-android")
        Sign.sint(&out, 9, 0x040a0300)
        Sign.blob(&out, 10, [UInt8](repeating: 0, count: 8))
        Sign.sint(&out, 12, Int64(ts))
        Sign.blob(&out, 13, f13)
        Sign.blob(&out, 14, ByteUtils.slice(sm3q, 0, 6))
        Sign.blob(&out, 15, sub4)
        Sign.sint(&out, 17, Int64(ts))
        return out
    }

    private static func pv5Extract(_ body: [UInt8]) -> [UInt8] {
        let nGroups = body.count / 8
        var out = [UInt8](repeating: 0, count: 31)
        var idx = 0
        for row in 0..<8 {
            let base = row * 8
            for g in 0..<nGroups {
                var val = 0
                for bit in 0..<8 {
                    let pos = perm8x8[base + bit]
                    let byteIdx = (pos >> 3) + g * 8
                    let bitIdx = pos & 7
                    val |= ((Int(body[byteIdx]) >> bitIdx) & 1) << bit
                }
                out[idx] = UInt8(val)
                idx += 1
                if idx == 31 { return out }
            }
        }
        return out
    }

    private static func pv5Embed(_ body: inout [UInt8], _ data: [UInt8]) {
        let nGroups = body.count / 8
        var idx = 0
        for row in 0..<8 {
            let base = row * 8
            for g in 0..<nGroups {
                let d = Int(data[idx])
                idx += 1
                for bit in 0..<8 {
                    let pos = perm8x8[base + bit]
                    let byteIdx = (pos >> 3) + g * 8
                    let bitIdx = pos & 7
                    let mask = UInt8(1 << bitIdx)
                    let bitVal = UInt8(((d >> bit) & 1) << bitIdx)
                    body[byteIdx] = (body[byteIdx] & ~mask) | bitVal
                }
                if idx == 31 { return }
            }
        }
    }

    private static func pv5Block(_ src: [UInt8], _ v: Int, _ mk: [UInt8]) -> [UInt8] {
        let offBox = v * 256
        let con = aesCon[v]
        let orders = aesOrder[v]
        var b = src
        for z in 0..<16 { b[z] ^= mk[(z / 4) * 4 + con[z % 4]] }
        for round in 1...2 {
            var prev = b
            for z in 0..<16 { b[z] = sbox[offBox + Int(prev[orders[z]])] }
            if round == 1 {
                prev = b
                for z in 0..<16 { b[z] = prev[(z / 4) * 4 + con[z % 4]] }
                for col in 0..<4 {
                    let aa = Int(b[col]), cc = Int(b[4 + col]), dd = Int(b[8 + col]), ee = Int(b[12 + col])
                    let t = aa ^ cc ^ dd ^ ee
                    let x1 = aa ^ cc, x2 = cc ^ dd, x3 = dd ^ ee, x4 = ee ^ aa
                    b[col] ^= UInt8((t ^ ((x1 & 128) != 0 ? (x1 << 1) ^ 0x1b : (x1 << 1))) & 255)
                    b[4 + col] ^= UInt8((t ^ ((x2 & 128) != 0 ? (x2 << 1) ^ 0x1b : (x2 << 1))) & 255)
                    b[8 + col] ^= UInt8((t ^ ((x3 & 128) != 0 ? (x3 << 1) ^ 0x1b : (x3 << 1))) & 255)
                    b[12 + col] ^= UInt8((t ^ ((x4 & 128) != 0 ? (x4 << 1) ^ 0x1b : (x4 << 1))) & 255)
                }
            }
            let base = round * 16
            for z in 0..<16 { b[z] ^= mk[base + (z / 4) * 4 + con[z % 4]] }
        }
        for z in 0..<16 { b[z] ^= mk[16 + z] }
        return b
    }

    private static func pv5Cipher(_ raw31: [UInt8], _ v: Int) -> [UInt8] {
        let k16 = Sign.md5(ByteUtils.slice(MedusaV5.key, 0, 16))
        var prev = Sign.md5(ByteUtils.slice(MedusaV5.key, 16, 32))
        let initVal = aesInit[v]
        let offBox = v * 256
        var mk = [UInt8](repeating: 0, count: 48)
        for i in 0..<16 {
            mk[i] = k16[i] ^ UInt8((initVal >> ((i & 3) * 8)) & 255)
        }
        var n = 8
        for i in 4..<12 {
            var p = ByteUtils.slice(mk, i * 4 - 4, i * 4)
            if (i & 3) == 0 {
                p = [
                    UInt8(((initVal >> (n & 24)) & 255) ^ UInt32(sbox[offBox + Int(p[1])])),
                    sbox[offBox + Int(p[2])],
                    sbox[offBox + Int(p[3])],
                    sbox[offBox + Int(p[0])]
                ]
            }
            for j in 0..<4 { mk[i * 4 + j] = p[j] ^ mk[i * 4 + j - 16] }
            n += 2
        }
        var padded = [UInt8](repeating: 0, count: 32)
        for i in 0..<31 { padded[i] = raw31[i] }
        padded[31] = 1
        var out = [UInt8](repeating: 0, count: 32)
        for off in stride(from: 0, to: 32, by: 16) {
            var blk = [UInt8](repeating: 0, count: 16)
            for i in 0..<16 { blk[i] = padded[off + i] ^ prev[i] }
            prev = pv5Block(blk, v, mk)
            for i in 0..<16 { out[off + i] = prev[i] }
        }
        return out
    }

    private static func pv5Medusa(_ proto: [UInt8], ts: UInt32, hr: UInt32, xr: UInt32, q0: Int, f0: Int) -> [UInt8] {
        let hrB = ByteUtils.le32(hr)
        let key = Sign.sm3(ByteUtils.cat(MedusaV5.key, hrB, MedusaV5.key))
        let d = (hr >> 16) & 255
        let seed = ByteUtils.le32(~(((d << 11) | (hr >> 24)) ^ (d >> 5) ^ d))
        var p = Sign.reverse(ByteUtils.cat([UInt8](repeating: 0, count: 8), Sign.xmxor(proto, key)))
        for i in 0..<p.count { p[i] ^= seed[(~i) & 3] }
        let firstB = UInt8(iv2022(MedusaV5.key, 0) & 255)
        let flag = UInt32(0x18000001) | UInt32((q0 & 0x3f) << 14) | UInt32((f0 & 0x3f) << 8)
        var body = ByteUtils.cat([firstB], ByteUtils.le32(xr), ByteUtils.le32(flag), p, [hrB[2], hrB[3]])
        let cipher = pv5Cipher(pv5Extract(body), Int(ts & 3))
        pv5Embed(&body, cipher)
        var hdr = ByteUtils.cat(ByteUtils.le32(ts ^ 5), magic)
        for i in 4..<20 { hdr[i] ^= UInt8((ts >> ((i & 3) * 8)) & 255) }
        return ByteUtils.cat(hdr, [hrB[0], hrB[1], 0, 1, cipher[31]], body)
    }

    private static func validDid(_ did: String) -> String {
        if did.count >= 10, did.count <= 24, did.first != "0", did.allSatisfy({ $0 >= "0" && $0 <= "9" }) {
            return did
        }
        return "1000000000000000"
    }

    static func prepare(
        did rawDid: String,
        iid: String,
        cdid: String,
        vid: String,
        nowMs: Int64
    ) throws -> (url: String, headers: [String: String], body: [UInt8]) {
        let did = validDid(rawDid)
        let xttdt = MedusaV5.cachedSdiToken(did: did, iid: iid, cdid: cdid)
        let payload: [String: Any] = [
            "biz_param": [
                "detail_page_version": 0,
                "device_level": 4,
                "disable_digg_stat": false,
                "need_all_video_definition": true,
                "need_mp4_align": false,
                "use_os_player": false,
                "use_server_dns": false,
                "video_platform": 1024
            ],
            "mixed_video_id_map": ["1004": [vid]]
        ]
        let body = Array(try JSONSerialization.data(withJSONObject: payload))
        let md5b = Sign.md5(body)

        let pairs: [(String, String)] = [
            ("ac", "wifi"), ("channel", "update_64"), ("aid", "8662"), ("app_name", "novelread"),
            ("version_code", "73932"), ("version_name", "7.3.9.32"), ("device_platform", "android"),
            ("os", "android"), ("ssmix", "a"), ("device_type", "25053RT47C"), ("device_brand", "Redmi"),
            ("language", "zh"), ("os_api", "36"), ("os_version", "16"), ("manifest_version_code", "73932"),
            ("resolution", "1280*2772"), ("dpi", "520"), ("update_version_code", "73932"),
            ("host_abi", "arm64-v8a"), ("dragon_device_type", "phone"), ("pv_player", "73932"),
            ("compliance_status", "0"), ("need_personal_recommend", "1"), ("player_so_load", "1"),
            ("is_android_pad_screen", "0"), ("iid", iid), ("device_id", did), ("cdid", cdid)
        ]
        let ts = UInt32(truncatingIfNeeded: nowMs / 1000)
        var baseQ = ""
        for (i, pair) in pairs.enumerated() {
            if i > 0 { baseQ.append("&") }
            baseQ.append(pv5Encode(pair.0))
            baseQ.append("=")
            baseQ.append(pv5Encode(pair.1))
        }
        baseQ.append("&ts=\(ts)")

        var candQ = ""
        var sm3q = [UInt8]()
        var rt = nowMs
        var branch = 0
        for i in 0..<64 {
            rt = nowMs + Int64(i)
            candQ = "\(baseQ)&_rticket=\(rt)"
            sm3q = Sign.sm3(ByteUtils.utf8(candQ))
            let iv = Sign.passportIV(ByteUtils.le32(ts), Sign.passportIV(md5b, Sign.passportIV(sm3q, 0x20230928)))
            branch = Int(iv & 0xf)
            if (branch % 3) != 1 { break }
        }

        let f16 = (branch % 3 == 0)
            ? shaHead(sm3q: sm3q, md5b: md5b, ts: ts, branch: branch)
            : md5Head(sm3q: sm3q, md5b: md5b, ts: ts, branch: branch)
        let d2022 = (iv2022(ByteUtils.slice(f16, 0, 8), 0x20220420) & 0xffffffdb) ^ 0x1000000
        let f13 = ByteUtils.cat(f16, ByteUtils.le32(d2022))

        let rnd = randomInt(0x7fffffff) + 1
        let hr = randomInt(0x7fffffff) + 1
        let xr = randomInt(0x7fffffff) + 1
        let nonce16 = Int(randomInt(0x10000))
        let seq = nextSeq()

        let proto = buildProto(seq: seq, rnd: rnd, did: did, f13: f13, sm3q: sm3q, ts: Int32(bitPattern: ts))
        let med = pv5Medusa(proto, ts: ts, hr: UInt32(bitPattern: hr), xr: UInt32(bitPattern: xr), q0: Int(sm3q[0]), f0: Int(f13[0]))
        let gor = Sign.gorgon(query: candQ, body: md5b, ts: Int64(ts), nonce: nonce16)
        let hel = Sign.heliosFor(ts: Int64(ts), nonce: hr, aid: "8662", license: 646637794)

        var headers: [String: String] = [
            "User-Agent": ua,
            "Accept": "application/json; charset=utf-8,application/x-protobuf",
            "Content-Type": "application/json; charset=UTF-8",
            "x-xs-from-web": "0",
            "x-tt-request-tag": "t=0;n=0",
            "sdk-version": "2",
            "passport-sdk-version": "50561",
            "x-vc-bdturing-sdk-version": "3.7.2.cn",
            "Cookie": "install_id=\(iid)",
            "x-khronos": String(ts),
            "x-ladon": ByteUtils.base64Encode(ByteUtils.be32(ts)),
            "x-argus": ByteUtils.base64Encode(ByteUtils.le32(ts)),
            "x-helios": hel,
            "x-gorgon": gor,
            "x-medusa": ByteUtils.base64Encode(med),
            "x-ss-stub": ByteUtils.hex(md5b).uppercased(),
            "x-ss-req-ticket": String(rt)
        ]
        if !xttdt.isEmpty { headers["x-tt-dt"] = xttdt }
        return (endpoint + "?" + candQ, headers, body)
    }
}
