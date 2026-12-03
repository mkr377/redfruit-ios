import Foundation

enum Sm3 {
    private static let iv: [UInt32] = [
        0x7380166f, 0x4914b2b9, 0x172442d7, 0xda8a0600,
        0xa96f30bc, 0x163138aa, 0xe38dee4d, 0xb0fb0e4e
    ]

    @inline(__always)
    private static func rol32(_ x: UInt32, _ n: Int) -> UInt32 {
        let s = UInt32(n & 31)
        return (x << s) | (x >> ((32 &- s) & 31))
    }

    @inline(__always)
    private static func p0(_ x: UInt32) -> UInt32 {
        x ^ rol32(x, 9) ^ rol32(x, 17)
    }

    @inline(__always)
    private static func p1(_ x: UInt32) -> UInt32 {
        x ^ rol32(x, 15) ^ rol32(x, 23)
    }

    static func hash(_ data: [UInt8]) -> [UInt8] {
        let bitLength = UInt64(data.count) * 8
        let padLen = (data.count + 1) % 64
        let zeros = padLen <= 56 ? 56 - padLen : 120 - padLen
        var padded = [UInt8](repeating: 0, count: data.count + 1 + zeros + 8)
        if !data.isEmpty {
            padded.replaceSubrange(0..<data.count, with: data)
        }
        padded[data.count] = 0x80
        let at = padded.count - 8
        for i in 0..<8 {
            padded[at + i] = UInt8((bitLength >> (56 - i * 8)) & 0xff)
        }

        var v = iv
        var w = [UInt32](repeating: 0, count: 68)
        var wp = [UInt32](repeating: 0, count: 64)
        var off = 0
        while off < padded.count {
            for j in 0..<16 { w[j] = ByteUtils.rdBE32(padded, off + j * 4) }
            for j in 16..<68 {
                w[j] = p1(w[j - 16] ^ w[j - 9] ^ rol32(w[j - 3], 15))
                    ^ rol32(w[j - 13], 7) ^ w[j - 6]
            }
            for j in 0..<64 { wp[j] = w[j] ^ w[j + 4] }

            var a = v[0], b = v[1], c = v[2], d = v[3]
            var e = v[4], f = v[5], g = v[6], h = v[7]

            for j in 0..<64 {
                let t: UInt32 = j < 16 ? 0x79cc4519 : 0x7a879d8a
                let ff: UInt32 = j < 16 ? (a ^ b ^ c) : ((a & b) | (a & c) | (b & c))
                let gg: UInt32 = j < 16 ? (e ^ f ^ g) : ((e & f) | (~e & g))
                let ss1 = rol32(rol32(a, 12) &+ e &+ rol32(t, j), 7)
                let ss2 = ss1 ^ rol32(a, 12)
                let tt1 = ff &+ d &+ ss2 &+ wp[j]
                let tt2 = gg &+ h &+ ss1 &+ w[j]
                d = c
                c = rol32(b, 9)
                b = a
                a = tt1
                h = g
                g = rol32(f, 19)
                f = e
                e = p0(tt2)
            }
            v[0] ^= a; v[1] ^= b; v[2] ^= c; v[3] ^= d
            v[4] ^= e; v[5] ^= f; v[6] ^= g; v[7] ^= h
            off += 64
        }

        var out = [UInt8](repeating: 0, count: 32)
        for k in 0..<8 {
            ByteUtils.wrBE32(&out, k * 4, v[k])
        }
        return out
    }
}
