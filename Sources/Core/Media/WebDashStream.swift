import Foundation

final class WebDashStream: MediaStreamSource {
    struct DashSample {
        let duration: UInt32
        let size: Int
        let sourceOffset: Int64
        let isKey: Bool
        let ctts: Int32
        let descIndex: UInt32
        let iv: [UInt8]?
        let clearBytes: [UInt16]?
        let encryptedBytes: [UInt32]?
    }

    struct Protection {
        let ivSize: Int
        let constantIv: [UInt8]?
    }

    struct TrackMeta {
        let id: UInt32
        let originalId: UInt32
        let timescale: UInt32
        let tkhd: [UInt8]
        let mdhd: [UInt8]
        let hdlr: [UInt8]
        let edts: [UInt8]?
        let mediaHeader: [UInt8]
        let dinf: [UInt8]
        let stsd: [UInt8]
        let defaultDescIndex: UInt32
        let defaultDuration: UInt32
        let defaultSize: UInt32
        let defaultFlags: UInt32
        let protection: Protection
    }

    struct LayoutEntry {
        let isVideo: Bool
        let sample: DashSample
        var offset: Int64
    }

    private let source: MediaSource
    private let keyBytes: [UInt8]
    private let videoCache: BlockMediaCache
    private let audioCache: BlockMediaCache

    private var prefix: [UInt8] = []
    private var entries: [LayoutEntry] = []
    private var _totalSize: Int64 = 0
    var totalSize: Int64 { _totalSize }

    init(identity: String, source: MediaSource) {
        self.source = source
        self.keyBytes = ByteUtils.unhex(source.key)
        self.videoCache = BlockMediaCache(rawUrl: source.url, userAgent: source.userAgent, expectedSize: source.size, identity: "\(identity)_v")
        self.audioCache = BlockMediaCache(rawUrl: source.audioUrl, userAgent: source.userAgent, expectedSize: source.audioSize, identity: "\(identity)_a")
    }

    func prepare() async throws {
        try await videoCache.prepare()
        try await audioCache.prepare()

        async let vTask = parseTrack(cache: videoCache, targetId: 1, isVideo: true)
        async let aTask = parseTrack(cache: audioCache, targetId: 2, isVideo: false)
        let (v, a) = try await (vTask, aTask)

        // Build interleaved virtual progressive MP4
        let (hdrPrefix, mergedEntries, totalLen) = try buildProgressiveLayout(
            ftyp: v.ftyp, mvhd: v.mvhd,
            vMeta: v.meta, vSamples: v.samples,
            aMeta: a.meta, aSamples: a.samples
        )
        self.prefix = hdrPrefix
        self.entries = mergedEntries
        self._totalSize = totalLen
    }

    func readAt(position: Int64, length: Int) async throws -> [UInt8] {
        guard _totalSize > 0, position >= 0, position < _totalSize, length > 0 else { return [] }
        let want = Int(min(Int64(min(length, BlockMediaCache.blockSize)), _totalSize - position))
        var out = [UInt8](repeating: 0, count: want)
        var cursor = position
        var written = 0

        let pLen = Int64(prefix.count)
        if cursor < pLen {
            let take = Int(min(Int64(want), pLen - cursor))
            out.replaceSubrange(0..<take, with: prefix[Int(cursor)..<(Int(cursor) + take)])
            cursor += Int64(take)
            written += take
        }

        while written < want {
            guard let idx = findEntry(at: cursor) else { break }
            let e = entries[idx]
            let within = cursor - e.offset
            let avail = Int64(e.sample.size) - within
            let take = Int(min(Int64(want - written), avail))
            guard take > 0 else { break }

            let cache = e.isVideo ? videoCache : audioCache
            var chunk = try await cache.readAt(position: e.sample.sourceOffset + within, length: take)
            if let iv = e.sample.iv {
                try decryptSubsample(sample: e.sample, iv: iv, within: within, buffer: &chunk)
            }
            out.replaceSubrange(written..<(written + chunk.count), with: chunk)
            cursor += Int64(chunk.count)
            written += chunk.count
        }
        return written == want ? out : Array(out.prefix(written))
    }

