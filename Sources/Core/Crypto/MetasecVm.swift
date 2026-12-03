import Foundation

final class MetasecVm {
    private let image: [UInt8]
    private var data = [UInt8](repeating: 0, count: 0x7ab70)
    private var ram = [UInt8](repeating: 0, count: 0x200000)
    private var reloc = [Int64: Int64]()
    private var r = [Int64](repeating: 0, count: 32)
    private let base: Int64 = 0xa6d20
    private var pc: Int64 = 0xa6d20
    private var hi: Int64 = 0
    private var heap: Int64 = 0x750000
    private var stopped = false

    init(image: [UInt8]) {
        self.image = image
        let copyLen = image.count - 0x3ec9f0
        if copyLen > 0 {
            data.replaceSubrange(0..<copyLen, with: image[0x3e49f0..<(0x3e49f0 + copyLen)])
        }
        var i = 0x1d60
        while i < 0x65708 {
            let at = Self.rdLE64(image, i)
            let t = Self.rdLE64(image, i + 8)
            let v = Self.rdLE64(image, i + 16)
            let mapped: Int64 = (t == 0x403) ? v : (0x80000000 &+ Int64(bitPattern: (UInt64(bitPattern: t) >> 32) << 8))
            reloc[at] = mapped
            i += 24
        }
    }

    @inline(__always)
    private static func rdLE64(_ b: [UInt8], _ o: Int) -> Int64 {
        let lo = UInt64(ByteUtils.rdLE32(b, o))
        let hi = UInt64(ByteUtils.rdLE32(b, o + 4))
        return Int64(bitPattern: lo | (hi << 32))
    }

    @inline(__always)
    private static func u64(_ v: Int64) -> UInt64 { UInt64(bitPattern: v) }
    @inline(__always)
    private static func i64(_ v: UInt64) -> Int64 { Int64(bitPattern: v) }
    @inline(__always)
    private static func s32(_ v: Int64) -> Int64 { Int64(Int32(truncatingIfNeeded: v)) }
    @inline(__always)
    private static func u32(_ v: Int64) -> UInt32 { UInt32(truncatingIfNeeded: v) }

    @inline(__always)
    private static func rotr32(_ v: Int64, _ n: Int) -> Int64 {
        let x = u32(v)
        let s = UInt32(n & 31)
        let res = s == 0 ? x : ((x >> s) | (x << (32 &- s)))
        return Int64(Int32(bitPattern: res))
    }

    @inline(__always)
    private static func rotr64(_ v: Int64, _ n: Int) -> Int64 {
        let x = u64(v)
        let s = UInt64(n & 63)
        let res = s == 0 ? x : ((x >> s) | (x << (64 &- s)))
        return i64(res)
    }

    @inline(__always)
    private static func shl64(_ v: Int64, _ n: Int) -> Int64 {
        i64(u64(v) << UInt64(n & 63))
    }

    @inline(__always)
    private static func ushr64(_ v: Int64, _ n: Int) -> Int64 {
        i64(u64(v) >> UInt64(n & 63))
    }

    @inline(__always)
    private static func ashr32(_ v: Int64, _ n: Int) -> Int64 {
        Int64(Int32(truncatingIfNeeded: v) >> (n & 31))
    }

    @inline(__always)
    private static func ushr32(_ v: Int64, _ n: Int) -> UInt32 {
        u32(v) >> UInt32(n & 31)
    }

    @inline(__always)
    private static func shl32(_ v: Int64, _ n: Int) -> Int64 {
        Int64(Int32(bitPattern: u32(v) << UInt32(n & 31)))
    }

    @inline(__always)
    private func raw(_ addr: Int64) -> Int64 {
        var p = addr
        if p >= 0x3ec9f0 && p < 0x467560 { return Int64(data[Int(p - 0x3ec9f0)]) }
        if p >= 0x700000 && p < 0x900000 { return Int64(ram[Int(p - 0x700000)]) }
        if p >= 0x3c4ef0 { p -= 0x4000 }
        return (p >= 0 && p < Int64(image.count)) ? Int64(image[Int(p)]) : 0
    }

