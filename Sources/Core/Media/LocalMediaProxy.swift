import Foundation
import Network
import UIKit

final class LocalMediaProxy {
    static let shared = LocalMediaProxy()

    private let queue = DispatchQueue(label: "com.redfruit.media.proxy", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var sources: [String: MediaStreamSource] = [:]

    private init() {}

    func ensureStarted() throws -> UInt16 {
        lock.lock()
        if listener != nil && port > 0 {
            let p = port
            lock.unlock()
            return p
        }
        lock.unlock()

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let newListener = try NWListener(using: params)
        let readySem = DispatchSemaphore(value: 0)
        var boundPort: UInt16 = 0

        newListener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                boundPort = newListener.port?.rawValue ?? 0
                readySem.signal()
            case .failed, .cancelled:
                self?.lock.lock()
                if self?.listener === newListener {
                    self?.listener = nil
                    self?.port = 0
                }
                self?.lock.unlock()
                readySem.signal()
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        newListener.start(queue: queue)
        _ = readySem.wait(timeout: .now() + 3.0)

        guard boundPort > 0 else {
            newListener.cancel()
            throw NSError(domain: "LocalMediaProxy", code: 1, userInfo: [NSLocalizedDescriptionKey: "本地播放代理启动失败"])
        }
        lock.lock()
        self.listener = newListener
        self.port = boundPort
        lock.unlock()
        return boundPort
    }

    func register(source: MediaStreamSource) throws -> (token: String, url: URL) {
        let p = try ensureStarted()
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        lock.lock()
        sources[token] = source
        lock.unlock()
        let url = URL(string: "http://127.0.0.1:\(p)/media/\(token).mp4")!
        return (token, url)
    }

    func unregister(token: String) {
        lock.lock()
        let src = sources.removeValue(forKey: token)
        lock.unlock()
        src?.close()
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveRequest(conn: conn, buffer: Data())
    }

    private func receiveRequest(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self = self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }
            var acc = buffer
            if let data = data { acc.append(data) }
            let sep = Data("\r\n\r\n".utf8)
            if let range = acc.range(of: sep) {
                let headerStr = String(decoding: acc[..<range.lowerBound], as: UTF8.self)
                Task { await self.serve(conn: conn, headerText: headerStr) }
            } else if isComplete || acc.count > 32768 {
                conn.cancel()
            } else {
                self.receiveRequest(conn: conn, buffer: acc)
            }
        }
    }

    private func serve(conn: NWConnection, headerText: String) async {
        let lines = headerText.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { conn.cancel(); return }
        let parts = reqLine.split(separator: " ")
        guard parts.count >= 2 else { conn.cancel(); return }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1])

        guard path.hasPrefix("/media/"), path.hasSuffix(".mp4") else {
            sendSimple(conn: conn, status: "404 Not Found")
            return
        }
        let token = String(path.dropFirst(7).dropLast(4))
        lock.lock()
        let source = sources[token]
        lock.unlock()
        guard let src = source else {
            sendSimple(conn: conn, status: "404 Not Found")
            return
        }

        let total = src.totalSize
        guard total > 0 else {
            sendSimple(conn: conn, status: "503 Service Unavailable")
            return
        }

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range:") {
                rangeHeader = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                break
            }
        }

        var start: Int64 = 0
        var end: Int64 = total - 1
        var isPartial = false
        if let rh = rangeHeader, rh.lowercased().hasPrefix("bytes=") {
            isPartial = true
            let spec = String(rh.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            if bounds.count == 2 {
                if let s = Int64(bounds[0]) { start = s }
                if !bounds[1].isEmpty, let e = Int64(bounds[1]) { end = min(e, total - 1) }
            }
        }
        guard start >= 0 && start <= end && end < total else {
            sendSimple(conn: conn, status: "416 Range Not Satisfiable")
            return
        }

        let length = end - start + 1
        var respHeader = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        respHeader += "Content-Type: video/mp4\r\n"
        respHeader += "Accept-Ranges: bytes\r\n"
        if isPartial {
            respHeader += "Content-Range: bytes \(start)-\(end)/\(total)\r\n"
        }
        respHeader += "Content-Length: \(length)\r\n"
        respHeader += "Connection: close\r\n\r\n"

        let headerData = Data(respHeader.utf8)
        if method == "HEAD" {
            conn.send(content: headerData, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                conn.cancel()
            })
            return
        }

        guard await sendChunk(conn: conn, data: headerData, isFinal: false) else {
            conn.cancel(); return
        }

        var cursor = start
        let chunkMax = 65536
        while cursor <= end {
            let want = Int(min(Int64(chunkMax), end - cursor + 1))
            guard let bytes = try? await src.readAt(position: cursor, length: want), !bytes.isEmpty else {
                conn.cancel(); return
            }
            cursor += Int64(bytes.count)
            let isLast = cursor > end
            guard await sendChunk(conn: conn, data: Data(bytes), isFinal: isLast) else {
                conn.cancel(); return
            }
        }
    }

    private func sendSimple(conn: NWConnection, status: String) {
        let msg = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(msg.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func sendChunk(conn: NWConnection, data: Data, isFinal: Bool) async -> Bool {
        await withCheckedContinuation { cont in
            let ctx: NWConnection.ContentContext = isFinal ? .finalMessage : .defaultMessage
            conn.send(content: data, contentContext: ctx, isComplete: isFinal, completion: .contentProcessed { err in
                cont.resume(returning: err == nil)
            })
        }
    }
}

// MARK: - Poster Disk + Memory Cache

final class PosterCache {
    static let shared = PosterCache()
    private let mem = NSCache<NSString, UIImage>()
    private let session: URLSession

    private init() {
        mem.totalCostLimit = 16 * 1024 * 1024
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        self.session = URLSession(configuration: cfg)
    }

    func image(for urlStr: String) async -> UIImage? {
        guard !urlStr.isEmpty else { return nil }
        let key = ByteUtils.hex(ByteUtils.sha256(ByteUtils.utf8(urlStr)))
        if let hit = mem.object(forKey: key as NSString) { return hit }
        let diskUrl = RedfruitStore.postersDir.appendingPathComponent("\(key).img")
        if let d = try? Data(contentsOf: diskUrl), let img = UIImage(data: d) {
            mem.setObject(img, forKey: key as NSString, cost: d.count)
            return img
        }
        guard let u = URL(string: urlStr.hasPrefix("http://") ? "https://" + urlStr.dropFirst(7) : urlStr) else { return nil }
        var req = URLRequest(url: u)
        req.setValue(DeviceProfile.uaWebView, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let img = UIImage(data: data) else { return nil }
        try? data.write(to: diskUrl, options: .atomic)
        mem.setObject(img, forKey: key as NSString, cost: data.count)
        return img
    }
}
