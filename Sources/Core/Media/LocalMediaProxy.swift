import Foundation
import AVFoundation
import UniformTypeIdentifiers
import UIKit

/// Native iOS AVAssetResourceLoaderDelegate backed by MediaStreamSource.
/// Avoids local TCP loopback sockets (NWListener) which can stall under iOS/LiveContainer sandboxes.
final class RedfruitResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let scheme = "redfruit-media"

    private let source: MediaStreamSource
    private let queue = DispatchQueue(label: "com.redfruit.media.loader", qos: .userInitiated)
    private let lock = NSLock()
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var isClosed = false

    init(source: MediaStreamSource) {
        self.source = source
        super.init()
    }

    func makeAsset(token: String) -> AVURLAsset {
        let url = URL(string: "\(Self.scheme)://media/\(token).mp4")!
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func close() {
        lock.lock()
        isClosed = true
        let tasks = activeTasks.values
        activeTasks.removeAll()
        lock.unlock()
        for t in tasks { t.cancel() }
        source.close()
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        lock.lock()
        let closed = isClosed
        lock.unlock()
        guard !closed else {
            loadingRequest.finishLoading(with: NSError(domain: "RedfruitResourceLoader", code: -1, userInfo: [NSLocalizedDescriptionKey: "播放器已关闭"]))
            return true
        }

        let total = source.totalSize
        guard total > 0 else {
            loadingRequest.finishLoading(with: NSError(domain: "RedfruitResourceLoader", code: -2, userInfo: [NSLocalizedDescriptionKey: "媒体大小无效"]))
            return true
        }

        if let info = loadingRequest.contentInformationRequest {
            info.contentType = UTType.mpeg4Movie.identifier
            info.contentLength = total
            info.isByteRangeAccessSupported = true
        }

        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }

        let reqId = ObjectIdentifier(loadingRequest)
        let startOffset = dataRequest.currentOffset > 0 ? dataRequest.currentOffset : dataRequest.requestedOffset
        let endOffset: Int64
        if dataRequest.requestsAllDataToEndOfResource {
            endOffset = total - 1
        } else {
            let reqLen = Int64(dataRequest.requestedLength)
            guard reqLen > 0 else {
                loadingRequest.finishLoading()
                return true
            }
            endOffset = min(total - 1, dataRequest.requestedOffset + reqLen - 1)
        }

        guard startOffset >= 0 && startOffset <= endOffset && endOffset < total else {
            loadingRequest.finishLoading(with: NSError(domain: "RedfruitResourceLoader", code: 416, userInfo: [NSLocalizedDescriptionKey: "请求区间越界"]))
            return true
        }

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self = self else { return }
            defer {
                self.lock.lock()
                self.activeTasks.removeValue(forKey: reqId)
                self.lock.unlock()
            }
            var cursor = startOffset
            let chunkMax = 65536
            while cursor <= endOffset {
                if Task.isCancelled || loadingRequest.isCancelled { return }
                let want = Int(min(Int64(chunkMax), endOffset - cursor + 1))
                do {
                    let bytes = try await self.source.readAt(position: cursor, length: want)
                    if Task.isCancelled || loadingRequest.isCancelled { return }
                    if bytes.isEmpty {
                        self.queue.async {
                            if !loadingRequest.isCancelled {
                                loadingRequest.finishLoading(with: NSError(domain: "RedfruitResourceLoader", code: -3, userInfo: [NSLocalizedDescriptionKey: "媒体流提前结束"]))
                            }
                        }
                        return
                    }
                    cursor += Int64(bytes.count)
                    let payload = Data(bytes)
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        self.queue.async {
                            if !loadingRequest.isCancelled {
                                dataRequest.respond(with: payload)
                            }
                            cont.resume()
                        }
                    }
                } catch {
                    if Task.isCancelled || loadingRequest.isCancelled { return }
                    self.queue.async {
                        if !loadingRequest.isCancelled {
                            loadingRequest.finishLoading(with: error)
                        }
                    }
                    return
                }
            }
            self.queue.async {
                if !loadingRequest.isCancelled {
                    loadingRequest.finishLoading()
                }
            }
        }

        lock.lock()
        activeTasks[reqId] = task
        lock.unlock()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let reqId = ObjectIdentifier(loadingRequest)
        lock.lock()
        let task = activeTasks.removeValue(forKey: reqId)
        lock.unlock()
        task?.cancel()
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