    private func read(_ p: Int64, _ n: Int) -> Int64 {
        if n == 8, let mapped = reloc[p] { return mapped }
        var v: UInt64 = 0
        for i in 0..<n {
            v |= UInt64(raw(p &+ Int64(i))) << UInt64(i * 8)
        }
        return Self.i64(v)
    }

    private func write(_ addr: Int64, _ v: Int64, _ n: Int) throws {
        var p = addr
        let uv = Self.u64(v)
        for i in 0..<n {
            let q = UInt8((uv >> UInt64(8 * i)) & 0xff)
            if p >= 0x3ec9f0 && p < 0x467560 {
                data[Int(p - 0x3ec9f0)] = q
            } else if p >= 0x700000 && p < 0x900000 {
                ram[Int(p - 0x700000)] = q
            } else {
                throw NSError(domain: "MetasecVm", code: 1, userInfo: [NSLocalizedDescriptionKey: "VM write \(String(p, radix: 16))"])
            }
            p &+= 1
        }
    }

    private func copy(_ dst: Int64, _ src: Int64, _ n: Int64) throws {
        guard n >= 0 && n <= 0x100000 else {
            throw NSError(domain: "MetasecVm", code: 2, userInfo: [NSLocalizedDescriptionKey: "VM copy size"])
        }
        var tmp = [UInt8](repeating: 0, count: Int(n))
        for i in 0..<Int(n) { tmp[i] = UInt8(raw(src &+ Int64(i)) & 0xff) }
        for i in 0..<Int(n) { try write(dst &+ Int64(i), Int64(tmp[i]), 1) }
    }

    private func fill(_ dst: Int64, _ value: Int64, _ n: Int64) throws {
        guard n >= 0 && n <= 0x100000 else {
            throw NSError(domain: "MetasecVm", code: 3, userInfo: [NSLocalizedDescriptionKey: "VM fill size"])
        }
        for i in 0..<Int(n) { try write(dst &+ Int64(i), value, 1) }
    }

    private func alloc(_ n: Int) throws -> Int64 {
        let p = heap
        heap &+= Int64(n)
        guard heap < 0x870000 else {
            throw NSError(domain: "MetasecVm", code: 4, userInfo: [NSLocalizedDescriptionKey: "VM heap limit"])
        }
        return p
    }

    private func writeStr(_ dst: Int64, _ bytes: [UInt8]) throws {
        let p = try alloc((bytes.count + 64) & ~63)
        try write(dst, 0x3c8288, 8)
        try write(dst + 8, Int64(bytes.count + 1), 4)
        try write(dst + 12, Int64(bytes.count), 4)
        try write(dst + 16, p, 8)
        for i in 0..<bytes.count { try write(p + Int64(i), Int64(bytes[i]), 1) }
        try write(p + Int64(bytes.count), 0, 1)
    }

    private func run(until: Int64, limit: Int) throws {
        for _ in 0..<limit {
            if pc == until || (until == 0x900000 && stopped) { return }
            guard pc >= 0xa6d20 && pc < 0xf1290 else {
                throw NSError(domain: "MetasecVm", code: 5, userInfo: [NSLocalizedDescriptionKey: "VM PC \(String(pc, radix: 16))"])
            }
            let instr = UInt32(truncatingIfNeeded: read(pc, 4))
            try step(instr)
            r[0] = 0
        }
        throw NSError(domain: "MetasecVm", code: 6, userInfo: [NSLocalizedDescriptionKey: "VM instruction limit at \(String(pc, radix: 16))"])
    }

