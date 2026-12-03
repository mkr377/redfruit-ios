import Foundation
import AVFoundation
import UIKit

/// Mirrors Android `FirstFrames.java`:
/// Captures actual decoded first frame from AVAsset (never uses poster stills)
/// and caches up to 40 JPEG thumbnails on disk + 8MB in memory.
final class FirstFrameCache {
    static let shared = FirstFrameCache()

    private let mem = NSCache<NSString, UIImage>()
    private let dir: URL

    private init() {
        mem.totalCostLimit = 8 * 1024 * 1024
        dir = RedfruitStore.cacheRoot.appendingPathComponent("first_frames", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func fileUrl(seriesId: String, vid: String) -> URL {
        let key = ByteUtils.hex(ByteUtils.sha256(ByteUtils.utf8("\(seriesId):\(vid)")))
        return dir.appendingPathComponent("\(key).jpg")
    }

    func cachedImage(seriesId: String, vid: String) -> UIImage? {
        guard !seriesId.isEmpty else { return nil }
        let memKey = "\(seriesId):\(vid)" as NSString
        if let hit = mem.object(forKey: memKey) { return hit }
        let url = fileUrl(seriesId: seriesId, vid: vid)
        if let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
            mem.setObject(img, forKey: memKey, cost: data.count)
            return img
        }
        return nil
    }

    func capture(asset: AVAsset, seriesId: String, vid: String) {
        guard !seriesId.isEmpty, !vid.isEmpty else { return }
        let url = fileUrl(seriesId: seriesId, vid: vid)
        if FileManager.default.fileExists(atPath: url.path) { return }

        Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 360, height: 640)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
            do {
                let cg = try gen.copyCGImage(at: .zero, actualTime: nil)
                let ui = UIImage(cgImage: cg)
                if let jpeg = ui.jpegData(compressionQuality: 0.82) {
                    try? jpeg.write(to: url, options: .atomic)
                    let memKey = "\(seriesId):\(vid)" as NSString
                    self.mem.setObject(ui, forKey: memKey, cost: jpeg.count)
                    self.pruneOldFiles()
                }
            } catch {}
        }
    }

    func generateSeekThumbnail(asset: AVAsset, atSeconds sec: Double) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 180, height: 320)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 1.0, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 1.0, preferredTimescale: 600)
            let time = CMTime(seconds: max(0, sec), preferredTimescale: 600)
            guard let cg = try? gen.copyCGImage(at: time, actualTime: nil) else { return nil }
            return UIImage(cgImage: cg)
        }.value
    }

    private func pruneOldFiles() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]),
              urls.count > 40 else { return }
        let sorted = urls.sorted {
            let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return d0 < d1
        }
        for u in sorted.prefix(urls.count - 40) {
            try? fm.removeItem(at: u)
        }
    }
}
