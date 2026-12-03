import Foundation

protocol MediaStreamSource: AnyObject {
    var totalSize: Int64 { get }
    func prepare() async throws
    func readAt(position: Int64, length: Int) async throws -> [UInt8]
    func close()
}

final class BlockMediaCache: MediaStreamSource {
    static let blockSize = 256 * 1024
    static let diskLimit: Int64 = 256 * 1024 * 1024
    static let maxAgeSeconds: TimeInterval = 7 * 86400

    private static let openLock = NSLock()
    private static var openPaths = Set<String>()

    private let url: String
    private let userAgent: String
    private let keyBytes: [UInt8]?
    private let filePath: URL
    private let mapPath: URL
    private let ephemeral: Bool

    private var fileHandle: FileHandle?
    private let diskLock = NSLock()
    private let stateLock = NSLock()
    private var total: Int64 = -1
    private var blocksPresent = Set<Int>()
    private var blockTasks: [Int: Task<Void, Error>] = [:]
    private var cencIndex: Cenc.Index?
    private var prefetchTask: Task<Void, Never>?
    private var closed = false

    var totalSize: Int64 {
        stateLock.lock()
        let v = total
        stateLock.unlock()
        return v
    }

    private static let mediaSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        cfg.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: cfg)
    }()

    init(identity: String, source: MediaSource, decryptCenc: Bool = true) {
        self.url = source.url
        self.userAgent = source.userAgent.isEmpty ? DeviceProfile.ua : source.userAgent
        self.keyBytes = (decryptCenc && source.encrypted && source.key.count == 32) ? ByteUtils.unhex(source.key) : nil

        let hash = ByteUtils.hex(ByteUtils.sha256(ByteUtils.utf8("\(identity)_\(source.quality)_\(source.codec)_\(source.size)_\(source.key)")))
        let target = RedfruitStore.mediaDir.appendingPathComponent("\(hash).cache")

        Self.openLock.lock()
        if Self.openPaths.contains(target.path) {
            Self.openLock.unlock()
            self.ephemeral = true
            let tmp = RedfruitStore.mediaDir.appendingPathComponent("playing_\(UUID().uuidString).cache")
            self.filePath = tmp
            self.mapPath = tmp.appendingPathExtension("map")
        } else {
            Self.openPaths.insert(target.path)
            Self.openLock.unlock()
            self.ephemeral = false
            self.filePath = target
            self.mapPath = target.appendingPathExtension("map")
        }

        if source.size > 0 { self.total = source.size }
        Self.pruneCache(excluding: self.filePath.path, reservation: max(source.size, 0))
        self.openFiles()
    }

    init(rawUrl: String, userAgent: String, expectedSize: Int64, identity: String) {
        self.url = rawUrl
        self.userAgent = userAgent.isEmpty ? DeviceProfile.ua : userAgent
        self.keyBytes = nil
        let hash = ByteUtils.hex(ByteUtils.sha256(ByteUtils.utf8("\(identity)_\(rawUrl)")))
        let target = RedfruitStore.mediaDir.appendingPathComponent("\(hash).cache")
        Self.openLock.lock()
        if Self.openPaths.contains(target.path) {
            Self.openLock.unlock()
            self.ephemeral = true
            let tmp = RedfruitStore.mediaDir.appendingPathComponent("playing_\(UUID().uuidString).cache")
            self.filePath = tmp
            self.mapPath = tmp.appendingPathExtension("map")
        } else {
            Self.openPaths.insert(target.path)
            Self.openLock.unlock()
            self.ephemeral = false
            self.filePath = target
            self.mapPath = target.appendingPathExtension("map")
        }
        if expectedSize > 0 { self.total = expectedSize }
        self.openFiles()
    }

    private func openFiles() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: filePath.path) {
            fm.createFile(atPath: filePath.path, contents: nil)
        }
        fileHandle = try? FileHandle(forUpdating: filePath)
        if !ephemeral, let mapData = try? Data(contentsOf: mapPath), mapData.count >= 16 {
            let bytes = Array(mapData)
            let ver = ByteUtils.rdBE32(bytes, 0)
            if ver == 1 {
                let savedTotal = Int64(ByteUtils.rdBE64(bytes, 4))
                let bitLen = Int(ByteUtils.rdBE32(bytes, 12))
                if savedTotal > 0 && 16 + bitLen <= bytes.count {
                    self.total = savedTotal
                    for byteIdx in 0..<bitLen {
                        let b = bytes[16 + byteIdx]
                        if b == 0 { continue }
                        for bit in 0..<8 where (b & (1 << bit)) != 0 {
                            blocksPresent.insert(byteIdx * 8 + bit)
                        }
                    }
                }
            }
        }
    }

    func prepare() async throws {
        try await ensureBlock(0)
        let tot = totalSize
        guard tot > 0 else {
            throw NSError(domain: "BlockMediaCache", code: 4, userInfo: [NSLocalizedDescriptionKey: "无法获取视频总大小"])
        }
        if keyBytes != nil {
            var loaded = min(Int(tot), Self.blockSize)
            var moovEnd = -1
            while loaded > 0 && loaded <= Cenc.maxMoovBytes {
                let blockIdx = (loaded - 1) / Self.blockSize
                for b in 0...blockIdx { try await ensureBlock(b) }
                let head = readRawDisk(position: 0, length: loaded)
                moovEnd = try Cenc.findMoovEnd(head, total: tot)
                if moovEnd > 0 { break }
                if Int64(loaded) >= tot { break }
                loaded = min(Int(tot), loaded + Self.blockSize)
            }
            guard moovEnd > 0 else {
                throw NSError(domain: "BlockMediaCache", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法定位加密 MP4 moov"])
            }
            let prefixRaw = readRawDisk(position: 0, length: moovEnd)
            let idx = try Cenc.buildIndex(prefixBytes: prefixRaw)
            stateLock.lock()
            self.cencIndex = idx
            stateLock.unlock()
        }
    }

    func readAt(position: Int64, length: Int) async throws -> [UInt8] {
        let tot = totalSize
        guard tot > 0, position >= 0, position < tot, length > 0 else { return [] }
        let actualLen = Int(min(Int64(length), tot - position))
        let startBlock = Int(position / Int64(Self.blockSize))
        let endBlock = Int((position + Int64(actualLen) - 1) / Int64(Self.blockSize))
        for b in startBlock...endBlock {
            try await ensureBlock(b)
        }
        var data = readRawDisk(position: position, length: actualLen)
        if let key = keyBytes, let idx = currentIndex() {
            try Cenc.decryptRange(index: idx, key: key, position: position, buffer: &data)
            let pCount = Int64(idx.prefix.count)
            if position < pCount {
                let overlap = Int(min(position + Int64(data.count), pCount) - position)
                for i in 0..<overlap {
                    data[i] = idx.prefix[Int(position) + i]
                }
            }
        }
        triggerPrefetch(from: endBlock + 1, to: endBlock + 3)
        return data
    }

    private func currentIndex() -> Cenc.Index? {
        stateLock.lock()
        let idx = cencIndex
        stateLock.unlock()
        return idx
    }

    private func ensureBlock(_ block: Int) async throws {
        stateLock.lock()
        if blocksPresent.contains(block) {
            stateLock.unlock()
            return
        }
        if let existing = blockTasks[block] {
            stateLock.unlock()
            try await existing.value
            return
        }
        let task = Task<Void, Error> { [weak self] in
            guard let self = self else { return }
            try await self.fetchBlock(block)
        }
        blockTasks[block] = task
        stateLock.unlock()

        do {
            try await task.value
            stateLock.lock()
            blockTasks.removeValue(forKey: block)
            stateLock.unlock()
        } catch {
            stateLock.lock()
            blockTasks.removeValue(forKey: block)
            stateLock.unlock()
            throw error
        }
    }

    private func fetchBlock(_ block: Int) async throws {
        let start = Int64(block) * Int64(Self.blockSize)
        let knownTotal = totalSize
        let end: Int64 = knownTotal > 0 ? min(knownTotal - 1, start + Int64(Self.blockSize) - 1) : (start + Int64(Self.blockSize) - 1)

        var lastError: Error?
        for attempt in 0..<2 {
            do {
                guard let reqUrl = URL(string: url) else {
                    throw NSError(domain: "BlockMediaCache", code: 2, userInfo: [NSLocalizedDescriptionKey: "无效媒体 URL"])
                }
                var req = URLRequest(url: reqUrl, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")

                let (data, rawResp) = try await Self.mediaSession.data(for: req)
                guard let http = rawResp as? HTTPURLResponse else {
                    throw NSError(domain: "BlockMediaCache", code: 3, userInfo: [NSLocalizedDescriptionKey: "非 HTTP 响应"])
                }
                if http.statusCode == 206 {
                    if let cr = http.value(forHTTPHeaderField: "Content-Range"),
                       let slash = cr.lastIndex(of: "/"),
                       let parsedTotal = Int64(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)) {
                        stateLock.lock()
                        if total <= 0 { total = parsedTotal }
                        stateLock.unlock()
                    }
                    writeRawDisk(position: start, bytes: Array(data))
                    stateLock.lock()
                    blocksPresent.insert(block)
                    stateLock.unlock()
                    return
                } else if http.statusCode == 200 && block == 0 {
                    let bytes = Array(data)
                    writeRawDisk(position: 0, bytes: bytes)
                    let blockCount = (bytes.count + Self.blockSize - 1) / Self.blockSize
                    stateLock.lock()
                    total = Int64(bytes.count)
                    for b in 0..<blockCount { blocksPresent.insert(b) }
                    stateLock.unlock()
                    return
                } else if (http.statusCode == 408 || http.statusCode >= 500) && attempt == 0 {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    continue
                } else {
                    throw NSError(domain: "BlockMediaCache", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "媒体分块 HTTP \(http.statusCode)"])
                }
            } catch {
                lastError = error
                if attempt == 0 && !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    continue
                }
                throw error
            }
        }
        throw lastError ?? NSError(domain: "BlockMediaCache", code: -1, userInfo: [NSLocalizedDescriptionKey: "分块拉取失败"])
    }

    private func triggerPrefetch(from first: Int, to last: Int) {
        let tot = totalSize
        guard tot > 0 else { return }
        let maxBlock = Int((tot - 1) / Int64(Self.blockSize))
        guard first <= maxBlock else { return }
        let hi = min(last, maxBlock)

        stateLock.lock()
        let alreadyRunning = prefetchTask != nil
        stateLock.unlock()
        if alreadyRunning { return }

        let task = Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }
            defer {
                self.stateLock.lock()
                self.prefetchTask = nil
                self.stateLock.unlock()
            }
            for b in first...hi {
                if Task.isCancelled || self.isClosed { break }
                try? await self.ensureBlock(b)
            }
        }
        stateLock.lock()
        prefetchTask = task
        stateLock.unlock()
    }

    private var isClosed: Bool {
        stateLock.lock(); let c = closed; stateLock.unlock(); return c
    }

    private func readRawDisk(position: Int64, length: Int) -> [UInt8] {
        diskLock.lock()
        defer { diskLock.unlock() }
        guard let fh = fileHandle else { return [] }
        do {
            try fh.seek(toOffset: UInt64(position))
            let d = try fh.read(upToCount: length) ?? Data()
            return Array(d)
        } catch {
            return []
        }
    }

    private func writeRawDisk(position: Int64, bytes: [UInt8]) {
        diskLock.lock()
        defer { diskLock.unlock() }
        guard let fh = fileHandle, !bytes.isEmpty else { return }
        do {
            try fh.seek(toOffset: UInt64(position))
            try fh.write(contentsOf: Data(bytes))
        } catch {}
    }

    func close() {
        stateLock.lock()
        if closed { stateLock.unlock(); return }
        closed = true
        let pf = prefetchTask
        prefetchTask = nil
        let present = blocksPresent
        let tot = total
        stateLock.unlock()
        pf?.cancel()

        diskLock.lock()
        try? fileHandle?.synchronize()
        try? fileHandle?.close()
        fileHandle = nil
        diskLock.unlock()

        if ephemeral {
            try? FileManager.default.removeItem(at: filePath)
            try? FileManager.default.removeItem(at: mapPath)
        } else {
            if tot > 0 && !present.isEmpty {
                let maxB = present.max() ?? 0
                let bitBytesCount = (maxB / 8) + 1
                var map = [UInt8](repeating: 0, count: 16 + bitBytesCount)
                ByteUtils.wrBE32(&map, 0, 1)
                ByteUtils.wrBE32(&map, 4, UInt32(truncatingIfNeeded: UInt64(tot) >> 32))
                ByteUtils.wrBE32(&map, 8, UInt32(truncatingIfNeeded: UInt64(tot)))
                ByteUtils.wrBE32(&map, 12, UInt32(bitBytesCount))
                for b in present { map[16 + (b / 8)] |= UInt8(1 << (b % 8)) }
                let tmp = mapPath.appendingPathExtension("tmp")
                if (try? Data(map).write(to: tmp)) != nil {
                    try? FileManager.default.removeItem(at: mapPath)
                    try? FileManager.default.moveItem(at: tmp, to: mapPath)
                }
            }
            Self.openLock.lock()
            Self.openPaths.remove(filePath.path)
            Self.openLock.unlock()
        }
    }

    deinit { close() }

    private static func pruneCache(excluding currentPath: String, reservation: Int64) {
        let fm = FileManager.default
        let dir = RedfruitStore.mediaDir
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }
        let now = Date()
        var entries: [(url: URL, size: Int64, mtime: Date)] = []
        var totalBytes: Int64 = 0
        for f in files where f.pathExtension == "cache" || f.pathExtension == "mp4" {
            let rv = try? f.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = Int64(rv?.fileSize ?? 0)
            let mt = rv?.contentModificationDate ?? now
            entries.append((f, sz, mt))
            totalBytes += sz
        }
        entries.sort { $0.mtime < $1.mtime }
        openLock.lock()
        let active = openPaths
        openLock.unlock()
        for e in entries {
            if e.url.path == currentPath || active.contains(e.url.path) { continue }
            let expired = now.timeIntervalSince(e.mtime) > maxAgeSeconds
            if expired || totalBytes + reservation > diskLimit {
                try? fm.removeItem(at: e.url)
                try? fm.removeItem(at: e.url.appendingPathExtension("map"))
                totalBytes -= e.size
            }
        }
    }
}