    private func step(_ x: UInt32) throws {
        let op = Int(x & 63)
        var next = pc &+ 4
        let a = Int((x >> 12) & 31)
        let b = Int((x >> 17) & 31)
        let c = Int((x >> 22) & 31)
        let d = Int(x >> 27)

        switch op {
        case 4:
            switch Int((x >> 6) & 63) {
            case 11:
                let mask = Self.shl64(1, b + 1) &- 1
                r[d] = Self.ushr64(r[c], a) & mask
            case 22:
                if c == 31 {
                    r[d] = Self.s32(r[a])
                } else {
                    let mask: UInt32 = (1 &<< UInt32(c + 1)) &- 1
                    r[d] = Int64(Int32(bitPattern: Self.ushr32(r[a], b) & mask))
                }
            case 34:
                if a == 2 {
                    let rev = Self.u32(r[b]).byteSwapped
                    let rot = (rev << 16) | (rev >> 16)
                    r[d] = Int64(Int32(bitPattern: rot))
                } else if a == 16 {
                    r[d] = Int64(Int8(truncatingIfNeeded: r[c]))
                } else if a == 24 {
                    r[d] = Int64(Int16(truncatingIfNeeded: r[d]))
                } else {
                    try fail(x)
                }
            default:
                try fail(x)
            }

        case 17:
            let fn = Int((x >> 6) & 63)
            switch fn {
            case 0: r[a] = Self.ashr32(r[b], d)
            case 3: r[b] = Self.shl32(r[d], c)
            case 7:
                if (d & 1) != 0 {
                    r[(d & 30) | (a & 1)] = Self.rotr32(r[b], c)
                } else {
                    r[b] = Int64(Self.ushr32(r[a], (d & 30) | (c & 1)))
                }
            case 10: r[a] = r[c] & r[d]
            case 12: r[c] = Self.shl64(r[d], a + 32)
            case 13: break
            case 14: r[b] = r[a] &+ r[c]
            case 16: r[a] = r[b] &- r[d]
            case 18:
                if (a & 1) != 0 {
                    r[d] = Self.rotr32(r[(a & 30) | (b & 1)], Int(Self.u32(r[c]) & 31))
                } else {
                    r[c] = Int64(Self.ushr32(r[(a & 30) | (d & 1)], Int(Int32(truncatingIfNeeded: r[b]))))
                }
            case 23: r[a] = Self.shl64(r[b], c)
            case 29: r[d] = r[a] ^ r[b]
            case 30, 50:
                if fn == 50 { r[b] = next }
                let target = r[c]
                if target == 0x2abe04 { try callback(r[5]) }
                else if target == 0x900000 { stopped = true }
                else { next = target }
            case 32: if r[b] != 0 { r[d] = r[c] }
            case 33:
                if (d & 1) != 0 { r[a] = Self.rotr64(r[c], b) }
                else { r[a] = Self.ushr64(r[(d & 30) | (c & 1)], b) }
            case 34: r[a] = Self.shl32(r[d], Int(Self.u32(r[c]) & 31))
            case 38:
                if (d & 1) != 0 { r[(d & 30) | (b & 1)] = Self.rotr64(r[c], a + 32) }
                else { r[a] = Self.ushr64(r[c], b + 32) }
            case 43: r[a] = r[c] < r[d] ? 1 : 0
            case 44: r[a] = r[d] | r[c]
            case 45:
                if (a & 1) != 0 { try fail(x) }
                r[d] = Self.ushr64(r[(a & 30) | (b & 1)], Int(Int32(truncatingIfNeeded: r[c])))
            case 46: r[c] = Self.s32(r[b] &- r[a])
            case 48: r[c] = ~(r[d] | r[a])
            case 51: r[a] = Self.s32(r[d] &+ r[c])
            case 52: r[b] = hi
            case 54: r[b] = Self.u64(r[a]) < Self.u64(r[d]) ? 1 : 0
            case 57:
                let prod = UInt64(Self.u32(r[a])) &* UInt64(Self.u32(r[c]))
                hi = Int64(bitPattern: prod >> 32)
            case 58: r[c] = Self.shl64(r[b], Int(Int32(truncatingIfNeeded: r[a])))
            default:
                try fail(x)
            }

        case 13:
            let imm = ((x >> 1) & 0x1f00000) | ((x >> 1) & 0x3e0) | ((x >> 6) & 0x2000000) | ((x >> 6) & 0x7c00) | ((x >> 11) & 0xf8000) | ((x >> 11) & 31)
            next = base &+ Int64(imm) &* 4

        case 20:
            let i = Int(((x >> 27) & 16) | ((x >> 12) & 15))
            let j = Int((x >> 7) & 31)
            let off = Int16(truncatingIfNeeded: ((x >> 16) & 0x3e0) | ((x >> 6) & 0x7c00) | ((x << 9) & 0x8000) | ((x >> 26) & 31))
            if r[j] != r[i] { next = pc &+ 4 &+ Int64(off) &* 4 }

        case 29:
            let i = Int(((x >> 27) & 16) | ((x >> 7) & 15))
            let off = Int16(truncatingIfNeeded: ((x >> 21) & 0x3e0) | ((x >> 11) & 0x7c00) | ((x >> 1) & 0x8000) | ((x >> 11) & 31))
            if r[i] <= 0 { next = pc &+ 4 &+ Int64(off) &* 4 }

        case 43:
            let i = Int(((x >> 27) & 16) | ((x >> 7) & 15))
            let off = Int16(truncatingIfNeeded: ((x >> 16) & 0x7c00) | ((x >> 6) & 0x8000) | ((x >> 11) & 1023))
            if r[i] > 0 { next = pc &+ 4 &+ Int64(off) &* 4 }

        case 45:
            let i = Int(((x >> 27) & 16) | ((x >> 22) & 15))
            let j = Int(((x >> 17) & 16) | ((x >> 7) & 15))
            let off = Int16(truncatingIfNeeded: ((x >> 21) & 0x3e0) | ((x >> 1) & 0x7c00) | ((x << 9) & 0x8000) | ((x >> 16) & 31))
            if r[i] == r[j] { next = pc &+ 4 &+ Int64(off) &* 4 }

        case 6:
            let dst = Int(((x >> 7) & 16) | ((x >> 17) & 15))
            let src = Int(((x >> 27) & 16) | ((x >> 12) & 15))
            let p1: UInt32 = (x >> 16) & 0x7fe0
            let p2: UInt32 = (x >> 1) & 0x8000
            let p3: UInt32 = (x >> 6) & 31
            let imm = Int64(p1 | p2 | p3)
            r[dst] = r[src] ^ imm

        case 15:
            let src = Int(((x >> 27) & 16) | ((x >> 22) & 15))
            let p1: UInt32 = (x >> 16) & 0x7c00
            let p2: UInt32 = (x >> 1) & 0x8000
            let p3: UInt32 = (x >> 6) & 1023
            let imm = Int64(Int16(truncatingIfNeeded: p1 | p2 | p3))
            r[b] = r[src] &+ imm

        case 33:
            let dst = Int(((x >> 12) & 16) | ((x >> 22) & 15))
            let src = Int(((x >> 27) & 16) | ((x >> 17) & 15))
            let p1: UInt32 = (x >> 1) & 0x3e0
            let p2: UInt32 = (x >> 16) & 0x7c00
            let p3: UInt32 = (x >> 6) & 0x8000
            let p4: UInt32 = (x >> 11) & 31
            let imm = Int64(Int16(truncatingIfNeeded: p1 | p2 | p3 | p4))
            r[dst] = Self.u64(r[src]) < Self.u64(imm) ? 1 : 0

        case 48:
            let p1: UInt32 = (x >> 1) & 0x7fe0
            let p2: UInt32 = (x >> 6) & 0x8000
            let p3: UInt32 = (x >> 16) & 31
            let imm = Int64(p1 | p2 | p3)
            r[c] = r[d] | imm

        case 52:
            let dst = Int(((x >> 7) & 16) | ((x >> 22) & 15))
            let p1: UInt32 = (x >> 21) & 0x3e0
            let p2: UInt32 = (x << 4) & 0x7c00
            let p3: UInt32 = (x >> 6) & 0x8000
            let p4: UInt32 = (x >> 16) & 31
            let imm = Int64(Int16(truncatingIfNeeded: p1 | p2 | p3 | p4))
            r[dst] = imm << 16

        case 53:
            let dst = Int(((x >> 7) & 16) | ((x >> 22) & 15))
            let src = Int(((x >> 27) & 16) | ((x >> 12) & 15))
            let p1: UInt32 = (x >> 21) & 0x3e0
            let p2: UInt32 = (x << 4) & 0x7c00
            let p3: UInt32 = (x >> 6) & 0x8000
            let p4: UInt32 = (x >> 16) & 31
            let imm = Int64(p1 | p2 | p3 | p4)
            r[dst] = r[src] & imm

        case 55:
            let dst = Int(((x >> 7) & 16) | ((x >> 27) & 15))
            let src = Int(((x >> 27) & 16) | ((x >> 12) & 15))
            let imm = Int64(Int16(truncatingIfNeeded: ((x >> 6) & 0x7c1f) | ((x >> 16) & 0x3e0) | ((x >> 11) & 0x8000)))
            r[dst] = r[src] < imm ? 1 : 0

        case 59:
            let dst = Int(((x >> 12) & 16) | ((x >> 7) & 15))
            let src = Int(((x >> 27) & 16) | ((x >> 17) & 15))
            let imm = Int64(Int16(truncatingIfNeeded: ((x >> 6) & 0x3e0) | ((x >> 16) & 0x7c00) | ((x << 9) & 0x8000) | ((x >> 21) & 31)))
            r[dst] = Self.s32(r[src]) &+ imm

        default:
            try transfer(x)
        }
        pc = next
    }

