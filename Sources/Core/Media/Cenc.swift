import Foundation

enum Cenc {
    static let maxMoovBytes = 4 * 1024 * 1024
    static let maxSamples = 100_000
    static let maxMediaBytes: Int64 = 256 * 1024 * 1024

    struct Box {
        let start: Int
        let header: Int
        let end: Int
        let type: String
        var payload: Int { start + header }
        var size: Int { end - start }
    }

    struct Sample {
        let offset: Int64
        let size: Int
        let iv: [UInt8]
    }

    struct Index {
        let prefix: [UInt8]
        let samples: [Sample]
    }

    static func readBox(_ data: [UInt8], at offset: Int, limit: Int) throws -> Box {
        guard offset + 8 <= limit else {
            throw NSError(domain: "Cenc", code: 1, userInfo: [NSLocalizedDescriptionKey: "MP4 box 头部截断"])
        }
        let rawSize = UInt64(ByteUtils.rdBE32(data, offset))
        let type = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
        var header = 8
        var size: UInt64
        if rawSize == 1 {
            guard offset + 16 <= limit else {
                throw NSError(domain: "Cenc", code: 2, userInfo: [NSLocalizedDescriptionKey: "MP4 largesize 截断"])
            }
            header = 16
            size = ByteUtils.rdBE64(data, offset + 8)
        } else if rawSize == 0 {
            size = UInt64(limit - offset)
        } else {
            size = rawSize
        }
        guard size >= UInt64(header), UInt64(offset) + size <= UInt64(limit) else {
            throw NSError(domain: "Cenc", code: 3, userInfo: [NSLocalizedDescriptionKey: "MP4 box 越界: \(type)"])
        }
        return Box(start: offset, header: header, end: offset + Int(size), type: type)
    }

    static func children(_ data: [UInt8], start: Int, end: Int) throws -> [Box] {
        var out = [Box]()
        var pos = start
        while pos + 8 <= end {
            let b = try readBox(data, at: pos, limit: end)
            out.append(b)
            pos = b.end
        }
        return out
    }

    static func findChild(_ data: [UInt8], start: Int, end: Int, type: String) throws -> Box? {
        var pos = start
        while pos + 8 <= end {
            let b = try readBox(data, at: pos, limit: end)
            if b.type == type { return b }
            pos = b.end
        }
        return nil
    }

    static func findMoovEnd(_ data: [UInt8], total: Int64) throws -> Int {
        var pos = 0
        while pos + 8 <= data.count {
            let rawSize = UInt64(ByteUtils.rdBE32(data, pos))
            let type = String(decoding: data[(pos + 4)..<(pos + 8)], as: UTF8.self)
            let size: UInt64
            if rawSize == 1 {
                guard pos + 16 <= data.count else { return -1 }
                size = ByteUtils.rdBE64(data, pos + 8)
            } else if rawSize == 0 {
                size = total > 0 ? UInt64(total) - UInt64(pos) : UInt64(data.count - pos)
            } else {
                size = rawSize
            }
            if type == "moov" {
                guard size <= UInt64(maxMoovBytes) else {
                    throw NSError(domain: "Cenc", code: 4, userInfo: [NSLocalizedDescriptionKey: "moov 超过 4 MiB 上限"])
                }
                if UInt64(pos) + size > UInt64(data.count) { return -1 }
                return pos + Int(size)
            }
            if type == "mdat" {
                throw NSError(domain: "Cenc", code: 5, userInfo: [NSLocalizedDescriptionKey: "不支持 mdat 在前的 MP4"])
            }
            if size < 8 || UInt64(pos) + size > UInt64(data.count) { return -1 }
            pos += Int(size)
        }
        return -1
    }

