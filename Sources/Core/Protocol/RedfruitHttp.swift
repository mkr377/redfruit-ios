import Foundation

final class RedfruitHttp {
    static let responseLimit = 8 * 1024 * 1024

    struct Resp {
        let status: Int
        let headers: [String: [String]]
        let body: [UInt8]

        var text: String { ByteUtils.str(body) }

        func header(_ name: String) -> String {
            let low = name.lowercased()
            for (k, vals) in headers where k.lowercased() == low {
                return vals.first ?? ""
            }
            return ""
        }

        func headerValues(_ name: String) -> [String] {
            let low = name.lowercased()
            for (k, vals) in headers where k.lowercased() == low {
                return vals
            }
            return []
        }

        var stopsRetry: Bool {
            status == 401 || status == 403 || status == 429 || !header("retry-after").isEmpty
        }

        var retryAfterSeconds: Int {
            let raw = header("retry-after").trimmingCharacters(in: .whitespacesAndNewlines)
            if let s = Int(raw), s > 0 { return min(s, 3600) }
            return 300
        }
    }

    enum PlaybackClassification {
        case rejected, httpError, empty, unexpected, jsonCandidate
    }

    static func classifyPlayback(_ resp: Resp) -> PlaybackClassification {
        if resp.stopsRetry { return .rejected }
        if resp.status != 200 { return .httpError }
        var txt = resp.text
        if txt.hasPrefix("\u{feff}") { txt.removeFirst() }
        let trimmed = txt.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .empty }
        if !trimmed.hasPrefix("{") { return .unexpected }
        return .jsonCandidate
    }

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 35
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: NoRedirectDelegate.shared, delegateQueue: nil)
    }()

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        static let shared = NoRedirectDelegate()
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func assertHost(_ urlStr: String, allowed: [String]) throws {
        guard let url = URL(string: urlStr),
              url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.fragment == nil,
              (url.port == nil || url.port == 443),
              let host = url.host?.lowercased() else {
            throw NSError(domain: "RedfruitHttp", code: 1, userInfo: [NSLocalizedDescriptionKey: "不受支持的请求地址"])
        }
        let ok = allowed.contains { a in
            let low = a.lowercased()
            return host == low || host.hasSuffix("." + low)
        }
        guard ok else {
            throw NSError(domain: "RedfruitHttp", code: 2, userInfo: [NSLocalizedDescriptionKey: "域名不在允许列表: \(host)"])
        }
    }

    static func request(
        url: String,
        headers: [String: String],
        body: [UInt8]? = nil,
        timeoutSeconds: TimeInterval = 20
    ) async throws -> Resp {
        guard let u = URL(string: url) else {
            throw NSError(domain: "RedfruitHttp", code: 3, userInfo: [NSLocalizedDescriptionKey: "无效 URL"])
        }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSeconds)
        req.httpMethod = body == nil ? "GET" : "POST"
        if let body = body { req.httpBody = Data(body) }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

        let (data, rawResp) = try await session.data(for: req)
        guard let http = rawResp as? HTTPURLResponse else {
            throw NSError(domain: "RedfruitHttp", code: 4, userInfo: [NSLocalizedDescriptionKey: "非 HTTP 响应"])
        }
        guard data.count <= responseLimit else {
            throw NSError(domain: "RedfruitHttp", code: 5, userInfo: [NSLocalizedDescriptionKey: "响应体过大"])
        }
        var headerMap = [String: [String]]()
        for (k, v) in http.allHeaderFields {
            let ks = "\(k)".lowercased()
            let vs = "\(v)"
            headerMap[ks, default: []].append(vs)
        }
        var bytes = Array(data)
        if let ce = headerMap["content-encoding"]?.first?.lowercased(), ce.contains("gzip"),
           bytes.count >= 2, bytes[0] == 0x1f, bytes[1] == 0x8b {
            if let unzipped = try? ByteUtils.gunzip(bytes, maxOutput: responseLimit) {
                bytes = unzipped
            }
        }
        return Resp(status: http.statusCode, headers: headerMap, body: bytes)
    }

    static func parseSetCookies(from resp: Resp) -> [String: String] {
        var out = [String: String]()
        let skipAttrs = Set(["path", "domain", "expires", "max-age", "samesite", "priority", "secure", "httponly"])
        for line in resp.headerValues("set-cookie") {
            // URLSession merges multiple Set-Cookie headers with ", "; split carefully before attribute pairs.
            let segments = splitSetCookieHeader(line)
            for seg in segments {
                let firstPart = seg.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
                guard let eq = firstPart.firstIndex(of: "=") else { continue }
                let name = firstPart[..<eq].trimmingCharacters(in: .whitespacesAndNewlines)
                let val = firstPart[firstPart.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, name.count <= 80, !skipAttrs.contains(name.lowercased()) else { continue }
                let valid = name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" }
                if valid { out[name] = val }
            }
        }
        return out
    }

    private static func splitSetCookieHeader(_ header: String) -> [String] {
        // Handle Expires=Thu, 01 Jan 1970 ... without splitting on weekday comma
        var results = [String]()
        var current = ""
        let parts = header.components(separatedBy: ", ")
        for p in parts {
            if current.isEmpty {
                current = p
            } else {
                // If p looks like a new cookie (contains '=' before ';' and doesn't start with a day/month)
                let head = p.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
                if head.contains("=") && !head.lowercased().hasPrefix("expires=") {
                    results.append(current)
                    current = p
                } else {
                    current += ", " + p
                }
            }
        }
        if !current.isEmpty { results.append(current) }
        return results
    }
}