    private func transfer(_ x: UInt32) throws {
        let op = Int(x & 63)
        let dst = Int(((x >> 17) & 16) | ((x >> 27) & 15))
        let addr = r[Int(((x >> 27) & 16) | ((x >> 22) & 15))]
        switch op {
        case 1:
            let d = Int(((x >> 7) & 16) | ((x >> 17) & 15))
            let baseReg = Int(((x >> 27) & 16) | ((x >> 12) & 15))
            let off = Int64(Int16(truncatingIfNeeded: ((x >> 16) & 0x7c00) | ((x >> 1) & 0x3e0) | ((x >> 1) & 0x8000) | ((x >> 21) & 31)))
            r[d] = Self.s32(read(r[baseReg] &+ off, 4))
        case 16:
            let off = Int64(Int16(truncatingIfNeeded: ((x >> 1) & 0x7fe0) | ((x >> 11) & 0x8000) | ((x >> 16) & 31)))
            try write(addr &+ off, r[dst], 1)
        case 22:
            let baseReg = Int(((x >> 27) & 16) | ((x >> 17) & 15))
            let valReg = Int(((x >> 12) & 16) | ((x >> 27) & 15))
            let off = Int64(Int16(truncatingIfNeeded: ((x >> 16) & 0x3e0) | ((x << 4) & 0x7c00) | ((x >> 11) & 0x8000) | ((x >> 11) & 31)))
            try write(r[baseReg] &+ off, r[valReg], 4)
        case 24:
            let off = Int64(Int16(truncatingIfNeeded: ((x >> 11) & 0x3e0) | ((x >> 1) & 0x7c00) | ((x >> 11) & 0x8000) | ((x >> 6) & 31)))
            r[dst] = read(addr &+ off, 8)
        case 26:
            let off = Int64(Int16(truncatingIfNeeded: ((x >> 6) & 0x3e0) | ((x << 4) & 0x7c00) | ((x >> 11) & 0x8000) | ((x >> 16) & 31)))
            try write(addr &+ off, r[dst], 8)
        case 31:
            let d = Int(((x >> 2) & 16) | ((x >> 12) & 15))
            let baseReg = Int(((x >> 27) & 16) | ((x >> 7) & 15))
            let off = Int64(Int16(truncatingIfNeeded: ((x << 4) & 0x8000) | ((x >> 16) & 0x7fff)))
            r[d] = read(r[baseReg] &+ off, 2)
        case 40:
            let d = Int(((x >> 17) & 16) | ((x >> 12) & 15))
            let off = Int64(Int16(truncatingIfNeeded: ((x >> 21) & 0x3e0) | ((x << 4) & 0xfc00) | ((x >> 16) & 31)))
            r[d] = read(addr &+ off, 1)
        case 61:
            let off = Int64(Int16(truncatingIfNeeded: ((x >> 6) & 0x3e0) | ((x << 4) & 0x7c00) | ((x >> 11) & 0x8000) | ((x >> 16) & 31)))
            r[dst] = Int64(Int8(truncatingIfNeeded: read(addr &+ off, 1)))
        default:
            try unaligned(x)
        }
    }