    static func buildIndex(prefixBytes: [UInt8]) throws -> Index {
        var patched = prefixBytes
        guard let moov = try findChild(patched, start: 0, end: patched.count, type: "moov") else {
            throw NSError(domain: "Cenc", code: 6, userInfo: [NSLocalizedDescriptionKey: "缺少 moov"])
        }
        var allSamples = [Sample]()
        var foundEncryptedTrack = false

        for trak in try children(patched, start: moov.payload, end: moov.end) where trak.type == "trak" {
            guard let mdia = try findChild(patched, start: trak.payload, end: trak.end, type: "mdia"),
                  let minf = try findChild(patched, start: mdia.payload, end: mdia.end, type: "minf"),
                  let stbl = try findChild(patched, start: minf.payload, end: minf.end, type: "stbl"),
                  let senc = try findChild(patched, start: stbl.payload, end: stbl.end, type: "senc") else { continue }

            foundEncryptedTrack = true
            let trackSamples = try parseSampleTable(patched, stbl: stbl, senc: senc)
            allSamples.append(contentsOf: trackSamples)
            if let stsd = try findChild(patched, start: stbl.payload, end: stbl.end, type: "stsd") {
                try patchSampleEntries(&patched, stsd: stsd)
            }
        }
        guard foundEncryptedTrack else {
            throw NSError(domain: "Cenc", code: 7, userInfo: [NSLocalizedDescriptionKey: "未找到加密轨道 senc"])
        }
        allSamples.sort { $0.offset < $1.offset }
        for i in 1..<allSamples.count {
            let prev = allSamples[i - 1]
            let cur = allSamples[i]
            guard cur.offset >= prev.offset + Int64(prev.size) else {
                throw NSError(domain: "Cenc", code: 8, userInfo: [NSLocalizedDescriptionKey: "加密样本区间重叠"])
            }
        }
        return Index(prefix: patched, samples: allSamples)
    }

