import Foundation

enum FallbackUrl {
    static let salt: [UInt8] = ByteUtils.unhex(
        "4dd4c2e6b83162090e52b3c7a6733ba41cb2462b829ab58a196b39db5717" +
        "7524f49baf7f08e8d68d26a72e37c1a95a2f1f05a51892aef2949732b62a38aadd58"
    )

    static func decode(envelope: String, seed: String) throws -> String {
        guard envelope.count <= 16384, seed.count <= 1024,
              let raw = ByteUtils.base64Decode(envelope),
              raw.count >= 20, raw.count <= 8192,
              raw[0] == 0xa8, raw[2] == 1, raw[3] == 0,
              let seedBytes = ByteUtils.base64Decode(seed) else {
            throw NSError(domain: "FallbackUrl", code: 1, userInfo: [NSLocalizedDescriptionKey: "fallback 视频地址无效"])
        }
        let first = ByteUtils.sha512(seedBytes)
        let material = ByteUtils.sha512(ByteUtils.cat(first, salt))
        let length = ((raw.count - 4) / 16) * 16
        guard length > 0 else {
            throw NSError(domain: "FallbackUrl", code: 2, userInfo: [NSLocalizedDescriptionKey: "fallback 视频地址内容无效"])
        }
        let plain = try ByteUtils.aesCbcDecrypt(
            key: ByteUtils.slice(material, 0, 16),
            iv: ByteUtils.slice(material, 16, 32),
            data: ByteUtils.slice(raw, 4, 4 + length),
            pkcs7: true
        )
        var decoded = ByteUtils.str(plain)
        while decoded.last == "\0" { decoded.removeLast() }
        guard let url = URL(string: decoded),
              url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.fragment == nil,
              (url.port == nil || url.port == 443),
              let host = url.host?.lowercased(),
              (host == "qznovelvod.com" || host.hasSuffix(".qznovelvod.com")) else {
            throw NSError(domain: "FallbackUrl", code: 3, userInfo: [NSLocalizedDescriptionKey: "fallback 媒体域名不受支持"])
        }
        return decoded
    }
}