    private func unaligned(_ x: UInt32) throws {
        let op = Int(x & 63)
        let a: Int64
        let dst: Int
        let n: Int
        var load = true
        var left = false

        switch op {
        case 19:
            let baseReg = Int(((x >> 27) & 16) | ((x >> 7) & 15))
            a = r[baseReg] &+ Int64(Int16(truncatingIfNeeded: ((x << 4) & 0x8000) | ((x >> 16) & 0x7fff)))
            dst = Int(((x >> 2) & 16) | ((x >> 12) & 15))
            n = 8; load = false
        case 28:
            let baseReg = Int(((x >> 27) & 16) | ((x >> 17) & 15))
            a = r[baseReg] &+ Int64(Int16(truncatingIfNeeded: ((x >> 6) & 0x3e0) | ((x >> 11) & 0x7c00) | ((x << 9) & 0x8000) | ((x >> 26) & 31)))
            dst = Int(((x >> 12) & 16) | ((x >> 7) & 15))
            n = 8; left = true
        case 47:
            let baseReg = Int(((x >> 27) & 16) | ((x >> 12) & 15))
            a = r[baseReg] &+ Int64(Int16(truncatingIfNeeded: ((x >> 1) & 0x3e0) | ((x >> 6) & 0x8000) | ((x >> 16) & 0x7c00) | ((x >> 16) & 31)))
            dst = Int(((x >> 7) & 16) | ((x >> 22) & 15))
            n = 4; left = true
        case 49:
            let baseReg = Int(((x >> 27) & 16) | ((x >> 22) & 15))
            a = r[baseReg] &+ Int64(Int16(truncatingIfNeeded: ((x >> 21) & 0x3e0) | ((x << 4) & 0xfc00) | ((x >> 16) & 31)))
            dst = Int(((x >> 17) & 16) | ((x >> 12) & 15))
            n = 8
        case 62:
            a = r[Int(x >> 27)] &+ Int64(Int16(truncatingIfNeeded: ((x << 4) & 0xfc00) | ((x >> 16) & 1023)))
            dst = Int(((x >> 22) & 16) | ((x >> 12) & 15))
            n = 8; load = false; left = true
        case 63:
            a = r[Int(x >> 27)] &+ Int64(Int16(truncatingIfNeeded: ((x >> 11) & 0x3e0) | ((x >> 1) & 0x7c00) | ((x >> 6) & 0x8000) | ((x >> 6) & 31)))
            dst = Int((x >> 22) & 31)
            n = 4
        default:
            try fail(x)
            return
        }

        let s = Int(a & Int64(n - 1)) * 8
        let bits = n * 8
        let at = a & Int64(-n)
        let v = read(at, n)
        let result: Int64
        if load {
            if left {
                let mask: Int64 = (n == 4) ? 0xffffff : 0xffffffffffffff
                result = (r[dst] & Self.ushr64(mask, s)) | Self.shl64(v, bits - 8 - s)
            } else {
                let mask: Int64 = (s == 0) ? 0 : Self.shl64(-1, bits - s)
                result = (r[dst] & mask) | Self.ushr64(v, s)
            }
            r[dst] = (n == 4) ? Self.s32(result) : result
        } else {
            if left {
                result = (v & Self.shl64(-256, s)) | Self.ushr64(r[dst], bits - 8 - s)
            } else {
                let mask = Self.shl64(1, s) &- 1
                result = (v & mask) | Self.shl64(r[dst], s)
            }
            try write(at, result, n)
        }
    }