    private static func parseSampleTable(_ data: [UInt8], stbl: Box, senc: Box) throws -> [Sample] {
        // Chunk offsets (stco or co64)
        var chunkOffsets = [Int64]()
        if let stco = try findChild(data, start: stbl.payload, end: stbl.end, type: "stco") {
            let count = Int(ByteUtils.rdBE32(data, stco.payload + 4))
            guard count <= maxSamples, stco.payload + 8 + count * 4 <= stco.end else {
                throw NSError(domain: "Cenc", code: 9, userInfo: [NSLocalizedDescriptionKey: "stco 无效"])
            }
            chunkOffsets.reserveCapacity(count)
            for i in 0..<count {
                let off = Int64(ByteUtils.rdBE32(data, stco.payload + 8 + i * 4))
                guard off <= maxMediaBytes else { throw NSError(domain: "Cenc", code: 10, userInfo: [NSLocalizedDescriptionKey: "chunk 偏移超限"]) }
                chunkOffsets.append(off)
            }
        } else if let co64 = try findChild(data, start: stbl.payload, end: stbl.end, type: "co64") {
            let count = Int(ByteUtils.rdBE32(data, co64.payload + 4))
            guard count <= maxSamples, co64.payload + 8 + count * 8 <= co64.end else {
                throw NSError(domain: "Cenc", code: 11, userInfo: [NSLocalizedDescriptionKey: "co64 无效"])
            }
            chunkOffsets.reserveCapacity(count)
            for i in 0..<count {
                let off = Int64(ByteUtils.rdBE64(data, co64.payload + 8 + i * 8))
                guard off <= maxMediaBytes else { throw NSError(domain: "Cenc", code: 12, userInfo: [NSLocalizedDescriptionKey: "co64 偏移超限"]) }
                chunkOffsets.append(off)
            }
        } else {
            throw NSError(domain: "Cenc", code: 13, userInfo: [NSLocalizedDescriptionKey: "缺少 stco/co64"])
        }

        // Sample sizes (stsz)
        guard let stsz = try findChild(data, start: stbl.payload, end: stbl.end, type: "stsz") else {
            throw NSError(domain: "Cenc", code: 14, userInfo: [NSLocalizedDescriptionKey: "缺少 stsz"])
        }
        let constSize = Int(ByteUtils.rdBE32(data, stsz.payload + 4))
        let sampleCount = Int(ByteUtils.rdBE32(data, stsz.payload + 8))
        guard sampleCount >= 1 && sampleCount <= maxSamples else {
            throw NSError(domain: "Cenc", code: 15, userInfo: [NSLocalizedDescriptionKey: "stsz 样本数无效"])
        }
        var sizes = [Int](repeating: constSize, count: sampleCount)
        if constSize == 0 {
            guard stsz.payload + 12 + sampleCount * 4 <= stsz.end else {
                throw NSError(domain: "Cenc", code: 16, userInfo: [NSLocalizedDescriptionKey: "stsz 截断"])
            }
            for i in 0..<sampleCount { sizes[i] = Int(ByteUtils.rdBE32(data, stsz.payload + 12 + i * 4)) }
        }

        // Sample to chunk (stsc)
        guard let stsc = try findChild(data, start: stbl.payload, end: stbl.end, type: "stsc") else {
            throw NSError(domain: "Cenc", code: 17, userInfo: [NSLocalizedDescriptionKey: "缺少 stsc"])
        }
        let entryCount = Int(ByteUtils.rdBE32(data, stsc.payload + 4))
        var stscEntries = [(firstChunk: Int, spc: Int)]()
        for i in 0..<entryCount {
            let base = stsc.payload + 8 + i * 12
            let fc = Int(ByteUtils.rdBE32(data, base))
            let spc = Int(ByteUtils.rdBE32(data, base + 4))
            stscEntries.append((fc, spc))
        }

        // Parse senc
        let flags = ByteUtils.rdBE32(data, senc.payload) & 0xFFFFFF
        guard flags == 0 else {
            throw NSError(domain: "Cenc", code: 18, userInfo: [NSLocalizedDescriptionKey: "单文件 CENC 不支持 subsample"])
        }
        let sencCount = Int(ByteUtils.rdBE32(data, senc.payload + 4))
        guard sencCount == sampleCount else {
            throw NSError(domain: "Cenc", code: 19, userInfo: [NSLocalizedDescriptionKey: "senc 与 stsz 数量不匹配"])
        }
        let rem = senc.end - (senc.payload + 8)
        let ivSize = (rem == sencCount * 16) ? 16 : 8
        guard rem == sencCount * ivSize else {
            throw NSError(domain: "Cenc", code: 20, userInfo: [NSLocalizedDescriptionKey: "senc 长度不匹配"])
        }

        var samples = [Sample]()
        samples.reserveCapacity(sampleCount)
        var sIdx = 0
        for e in 0..<stscEntries.count {
            let startChunk = stscEntries[e].firstChunk - 1
            let endChunk = (e + 1 < stscEntries.count) ? (stscEntries[e + 1].firstChunk - 1) : chunkOffsets.count
            let spc = stscEntries[e].spc
            for c in startChunk..<min(endChunk, chunkOffsets.count) {
                var off = chunkOffsets[c]
                for _ in 0..<spc {
                    guard sIdx < sampleCount else { break }
                    let sz = sizes[sIdx]
                    let ivStart = senc.payload + 8 + sIdx * ivSize
                    let iv = Array(data[ivStart..<(ivStart + ivSize)])
                    samples.append(Sample(offset: off, size: sz, iv: iv))
                    off += Int64(sz)
                    sIdx += 1
                }
            }
        }
        guard samples.count == sampleCount else {
            throw NSError(domain: "Cenc", code: 21, userInfo: [NSLocalizedDescriptionKey: "展开样本数与 stsz 不一致"])
        }
        return samples
    }

