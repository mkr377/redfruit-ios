import Foundation
import CommonCrypto
import zlib

enum ByteUtils {
    static func utf8(_ s: String) -> [UInt8] {
        Array(s.utf8)
    }

    static func str(_ bytes: [UInt8]) -> String {
        String(decoding: bytes, as: UTF8.self)
    }

    static func cat(_ parts: [UInt8]...) -> [UInt8] {
        var total = 0
        for p in parts { total += p.count }
        var out = [UInt8]()
        out.reserveCapacity(total)
        for p in parts { out.append(contentsOf: p) }
        return out
    }

    static func le32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 24) & 0xff)]
    }

    static func le32(_ v: Int64) -> [UInt8] {
        le32(UInt32(truncatingIfNeeded: v))
    }

    static func be32(_ v: UInt32) -> [UInt8] {
        [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
    }

    static func be32(_ v: Int64) -> [UInt8] {
        be32(UInt32(truncatingIfNeeded: v))
    }

    static func wrLE32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
        b[o] = UInt8(v & 0xff)
        b[o + 1] = UInt8((v >> 8) & 0xff)
        b[o + 2] = UInt8((v >> 16) & 0xff)
        b[o + 3] = UInt8((v >> 24) & 0xff)
    }

    static func wrBE32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
        b[o] = UInt8((v >> 24) & 0xff)
        b[o + 1] = UInt8((v >> 16) & 0xff)
        b[o + 2] = UInt8((v >> 8) & 0xff)
        b[o + 3] = UInt8(v & 0xff)
    }

    static func rdLE32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }

    static func rdLE32Signed(_ b: [UInt8], _ o: Int) -> Int32 {
        Int32(bitPattern: rdLE32(b, o))
    }

    static func rdBE32(_ b: [UInt8], _ o: Int) -> UInt32 {
        (UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3])
    }

    static func rdBE64(_ b: [UInt8], _ o: Int) -> UInt64 {
        (UInt64(rdBE32(b, o)) << 32) | UInt64(rdBE32(b, o + 4))
    }

    private static let hexChars: [UInt8] = Array("0123456789abcdef".utf8)

    static func hex(_ b: [UInt8]) -> String {
        var out = [UInt8](repeating: 0, count: b.count * 2)
        for i in 0..<b.count {
            out[i * 2] = hexChars[Int((b[i] >> 4) & 0xf)]
            out[i * 2 + 1] = hexChars[Int(b[i] & 0xf)]
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func hexUp(_ b: [UInt8]) -> String {
        hex(b).uppercased()
    }

    static func unhex(_ s: String) -> [UInt8] {
        let chars = Array(s.utf8)
        precondition(chars.count % 2 == 0, "hex length")
        var out = [UInt8](repeating: 0, count: chars.count / 2)
        for i in 0..<out.count {
            out[i] = (hexDigit(chars[i * 2]) << 4) | hexDigit(chars[i * 2 + 1])
        }
        return out
    }

    private static func hexDigit(_ c: UInt8) -> UInt8 {
        if c >= 48 && c <= 57 { return c - 48 }
        if c >= 97 && c <= 102 { return c - 97 + 10 }
        if c >= 65 && c <= 70 { return c - 65 + 10 }
        fatalError("Invalid hex digit: \(c)")
    }

    static func slice(_ b: [UInt8], _ from: Int, _ to: Int) -> [UInt8] {
        let lo = max(0, from)
        let hi = min(b.count, to)
        guard hi > lo else { return [] }
        return Array(b[lo..<hi])
    }

    static func base64Encode(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
    }

    static func base64Decode(_ s: String) -> [UInt8]? {
        guard let d = Data(base64Encoded: s, options: .ignoreUnknownCharacters) else { return nil }
        return Array(d)
    }

    static func randomBytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            for i in 0..<count { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes
    }

    // MARK: - Hashes

    static func md5(_ data: [UInt8]) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { buf in
            _ = CC_MD5(buf.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest
    }

    static func sha256(_ data: [UInt8]) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { buf in
            _ = CC_SHA256(buf.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest
    }

    static func sha512(_ data: [UInt8]) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
        data.withUnsafeBytes { buf in
            _ = CC_SHA512(buf.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest
    }

    // MARK: - AES

    static func aesCbcEncrypt(key: [UInt8], iv: [UInt8], data: [UInt8], pkcs7: Bool = true) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var outLen = 0
        let options: CCOptions = pkcs7 ? CCOptions(kCCOptionPKCS7Padding) : 0
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            options,
                            keyPtr.baseAddress, key.count,
                            ivPtr.baseAddress,
                            inPtr.baseAddress, data.count,
                            outPtr.baseAddress, outPtr.count,
                            &outLen
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw NSError(domain: "RedfruitCrypto", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "AES-CBC encrypt failed: \(status)"])
        }
        return Array(out.prefix(outLen))
    }

    static func aesCbcDecrypt(key: [UInt8], iv: [UInt8], data: [UInt8], pkcs7: Bool = true) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var outLen = 0
        let options: CCOptions = pkcs7 ? CCOptions(kCCOptionPKCS7Padding) : 0
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            options,
                            keyPtr.baseAddress, key.count,
                            ivPtr.baseAddress,
                            inPtr.baseAddress, data.count,
                            outPtr.baseAddress, outPtr.count,
                            &outLen
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw NSError(domain: "RedfruitCrypto", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "AES-CBC decrypt failed: \(status)"])
        }
        return Array(out.prefix(outLen))
    }

    static func aesCtrCrypt(key: [UInt8], iv: [UInt8], data: [UInt8]) throws -> [UInt8] {
        if data.isEmpty { return [] }
        var cryptor: CCCryptorRef?
        let createStatus = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                CCCryptorCreateWithMode(
                    CCOperation(kCCDecrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivPtr.baseAddress,
                    keyPtr.baseAddress,
                    key.count,
                    nil, 0, 0,
                    CCModeOptions(kCCModeOptionCTR_BE),
                    &cryptor
                )
            }
        }
        guard createStatus == kCCSuccess, let ref = cryptor else {
            throw NSError(domain: "RedfruitCrypto", code: Int(createStatus), userInfo: [NSLocalizedDescriptionKey: "AES-CTR init failed: \(createStatus)"])
        }
        defer { CCCryptorRelease(ref) }
        var out = [UInt8](repeating: 0, count: data.count)
        var moved = 0
        let updateStatus = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                CCCryptorUpdate(ref, inPtr.baseAddress, data.count, outPtr.baseAddress, outPtr.count, &moved)
            }
        }
        guard updateStatus == kCCSuccess else {
            throw NSError(domain: "RedfruitCrypto", code: Int(updateStatus), userInfo: [NSLocalizedDescriptionKey: "AES-CTR update failed: \(updateStatus)"])
        }
        return Array(out.prefix(moved))
    }

    // MARK: - Compression (zlib)

    static func crc32(_ input: [UInt8]) -> UInt32 {
        let initial = zlib.crc32(0, nil, 0)
        if input.isEmpty { return UInt32(initial) }
        let value = input.withUnsafeBytes { buf -> uLong in
            guard let base = buf.bindMemory(to: Bytef.self).baseAddress else { return initial }
            return zlib.crc32(initial, base, uInt(input.count))
        }
        return UInt32(truncatingIfNeeded: value)
    }

    static func deflateRaw(_ input: [UInt8], level: Int32 = 9) -> [UInt8] {
        deflateImpl(input, level: level, windowBits: -MAX_WBITS)
    }

    static func deflateZlib(_ input: [UInt8], level: Int32 = Z_DEFAULT_COMPRESSION) -> [UInt8] {
        deflateImpl(input, level: level, windowBits: MAX_WBITS)
    }

    private static func deflateImpl(_ input: [UInt8], level: Int32, windowBits: Int32) -> [UInt8] {
        var stream = z_stream()
        let initRes = deflateInit2_(&stream, level, Z_DEFLATED, windowBits, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initRes == Z_OK else { return [] }
        defer { deflateEnd(&stream) }
        var output = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 8192)
        let chunkSize = chunk.count
        input.withUnsafeBytes { inBuf in
            stream.next_in = UnsafeMutablePointer(mutating: inBuf.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)
            var status: Int32 = Z_OK
            while status == Z_OK {
                var produced = 0
                chunk.withUnsafeMutableBytes { outBuf in
                    stream.next_out = outBuf.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = zlib.deflate(&stream, Z_FINISH)
                    produced = chunkSize - Int(stream.avail_out)
                }
                if produced > 0 {
                    output.append(contentsOf: chunk[0..<produced])
                }
            }
        }
        return output
    }

    static func inflateZlib(_ input: [UInt8], maxOutput: Int = 16 * 1024 * 1024) throws -> [UInt8] {
        try inflateImpl(input, windowBits: MAX_WBITS, maxOutput: maxOutput)
    }

    static func gunzip(_ input: [UInt8], maxOutput: Int = 16 * 1024 * 1024) throws -> [UInt8] {
        try inflateImpl(input, windowBits: MAX_WBITS + 32, maxOutput: maxOutput)
    }

    private static func inflateImpl(_ input: [UInt8], windowBits: Int32, maxOutput: Int) throws -> [UInt8] {
        if input.isEmpty { return [] }
        var stream = z_stream()
        let initRes = inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initRes == Z_OK else {
            throw NSError(domain: "RedfruitZlib", code: Int(initRes), userInfo: [NSLocalizedDescriptionKey: "inflateInit2 failed: \(initRes)"])
        }
        defer { inflateEnd(&stream) }
        var output = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 16384)
        let chunkSize = chunk.count
        var finalStatus: Int32 = Z_OK
        try input.withUnsafeBytes { inBuf in
            stream.next_in = UnsafeMutablePointer(mutating: inBuf.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)
            while true {
                var produced = 0
                chunk.withUnsafeMutableBytes { outBuf in
                    stream.next_out = outBuf.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    finalStatus = zlib.inflate(&stream, Z_NO_FLUSH)
                    produced = chunkSize - Int(stream.avail_out)
                }
                if produced > 0 {
                    if output.count + produced > maxOutput {
                        throw NSError(domain: "RedfruitZlib", code: -2, userInfo: [NSLocalizedDescriptionKey: "Decompressed size exceeds limit"])
                    }
                    output.append(contentsOf: chunk[0..<produced])
                }
                if finalStatus == Z_STREAM_END { break }
                if finalStatus != Z_OK {
                    throw NSError(domain: "RedfruitZlib", code: Int(finalStatus), userInfo: [NSLocalizedDescriptionKey: "inflate failed: \(finalStatus)"])
                }
                if stream.avail_in == 0 && produced == 0 { break }
            }
        }
        return output
    }

    /// Fixed-header gzip (level 9, mtime=0, os=0), matching U.gzip in Android.
    static func gzip(_ input: [UInt8]) -> [UInt8] {
        let body = deflateRaw(input, level: 9)
        let crc = crc32(input)
        var out = [UInt8]()
        out.reserveCapacity(body.count + 18)
        out.append(contentsOf: [0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        out.append(contentsOf: body)
        out.append(contentsOf: le32(crc))
        out.append(contentsOf: le32(UInt32(truncatingIfNeeded: input.count)))
        return out
    }

    /// Standard gzip with Unix OS byte (b[9] = 3), matching PlayerPlayback.gzip.
    static func gzipUnix(_ input: [UInt8]) -> [UInt8] {
        var out = gzip(input)
        if out.count > 9 { out[9] = 3 }
        return out
    }
}
