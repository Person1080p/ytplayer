import Foundation
import YTPCore

/// A resource the phone's cast server may serve: only what was registered for the songs being cast.
public enum CastServedResource: Hashable, Sendable {
    case file(URL, mime: String)
    case proxy(URL, headers: [String: String], mime: String)

    public var mime: String {
        switch self {
        case .file(_, let m), .proxy(_, _, let m): return m
        }
    }
}

/// One parsed HTTP/1.1 request head.
public struct CastHTTPRequest: Equatable, Sendable {
    public var method: String
    /// The path without the query.
    public var path: String
    /// Header names lowercased.
    public var headers: [String: String]

    public init(method: String, path: String, headers: [String: String] = [:]) {
        self.method = method; self.path = path; self.headers = headers
    }
}

public enum CastHTTPParser {
    /// Request heads larger than this are refused (a receiver sends a few hundred bytes).
    public static let maxHead = 16 * 1024

    /// The offset just past the blank line that ends the head, nil while it hasn't arrived.
    public static func headEnd(in data: Data) -> Int? {
        let bytes = [UInt8](data.prefix(maxHead + 4))
        guard bytes.count >= 4 else { return nil }
        for i in 0...(bytes.count - 4) where bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10 {
            return i + 4
        }
        return nil
    }

    /// Parses `METHOD target HTTP/1.x` and the header lines. nil for anything malformed.
    public static func parse(_ head: Data) -> CastHTTPRequest? {
        guard let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) else { return nil }
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let first = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard first.count == 3, first[2].hasPrefix("HTTP/1.") else { return nil }
        let method = String(first[0]).uppercased()
        var target = String(first[1])
        if let q = target.firstIndex(of: "?") { target = String(target[..<q]) }
        guard target.hasPrefix("/") else { return nil }
        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            headers[name] = value
        }
        return CastHTTPRequest(method: method, path: target, headers: headers)
    }
}

/// The byte range a request asks for, resolved against the file's length.
public enum CastByteRange: Equatable, Sendable {
    /// No (usable) Range header: the whole body, 200.
    case full
    /// 206 with this inclusive range.
    case partial(ClosedRange<Int64>)
    /// 416.
    case unsatisfiable

    /// `bytes=a-b`, `bytes=a-` and the suffix form `bytes=-n`. Multi-range and other units are ignored (a full 200
    /// response is a valid answer to them).
    public static func resolve(_ header: String?, total: Int64) -> CastByteRange {
        guard let header else { return .full }
        let h = header.trimmingCharacters(in: .whitespaces)
        guard h.lowercased().hasPrefix("bytes=") else { return .full }
        let spec = h.dropFirst("bytes=".count).trimmingCharacters(in: .whitespaces)
        guard !spec.contains(",") else { return .full }
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard parts.count == 2 else { return .full }
        if parts[0].isEmpty {
            // Suffix: the last n bytes.
            guard let n = Int64(parts[1]) else { return .full }
            guard n > 0, total > 0 else { return .unsatisfiable }
            return .partial(max(0, total - n)...(total - 1))
        }
        guard let start = Int64(parts[0]), start >= 0 else { return .full }
        guard start < total else { return .unsatisfiable }
        if parts[1].isEmpty { return .partial(start...(total - 1)) }
        guard let end = Int64(parts[1]), end >= start else { return .full }
        return .partial(start...min(end, total - 1))
    }
}

/// Which peers may talk to the cast server: the local network only (private, link-local, loopback, IPv6 ULA).
public enum CastPeerPolicy {
    public static func isLAN(_ host: String) -> Bool {
        var h = host.lowercased()
        if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }  // fe80::1%en0
        if h.hasPrefix("::ffff:"), h.contains(".") { h = String(h.dropFirst("::ffff:".count)) }
        if h.contains(":") {
            if h == "::1" { return true }
            guard let first = h.split(separator: ":", omittingEmptySubsequences: false).first,
                  let word = UInt16(first, radix: 16) else { return false }
            return word & 0xffc0 == 0xfe80 || word & 0xfe00 == 0xfc00
        }
        let o = h.split(separator: ".").compactMap { Int($0) }
        guard o.count == 4, o.allSatisfy({ (0...255).contains($0) }) else { return false }
        return o[0] == 10 || o[0] == 127 || (o[0] == 192 && o[1] == 168) || (o[0] == 172 && (16...31).contains(o[1]))
            || (o[0] == 169 && o[1] == 254)
    }
}