    static func patchSampleEntries(_ data: inout [UInt8], stsd: Box) throws {
        guard stsd.payload + 8 <= stsd.end else { return }
        let entryCount = Int(ByteUtils.rdBE32(data, stsd.payload + 4))
        var pos = stsd.payload + 8
        for _ in 0..<entryCount {
            guard pos + 8 <= stsd.end else { break }
            let entry = try readBox(data, at: pos, limit: stsd.end)
            if entry.type == "encv" || entry.type == "enca" {
                let childStart = entry.payload + (entry.type == "encv" ? 78 : 28)
                if childStart < entry.end,
                   let sinf = try findChild(data, start: childStart, end: entry.end, type: "sinf"),
                   let frma = try findChild(data, start: sinf.payload, end: sinf.end, type: "frma"),
                   frma.payload + 4 <= frma.end {
                    var orig = String(decoding: data[frma.payload..<(frma.payload + 4)], as: UTF8.self)
                    let valid = entry.type == "encv"
                        ? (orig == "avc1" || orig == "hvc1" || orig == "hev1")
                        : (orig == "mp4a")
                    guard valid else {
                        throw NSError(domain: "Cenc", code: 22, userInfo: [NSLocalizedDescriptionKey: "不支持的加密编码: \(orig)"])
                    }
                    // Apple VideoToolbox requires hvc1 for MP4 HEVC playback when hvcC is present
                    if orig == "hev1", (try? findChild(data, start: childStart, end: entry.end, type: "hvcC")) != nil {
                        orig = "hvc1"
                    }
                    let origBytes = Array(orig.utf8)
                    data.replaceSubrange((entry.start + 4)..<(entry.start + 8), with: origBytes)
                    let freeBytes = Array("free".utf8)
                    data.replaceSubrange((sinf.start + 4)..<(sinf.start + 8), with: freeBytes)
                    for i in sinf.payload..<sinf.end { data[i] = 0 }
                }
            }
            pos = entry.end
        }
    }

    static func ctrCounterIV(baseIV: [UInt8], blockOffset: UInt64) -> [UInt8] {
        var iv = [UInt8](repeating: 0, count: 16)
        for i in 0..<min(16, baseIV.count) { iv[i] = baseIV[i] }
        var carry = blockOffset
        var idx = 15
        while carry > 0 && idx >= 0 {
            let sum = UInt64(iv[idx]) + (carry & 0xff)
            iv[idx] = UInt8(sum & 0xff)
            carry = (carry >> 8) + (sum >> 8)
            idx -= 1
        }
        return iv
    }

    static func decryptBlock(key: [UInt8], baseIV: [UInt8], byteOffset: Int64, cipher: [UInt8]) throws -> [UInt8] {
        guard !cipher.isEmpty else { return [] }
        let blocks = UInt64(byteOffset / 16)
        let skip = Int(byteOffset % 16)
        let iv = ctrCounterIV(baseIV: baseIV, blockOffset: blocks)
        if skip == 0 {
            return try ByteUtils.aesCtrCrypt(key: key, iv: iv, data: cipher)
        }
        var padded = [UInt8](repeating: 0, count: skip + cipher.count)
        padded.replaceSubrange(skip..<(skip + cipher.count), with: cipher)
        let dec = try ByteUtils.aesCtrCrypt(key: key, iv: iv, data: padded)
        return Array(dec[skip..<(skip + cipher.count)])
    }

    static func decryptRange(index: Index, key: [UInt8], position: Int64, buffer: inout [UInt8]) throws {
        guard !buffer.isEmpty else { return }
        let rangeEnd = position + Int64(buffer.count)
        // Binary search first sample with offset + size > position
        var lo = 0, hi = index.samples.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let s = index.samples[mid]
            if s.offset + Int64(s.size) <= position { lo = mid + 1 } else { hi = mid }
        }
        var i = lo
        while i < index.samples.count {
            let s = index.samples[i]
            if s.offset >= rangeEnd { break }
            let start = max(position, s.offset)
            let stop = min(rangeEnd, s.offset + Int64(s.size))
            let count = Int(stop - start)
            if count > 0 {
                let bufOff = Int(start - position)
                let slice = Array(buffer[bufOff..<(bufOff + count)])
                let plain = try decryptBlock(key: key, baseIV: s.iv, byteOffset: start - s.offset, cipher: slice)
                buffer.replaceSubrange(bufOff..<(bufOff + count), with: plain)
            }
            i += 1
        }
    }
}