    func close() {
        videoCache.close()
        audioCache.close()
    }

    // MARK: - Subsample CTR Decryption

    private func decryptSubsample(sample: DashSample, iv: [UInt8], within: Int64, buffer: inout [UInt8]) throws {
        guard let clears = sample.clearBytes, let encs = sample.encryptedBytes else {
            let plain = try Cenc.decryptBlock(key: keyBytes, baseIV: iv, byteOffset: within, cipher: buffer)
            buffer = plain
            return
        }
        let reqEnd = within + Int64(buffer.count)
        var sampleAt: Int64 = 0
        var encryptedAt: Int64 = 0
        for i in 0..<min(clears.count, encs.count) {
            sampleAt += Int64(clears[i])
            let encLen = Int64(encs[i])
            if encLen > 0 {
                let start = max(within, sampleAt)
                let stop = min(reqEnd, sampleAt + encLen)
                if start < stop {
                    let count = Int(stop - start)
                    let bufOff = Int(start - within)
                    let sub = Array(buffer[bufOff..<(bufOff + count)])
                    let plain = try Cenc.decryptBlock(key: keyBytes, baseIV: iv, byteOffset: encryptedAt + (start - sampleAt), cipher: sub)
                    buffer.replaceSubrange(bufOff..<(bufOff + count), with: plain)
                }
                encryptedAt += encLen
                sampleAt += encLen
            }
        }
    }