    private func callback(_ at: Int64) throws {
        let fn = read(at, 8)
        let a = read(at + 8, 8)
        let b = read(at + 16, 8)
        let c = read(at + 24, 8)
        if fn == 0x17d5a4 {
            for i in 0..<300 {
                let v = raw(c + Int64(i))
                if v == 0 { return }
                try write(b + Int64(i), raw(a + Int64(i)) ^ v, 1)
            }
            throw NSError(domain: "MetasecVm", code: 7, userInfo: [NSLocalizedDescriptionKey: "VM literal limit"])
        } else if fn == 0x223fdc || fn == 0x22438c || fn == 0x22441c {
            try write(at + 8, 0, 4)
        } else if fn == 0x26f52c {
            // no-op
        } else if fn == 0x26f2e8 {
            let n = read(at + 20, 4)
            guard n >= 0 && n <= 256 else {
                throw NSError(domain: "MetasecVm", code: 8, userInfo: [NSLocalizedDescriptionKey: "VM buffer limit"])
            }
            let bytes = [UInt8](repeating: UInt8(truncatingIfNeeded: b), count: Int(n))
            try writeStr(a, bytes)
        } else if fn == 0x298054 {
            try write(a, 0, 8)
            try write(a + 8, 0, 8)
        } else if fn == 0x3a0840 {
            try copy(a, b, c)
            try write(at + 32, a, 8)
        } else if fn == 0x80000b00 {
            try fill(a, b, c)
        } else if fn == 0x80000e00 || fn == 0x80001600 {
            try copy(a, b, c)
        } else if fn == 0x80007000 {
            guard read(at + 32, 8) >= c else {
                throw NSError(domain: "MetasecVm", code: 9, userInfo: [NSLocalizedDescriptionKey: "VM buffer capacity"])
            }
            try fill(a, b, c)
            try write(at + 40, a, 8)
        } else {
            throw NSError(domain: "MetasecVm", code: 10, userInfo: [NSLocalizedDescriptionKey: "VM callback \(String(fn, radix: 16))"])
        }
    }