/// Unguessable per-song URL tokens → the resources they may fetch. Lock-protected: the server's connections read it
/// from their own queue while the player registers songs on the main actor.
public final class CastTokenRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var byToken: [String: CastServedResource] = [:]
    private let random: any RandomSource

    public init(random: any RandomSource = SystemRandom()) {
        self.random = random
    }

    /// 128 random bits as 32 lowercase hex digits.
    public static func makeToken(_ random: any RandomSource) -> String {
        let a = random.nextUInt64(), b = random.nextUInt64()
        return hex(a) + hex(b)
    }

    private static func hex(_ v: UInt64) -> String {
        let s = String(v, radix: 16)
        return String(repeating: "0", count: 16 - s.count) + s
    }

    /// Registers a resource and returns its path (`/cast/<token>/<name>`; the name only gives the receiver an
    /// extension to look at).
    public func register(_ resource: CastServedResource, name: String) -> String {
        let token = Self.makeToken(random)
        lock.lock()
        byToken[token] = resource
        lock.unlock()
        let safe = name.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" ? String($0) : "_" }.joined()
        return "/cast/\(token)/\(safe.isEmpty ? "media" : String(safe.prefix(60)))"
    }

    /// The resource for a request path, nil for anything not registered.
    public func resource(forPath path: String) -> CastServedResource? {
        guard let token = Self.token(inPath: path) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return byToken[token]
    }

    /// Forgets every token whose path isn't in `paths` (songs that left the cast queue).
    public func retain(onlyPaths paths: Set<String>) {
        let keep = Set(paths.compactMap(Self.token(inPath:)))
        lock.lock()
        byToken = byToken.filter { keep.contains($0.key) }
        lock.unlock()
    }

    public func removeAll() {
        lock.lock()
        byToken = [:]
        lock.unlock()
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return byToken.count
    }

    static func token(inPath path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == "cast" else { return nil }
        let t = String(parts[1])
        guard t.count == 32, t.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        return t
    }
}

/// What the cast server does with one request (pure: the iOS server only performs it).
public enum CastHTTPDecision: Equatable, Sendable {
    /// Send `range` (or the whole file) of a local file.
    case file(URL, mime: String, range: CastByteRange, total: Int64, headOnly: Bool)
    /// Fetch the URL (passing the Range header on) and relay the answer.
    case proxy(URL, headers: [String: String], mime: String, range: String?, headOnly: Bool)
    case error(status: Int)
}

public enum CastHTTPRouter {
    /// `fileSize` returns nil for a file that can't be read.
    public static func decide(_ req: CastHTTPRequest, peer: String, registry: CastTokenRegistry,
                              fileSize: (URL) -> Int64?) -> CastHTTPDecision {
        guard CastPeerPolicy.isLAN(peer) else { return .error(status: 403) }
        guard req.method == "GET" || req.method == "HEAD" else { return .error(status: 405) }
        guard let resource = registry.resource(forPath: req.path) else { return .error(status: 404) }
        let headOnly = req.method == "HEAD"
        switch resource {
        case .file(let url, let mime):
            guard let total = fileSize(url) else { return .error(status: 404) }
            return .file(url, mime: mime, range: CastByteRange.resolve(req.headers["range"], total: total), total: total, headOnly: headOnly)
        case .proxy(let url, let headers, let mime):
            return .proxy(url, headers: headers, mime: mime, range: req.headers["range"], headOnly: headOnly)
        }
    }

    /// The status line and headers for a file answer.
    public static func fileHead(mime: String, range: CastByteRange, total: Int64) -> (status: Int, headers: [(String, String)]) {
        var h: [(String, String)] = [("Content-Type", mime), ("Accept-Ranges", "bytes")]
        switch range {
        case .full:
            h.append(("Content-Length", String(total)))
            return (200, h + commonHeaders)
        case .partial(let r):
            h.append(("Content-Length", String(r.upperBound - r.lowerBound + 1)))
            h.append(("Content-Range", "bytes \(r.lowerBound)-\(r.upperBound)/\(total)"))
            return (206, h + commonHeaders)
        case .unsatisfiable:
            return (416, [("Content-Range", "bytes */\(total)"), ("Content-Length", "0")] + commonHeaders)
        }
    }

    /// Receivers load media from a web page (CORS for HLS/MSE players); nothing is cached in between.
    public static let commonHeaders: [(String, String)] = [("Access-Control-Allow-Origin", "*"), ("Cache-Control", "no-store"),
                                                    ("Connection", "close")]

    public static func head(status: Int, headers: [(String, String)]) -> Data {
        var s = "HTTP/1.1 \(status) \(reason(status))\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        s += "\r\n"
        return Data(s.utf8)
    }

    public static func errorHead(_ status: Int) -> Data {
        head(status: status, headers: [("Content-Length", "0")] + commonHeaders)
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 416: return "Range Not Satisfiable"
        case 502: return "Bad Gateway"
        default: return "Error"
        }
    }
}