    private func findEntry(at pos: Int64) -> Int? {
        var lo = 0, hi = entries.count - 1
        var ans: Int?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if entries[mid].offset <= pos {
                ans = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return ans
    }

    // MARK: - Track & Fragment Parsing

    private struct ParsedTrack {
        let ftyp: [UInt8]
        let mvhd: [UInt8]
        let meta: TrackMeta
        let samples: [DashSample]
    }

    private func parseTrack(cache: BlockMediaCache, targetId: UInt32, isVideo: Bool) async throws -> ParsedTrack {
        let total = cache.totalSize
        var headLen = Int(min(Int64(65536), total))
        var head = try await cache.readAt(position: 0, length: headLen)

        var ftypBox: Cenc.Box?
        var moovBox: Cenc.Box?
        var sidxBox: Cenc.Box?
        var scanPos = 0

        while scanPos + 8 <= head.count {
            let rawSz = UInt64(ByteUtils.rdBE32(head, scanPos))
            let sz = rawSz == 1 && scanPos + 16 <= head.count ? Int(ByteUtils.rdBE64(head, scanPos + 8)) : Int(rawSz)
            guard sz >= 8 else { break }
            if scanPos + sz > head.count {
                let need = scanPos + sz
                guard need <= Cenc.maxMoovBytes else { break }
                head = try await cache.readAt(position: 0, length: need)
                headLen = head.count
            }
            let box = try Cenc.readBox(head, at: scanPos, limit: head.count)
            if box.type == "ftyp" { ftypBox = box }
            else if box.type == "moov" { moovBox = box }
            else if box.type == "sidx" { sidxBox = box; break }
            else if box.type == "moof" { break }
            scanPos = box.end
        }

        guard let ftyp = ftypBox, let moov = moovBox, let sidx = sidxBox else {
            throw NSError(domain: "WebDashStream", code: 1, userInfo: [NSLocalizedDescriptionKey: "DASH 缺少 ftyp/moov/sidx"])
        }
        guard let mvhd = try Cenc.findChild(head, start: moov.payload, end: moov.end, type: "mvhd") else {
            throw NSError(domain: "WebDashStream", code: 2, userInfo: [NSLocalizedDescriptionKey: "DASH 缺少 mvhd"])
        }
        let meta = try extractTrackMeta(head, moov: moov, targetId: targetId, isVideo: isVideo)
        let segments = try parseSidx(head, sidx: sidx)

        var allSamples = [DashSample]()
        for seg in segments {
            var pos = seg.offset
            let segEnd = seg.offset + seg.size
            while pos + 8 <= segEnd {
                let boxHdr = try await cache.readAt(position: pos, length: 16)
                guard boxHdr.count >= 8 else { break }
                let rawSz = UInt64(ByteUtils.rdBE32(boxHdr, 0))
                let type = String(decoding: boxHdr[4..<8], as: UTF8.self)
                let bSize: Int64 = (rawSz == 1 && boxHdr.count >= 16) ? Int64(ByteUtils.rdBE64(boxHdr, 8)) : Int64(rawSz)
                guard bSize >= 8 else { break }
                if type == "moof" && bSize <= 512 * 1024 {
                    let moofBytes = try await cache.readAt(position: pos, length: Int(bSize))
                    let fragSamples = try parseFragment(moofBytes, moofOffset: pos, meta: meta)
                    allSamples.append(contentsOf: fragSamples)
                }
                pos += bSize
            }
        }
        return ParsedTrack(
            ftyp: Array(head[ftyp.start..<ftyp.end]),
            mvhd: Array(head[mvhd.start..<mvhd.end]),
            meta: meta,
            samples: allSamples
        )
    }

    private func parseSidx(_ data: [UInt8], sidx: Cenc.Box) throws -> [(offset: Int64, size: Int64)] {
        let ver = data[sidx.payload]
        var p = sidx.payload + 12 // version+flags(4) + refId(4) + timescale(4)
        let firstOffset: Int64
        if ver == 0 {
            firstOffset = Int64(ByteUtils.rdBE32(data, p + 4))
            p += 8
        } else {
            firstOffset = Int64(ByteUtils.rdBE64(data, p + 8))
            p += 16
        }
        let refCount = Int(UInt16(data[p + 2]) << 8 | UInt16(data[p + 3]))
        p += 4
        var segs = [(offset: Int64, size: Int64)]()
        var cur = Int64(sidx.end) + firstOffset
        for _ in 0..<min(refCount, 2048) {
            guard p + 12 <= sidx.end else { break }
            let word = ByteUtils.rdBE32(data, p)
            let sz = Int64(word & 0x7fffffff)
            segs.append((cur, sz))
            cur += sz
            p += 12
        }
        return segs
    }

    private func extractTrackMeta(_ data: [UInt8], moov: Cenc.Box, targetId: UInt32, isVideo: Bool) throws -> TrackMeta {
        guard let trak = try Cenc.findChild(data, start: moov.payload, end: moov.end, type: "trak"),
              let tkhd = try Cenc.findChild(data, start: trak.payload, end: trak.end, type: "tkhd"),
              let mdia = try Cenc.findChild(data, start: trak.payload, end: trak.end, type: "mdia"),
              let mdhd = try Cenc.findChild(data, start: mdia.payload, end: mdia.end, type: "mdhd"),
              let hdlr = try Cenc.findChild(data, start: mdia.payload, end: mdia.end, type: "hdlr"),
              let minf = try Cenc.findChild(data, start: mdia.payload, end: mdia.end, type: "minf"),
              let stbl = try Cenc.findChild(data, start: minf.payload, end: minf.end, type: "stbl"),
              let stsd = try Cenc.findChild(data, start: stbl.payload, end: stbl.end, type: "stsd") else {
            throw NSError(domain: "WebDashStream", code: 3, userInfo: [NSLocalizedDescriptionKey: "DASH trak 结构不完整"])
        }

        let tkVer = data[tkhd.payload]
        let originalId = ByteUtils.rdBE32(data, tkhd.payload + (tkVer == 1 ? 20 : 12))
        let mdVer = data[mdhd.payload]
        let timescale = ByteUtils.rdBE32(data, mdhd.payload + (mdVer == 1 ? 20 : 12))

        var defDesc: UInt32 = 1, defDur: UInt32 = 0, defSz: UInt32 = 0, defFlags: UInt32 = 0
        if let mvex = try Cenc.findChild(data, start: moov.payload, end: moov.end, type: "mvex") {
            for trex in try Cenc.children(data, start: mvex.payload, end: mvex.end) where trex.type == "trex" {
                let tid = ByteUtils.rdBE32(data, trex.payload + 4)
                if tid == originalId {
                    defDesc = ByteUtils.rdBE32(data, trex.payload + 8)
                    defDur = ByteUtils.rdBE32(data, trex.payload + 12)
                    defSz = ByteUtils.rdBE32(data, trex.payload + 16)
                    defFlags = ByteUtils.rdBE32(data, trex.payload + 20)
                    break
                }
            }
        }

        // Parse protection (tenc) & patch stsd
        var ivSize = 8
        var constIv: [UInt8]?
        var stsdBytes = Array(data[stsd.start..<stsd.end])
        let localStsd = try Cenc.readBox(stsdBytes, at: 0, limit: stsdBytes.count)
        if localStsd.payload + 8 <= localStsd.end {
            let entryCount = Int(ByteUtils.rdBE32(stsdBytes, localStsd.payload + 4))
            var ep = localStsd.payload + 8
            for _ in 0..<entryCount {
                guard ep + 8 <= localStsd.end else { break }
                let entry = try Cenc.readBox(stsdBytes, at: ep, limit: localStsd.end)
                let childStart = entry.payload + (isVideo ? 78 : 28)
                if childStart < entry.end,
                   let sinf = try Cenc.findChild(stsdBytes, start: childStart, end: entry.end, type: "sinf"),
                   let schi = try Cenc.findChild(stsdBytes, start: sinf.payload, end: sinf.end, type: "schi"),
                   let tenc = try Cenc.findChild(stsdBytes, start: schi.payload, end: schi.end, type: "tenc") {
                    let isProt = stsdBytes[tenc.payload + 6]
                    ivSize = Int(stsdBytes[tenc.payload + 7])
                    if ivSize == 0 && isProt != 0 && tenc.payload + 25 <= tenc.end {
                        let cLen = Int(stsdBytes[tenc.payload + 24])
                        if cLen > 0 && tenc.payload + 25 + cLen <= tenc.end {
                            var iv16 = [UInt8](repeating: 0, count: 16)
                            for i in 0..<min(16, cLen) { iv16[i] = stsdBytes[tenc.payload + 25 + i] }
                            constIv = iv16
                        }
                    }
                }
                ep = entry.end
            }
            try Cenc.patchSampleEntries(&stsdBytes, stsd: localStsd)
        }

        var tkhdBytes = Array(data[tkhd.start..<tkhd.end])
        ByteUtils.wrBE32(&tkhdBytes, (tkhd.header) + (tkVer == 1 ? 20 : 12), targetId)

        let edts = (try Cenc.findChild(data, start: trak.payload, end: trak.end, type: "edts")).map { Array(data[$0.start..<$0.end]) }
        let dinf = (try Cenc.findChild(data, start: minf.payload, end: minf.end, type: "dinf")).map { Array(data[$0.start..<$0.end]) }
            ?? makeBox("dinf", payload: makeBox("dref", payload: [0,0,0,0, 0,0,0,1] + makeBox("url ", payload: [0,0,0,1])))
        let mhType = isVideo ? "vmhd" : "smhd"
        let mediaHdr = (try Cenc.findChild(data, start: minf.payload, end: minf.end, type: mhType)).map { Array(data[$0.start..<$0.end]) }
            ?? (isVideo ? makeBox("vmhd", payload: [0,0,0,1, 0,0,0,0,0,0,0,0]) : makeBox("smhd", payload: [0,0,0,0, 0,0,0,0]))

        return TrackMeta(
            id: targetId, originalId: originalId, timescale: max(1, timescale),
            tkhd: tkhdBytes, mdhd: Array(data[mdhd.start..<mdhd.end]), hdlr: Array(data[hdlr.start..<hdlr.end]),
            edts: edts, mediaHeader: mediaHdr, dinf: dinf, stsd: stsdBytes,
            defaultDescIndex: max(1, defDesc), defaultDuration: defDur, defaultSize: defSz, defaultFlags: defFlags,
            protection: Protection(ivSize: ivSize, constantIv: constIv)
        )
    }

    private func parseFragment(_ moofBytes: [UInt8], moofOffset: Int64, meta: TrackMeta) throws -> [DashSample] {
        let moof = try Cenc.readBox(moofBytes, at: 0, limit: moofBytes.count)
        var out = [DashSample]()
        for traf in try Cenc.children(moofBytes, start: moof.payload, end: moof.end) where traf.type == "traf" {
            guard let tfhd = try Cenc.findChild(moofBytes, start: traf.payload, end: traf.end, type: "tfhd") else { continue }
            let tfFlags = ByteUtils.rdBE32(moofBytes, tfhd.payload) & 0xFFFFFF
            let trackId = ByteUtils.rdBE32(moofBytes, tfhd.payload + 4)
            guard trackId == meta.originalId else { continue }

            var p = tfhd.payload + 8
            var baseOffset = moofOffset
            if (tfFlags & 0x000001) != 0 { baseOffset = Int64(ByteUtils.rdBE64(moofBytes, p)); p += 8 }
            var descIdx = meta.defaultDescIndex
            if (tfFlags & 0x000002) != 0 { descIdx = ByteUtils.rdBE32(moofBytes, p); p += 4 }
            var defDur = meta.defaultDuration
            if (tfFlags & 0x000008) != 0 { defDur = ByteUtils.rdBE32(moofBytes, p); p += 4 }
            var defSz = meta.defaultSize
            if (tfFlags & 0x000010) != 0 { defSz = ByteUtils.rdBE32(moofBytes, p); p += 4 }
            var defFlags = meta.defaultFlags
            if (tfFlags & 0x000020) != 0 { defFlags = ByteUtils.rdBE32(moofBytes, p); p += 4 }

            // Parse senc if present
            var ivs: [[UInt8]] = []
            var subClears: [[UInt16]?] = []
            var subEncs: [[UInt32]?] = []
            if let senc = try Cenc.findChild(moofBytes, start: traf.payload, end: traf.end, type: "senc") {
                let sFlags = ByteUtils.rdBE32(moofBytes, senc.payload) & 0xFFFFFF
                let sCount = Int(ByteUtils.rdBE32(moofBytes, senc.payload + 4))
                var sp = senc.payload + 8
                for _ in 0..<sCount {
                    let iv: [UInt8]
                    if meta.protection.ivSize > 0 {
                        iv = Array(moofBytes[sp..<(sp + meta.protection.ivSize)])
                        sp += meta.protection.ivSize
                    } else {
                        iv = meta.protection.constantIv ?? [UInt8](repeating: 0, count: 16)
                    }
                    ivs.append(iv)
                    if (sFlags & 2) != 0 {
                        let subCount = Int(UInt16(moofBytes[sp]) << 8 | UInt16(moofBytes[sp + 1]))
                        sp += 2
                        var cArr = [UInt16](); var eArr = [UInt32]()
                        for _ in 0..<subCount {
                            cArr.append(UInt16(moofBytes[sp]) << 8 | UInt16(moofBytes[sp + 1]))
                            eArr.append(ByteUtils.rdBE32(moofBytes, sp + 2))
                            sp += 6
                        }
                        subClears.append(cArr); subEncs.append(eArr)
                    } else {
                        subClears.append(nil); subEncs.append(nil)
                    }
                }
            }

            var sencCursor = 0
            for trun in try Cenc.children(moofBytes, start: traf.payload, end: traf.end) where trun.type == "trun" {
                let trFlags = ByteUtils.rdBE32(moofBytes, trun.payload) & 0xFFFFFF
                let count = Int(ByteUtils.rdBE32(moofBytes, trun.payload + 4))
                var tp = trun.payload + 8
                var dataOffset: Int64 = 0
                if (trFlags & 0x000001) != 0 { dataOffset = Int64(Int32(bitPattern: ByteUtils.rdBE32(moofBytes, tp))); tp += 4 }
                var firstFlags: UInt32?
                if (trFlags & 0x000004) != 0 { firstFlags = ByteUtils.rdBE32(moofBytes, tp); tp += 4 }

                var curOff = baseOffset + dataOffset
                for i in 0..<count {
                    let dur: UInt32 = (trFlags & 0x000100) != 0 ? { defer { tp += 4 }; return ByteUtils.rdBE32(moofBytes, tp) }() : defDur
                    let sz: Int = (trFlags & 0x000200) != 0 ? { defer { tp += 4 }; return Int(ByteUtils.rdBE32(moofBytes, tp)) }() : Int(defSz)
                    let sf: UInt32
                    if (trFlags & 0x000400) != 0 { sf = ByteUtils.rdBE32(moofBytes, tp); tp += 4 }
                    else if i == 0, let ff = firstFlags { sf = ff }
                    else { sf = defFlags }
                    let ctts: Int32 = (trFlags & 0x000800) != 0 ? { defer { tp += 4 }; return Int32(bitPattern: ByteUtils.rdBE32(moofBytes, tp)) }() : 0

                    let iv: [UInt8]? = sencCursor < ivs.count ? ivs[sencCursor] : meta.protection.constantIv
                    let clr: [UInt16]? = sencCursor < subClears.count ? subClears[sencCursor] : nil
                    let enc: [UInt32]? = sencCursor < subEncs.count ? subEncs[sencCursor] : nil
                    sencCursor += 1

                    out.append(DashSample(
                        duration: dur, size: sz, sourceOffset: curOff,
                        isKey: (sf & 0x10000) == 0, ctts: ctts, descIndex: descIdx,
                        iv: iv, clearBytes: clr, encryptedBytes: enc
                    ))
                    curOff += Int64(sz)
                }
            }
        }
        return out
    }

    // MARK: - Two-pass Progressive MP4 Layout (WebRemuxer)

    private func buildProgressiveLayout(
        ftyp: [UInt8], mvhd: [UInt8],
        vMeta: TrackMeta, vSamples: [DashSample],
        aMeta: TrackMeta, aSamples: [DashSample]
    ) throws -> ([UInt8], [LayoutEntry], Int64) {
        var merged = [LayoutEntry]()
        merged.reserveCapacity(vSamples.count + aSamples.count)
        var vi = 0, ai = 0
        var vt: UInt64 = 0, at: UInt64 = 0
        while vi < vSamples.count || ai < aSamples.count {
            let pickVideo: Bool
            if vi >= vSamples.count { pickVideo = false }
            else if ai >= aSamples.count { pickVideo = true }
            else { pickVideo = Double(vt) / Double(vMeta.timescale) <= Double(at) / Double(aMeta.timescale) }
            if pickVideo {
                let s = vSamples[vi]; vi += 1; vt += UInt64(s.duration)
                merged.append(LayoutEntry(isVideo: true, sample: s, offset: 0))
            } else {
                let s = aSamples[ai]; ai += 1; at += UInt64(s.duration)
                merged.append(LayoutEntry(isVideo: false, sample: s, offset: 0))
            }
        }

        // Update mvhd duration & next_track_ID = 3
        var mvhdOut = mvhd
        let mvhdVer = mvhdOut[8]
        let mScale = ByteUtils.rdBE32(mvhdOut, mvhdVer == 1 ? 28 : 20)
        let durSec = max(Double(vt) / Double(vMeta.timescale), Double(at) / Double(aMeta.timescale))
        let mDur = UInt64(durSec * Double(max(1, mScale)))
        if mvhdVer == 1 {
            ByteUtils.wrBE32(&mvhdOut, 32, UInt32(truncatingIfNeeded: mDur >> 32))
            ByteUtils.wrBE32(&mvhdOut, 36, UInt32(truncatingIfNeeded: mDur))
        } else {
            ByteUtils.wrBE32(&mvhdOut, 24, UInt32(truncatingIfNeeded: mDur))
        }
        if mvhdOut.count >= 4 { ByteUtils.wrBE32(&mvhdOut, mvhdOut.count - 4, 3) }

        func buildMoov(vOffsets: [UInt32], aOffsets: [UInt32]) -> [UInt8] {
            let vTrak = buildTrak(meta: vMeta, samples: vSamples, offsets: vOffsets, isVideo: true)
            let aTrak = buildTrak(meta: aMeta, samples: aSamples, offsets: aOffsets, isVideo: false)
            return makeBox("moov", payload: ByteUtils.cat(mvhdOut, vTrak, aTrak))
        }

        // Pass 1: measure moov
        let dummyMoov = buildMoov(
            vOffsets: [UInt32](repeating: 0, count: vSamples.count),
            aOffsets: [UInt32](repeating: 0, count: aSamples.count)
        )
        let dataStart = Int64(ftyp.count + dummyMoov.count + 8)

        // Pass 2: assign real offsets
        var cur = dataStart
        var vOffs = [UInt32](); vOffs.reserveCapacity(vSamples.count)
        var aOffs = [UInt32](); aOffs.reserveCapacity(aSamples.count)
        for i in 0..<merged.count {
            merged[i].offset = cur
            if merged[i].isVideo { vOffs.append(UInt32(truncatingIfNeeded: cur)) }
            else { aOffs.append(UInt32(truncatingIfNeeded: cur)) }
            cur += Int64(merged[i].sample.size)
        }
        let realMoov = buildMoov(vOffsets: vOffs, aOffsets: aOffs)
        let payloadLen = cur - dataStart
        var mdatHdr = [UInt8](repeating: 0, count: 8)
        ByteUtils.wrBE32(&mdatHdr, 0, UInt32(truncatingIfNeeded: payloadLen + 8))
        mdatHdr.replaceSubrange(4..<8, with: Array("mdat".utf8))
        let prefixBytes = ByteUtils.cat(ftyp, realMoov, mdatHdr)
        return (prefixBytes, merged, cur)
    }

    private func buildTrak(meta: TrackMeta, samples: [DashSample], offsets: [UInt32], isVideo: Bool) -> [UInt8] {
        // stts (run-length encoded)
        var sttsRuns = [(count: UInt32, delta: UInt32)]()
        for s in samples {
            if let last = sttsRuns.last, last.delta == s.duration {
                sttsRuns[sttsRuns.count - 1].count += 1
            } else {
                sttsRuns.append((1, s.duration))
            }
        }
        var sttsPayload = [UInt8](repeating: 0, count: 8 + sttsRuns.count * 8)
        ByteUtils.wrBE32(&sttsPayload, 4, UInt32(sttsRuns.count))
        for (i, r) in sttsRuns.enumerated() {
            ByteUtils.wrBE32(&sttsPayload, 8 + i * 8, r.count)
            ByteUtils.wrBE32(&sttsPayload, 12 + i * 8, r.delta)
        }
        let stts = makeBox("stts", payload: sttsPayload)

        // stsc: 1 sample per chunk
        var stscPayload = [UInt8](repeating: 0, count: 8 + 12)
        ByteUtils.wrBE32(&stscPayload, 4, 1)
        ByteUtils.wrBE32(&stscPayload, 8, 1)
        ByteUtils.wrBE32(&stscPayload, 12, 1)
        ByteUtils.wrBE32(&stscPayload, 16, meta.defaultDescIndex)
        let stsc = makeBox("stsc", payload: stscPayload)

        // stsz
        var stszPayload = [UInt8](repeating: 0, count: 12 + samples.count * 4)
        ByteUtils.wrBE32(&stszPayload, 8, UInt32(samples.count))
        for (i, s) in samples.enumerated() { ByteUtils.wrBE32(&stszPayload, 12 + i * 4, UInt32(s.size)) }
        let stsz = makeBox("stsz", payload: stszPayload)

        // stco
        var stcoPayload = [UInt8](repeating: 0, count: 8 + offsets.count * 4)
        ByteUtils.wrBE32(&stcoPayload, 4, UInt32(offsets.count))
        for (i, off) in offsets.enumerated() { ByteUtils.wrBE32(&stcoPayload, 8 + i * 4, off) }
        let stco = makeBox("stco", payload: stcoPayload)

        var stblInner = ByteUtils.cat(meta.stsd, stts, stsc, stsz, stco)

        if isVideo {
            // stss
            let keys = samples.enumerated().compactMap { $0.element.isKey ? UInt32($0.offset + 1) : nil }
            if !keys.isEmpty && keys.count < samples.count {
                var stssPayload = [UInt8](repeating: 0, count: 8 + keys.count * 4)
                ByteUtils.wrBE32(&stssPayload, 4, UInt32(keys.count))
                for (i, k) in keys.enumerated() { ByteUtils.wrBE32(&stssPayload, 8 + i * 4, k) }
                stblInner.append(contentsOf: makeBox("stss", payload: stssPayload))
            }
            // ctts
            if samples.contains(where: { $0.ctts != 0 }) {
                let hasNeg = samples.contains { $0.ctts < 0 }
                var cttsRuns = [(count: UInt32, val: Int32)]()
                for s in samples {
                    if let last = cttsRuns.last, last.val == s.ctts { cttsRuns[cttsRuns.count - 1].count += 1 }
                    else { cttsRuns.append((1, s.ctts)) }
                }
                var cttsPayload = [UInt8](repeating: 0, count: 8 + cttsRuns.count * 8)
                cttsPayload[0] = hasNeg ? 1 : 0
                ByteUtils.wrBE32(&cttsPayload, 4, UInt32(cttsRuns.count))
                for (i, r) in cttsRuns.enumerated() {
                    ByteUtils.wrBE32(&cttsPayload, 8 + i * 8, r.count)
                    ByteUtils.wrBE32(&cttsPayload, 12 + i * 8, UInt32(bitPattern: r.val))
                }
                stblInner.append(contentsOf: makeBox("ctts", payload: cttsPayload))
            }
        }

        let stbl = makeBox("stbl", payload: stblInner)
        let minf = makeBox("minf", payload: ByteUtils.cat(meta.mediaHeader, meta.dinf, stbl))
        let mdia = makeBox("mdia", payload: ByteUtils.cat(meta.mdhd, meta.hdlr, minf))
        var trakInner = meta.tkhd
        if let edts = meta.edts { trakInner.append(contentsOf: edts) }
        trakInner.append(contentsOf: mdia)
        return makeBox("trak", payload: trakInner)
    }

    private func makeBox(_ type: String, payload: [UInt8]) -> [UInt8] {
        var hdr = [UInt8](repeating: 0, count: 8)
        ByteUtils.wrBE32(&hdr, 0, UInt32(8 + payload.count))
        hdr.replaceSubrange(4..<8, with: Array(type.utf8))
        return ByteUtils.cat(hdr, payload)
    }
}