    private func fail(_ x: UInt32) throws {
        throw NSError(domain: "MetasecVm", code: 11, userInfo: [NSLocalizedDescriptionKey: "VM opcode \(String(x, radix: 16)) at \(String(pc, radix: 16))"])
    }

    func digest(q: [UInt8], m: [UInt8], ts: Int64) throws -> [UInt8] {
        guard q.count == 32 && m.count == 16 else {
            throw NSError(domain: "MetasecVm", code: 12, userInfo: [NSLocalizedDescriptionKey: "Digest input size"])
        }
        let input = ByteUtils.cat(q, m, ByteUtils.le32(ts))
        let index = Int(Sign.passportIV(input, 0x20230928) & 15)
        guard index == 12 || index % 3 == 2 else {
            throw NSError(domain: "MetasecVm", code: 13, userInfo: [NSLocalizedDescriptionKey: "Unsupported digest branch \(index)"])
        }
        let args: [Int64] = [0x730000, 0x740000, Int64(index), ts, 0x2abe04]
        for (i, arg) in args.enumerated() { try write(0x710000 + Int64(i * 8), arg, 8) }
        try writeStr(0x740000, input)
        r[4] = 0x710000; r[5] = 0x3d6830; r[6] = 0x3d6ac0; r[7] = 0x2abe04; r[29] = 0x720000; r[31] = 0x900000
        try run(until: 0xecc40, limit: 200000)

        var out = [UInt8](repeating: 0, count: 20)
        let p = read(0x730010, 8)
        for i in 0..<16 { out[i] = UInt8(raw(p &+ Int64(i)) & 0xff) }
        var check: UInt32 = 0x20220420
        for i in 0..<12 {
            let v = UInt32(out[i])
            if (i & 1) != 0 {
                check = (check >> 5) ^ check ^ ~(v | (check << 11))
            } else {
                check = (check >> 3) ^ check ^ v ^ (check << 7)
            }
        }
        ByteUtils.wrLE32(&out, 16, ((check | 4) ^ 0x1000000) | 0x20)
        return out
    }
}
