import Foundation

/// Pure HTTP routing and header formatting for the in-process loopback HLS server (`LocalStreamServer`).
///
/// AVPlayer treats progressive fragmented MP4 (`moov` with empty sample tables + `sidx` + `moof`/`mdat`) as non-streamable
/// and walks every `moof` box to EOF before reaching `readyToPlay` (downloading 98–100% of the song before playing).
/// Serving the file's `sidx` as a local VOD HLS playlist (`#EXT-X-BYTERANGE` into `audio.m4a`) over `127.0.0.1` lets
/// AVPlayer start playing as soon as the first ~10 s fragment (~160 KB) arrives while the chunk downloader continues
/// filling the cache `.part` file in the background.
public enum LocalStreamRoute: Equatable, Sendable {
    /// `GET`/`HEAD /s/<token>/index.m3u8`
    case playlist(token: String, headOnly: Bool)
    /// `GET`/`HEAD /s/<token>/audio.m4a`
    case media(token: String, rangeHeader: String?, headOnly: Bool)
    case error(status: Int)
}

public enum LocalStreamHTTP {
    /// Parses one HTTP request targeting the loopback stream server. Only loopback peers and `GET`/`HEAD` are allowed.
    public static func route(_ req: CastHTTPRequest, peer: String) -> LocalStreamRoute {
        guard isLoopback(peer) else { return .error(status: 403) }
        guard req.method == "GET" || req.method == "HEAD" else { return .error(status: 405) }
        let parts = req.path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count == 3, parts[0] == "s" else { return .error(status: 404) }
        let token = String(parts[1])
        guard !token.isEmpty, token.count <= 64,
              token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            return .error(status: 404)
        }
        let headOnly = req.method == "HEAD"
        switch parts[2] {
        case "index.m3u8":
            return .playlist(token: token, headOnly: headOnly)
        case "audio.m4a":
            return .media(token: token, rangeHeader: req.headers["range"], headOnly: headOnly)
        default:
            return .error(status: 404)
        }
    }

    public static func isLoopback(_ host: String) -> Bool {
        var h = host.lowercased()
        if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }
        if h.hasPrefix("::ffff:") { h = String(h.dropFirst("::ffff:".count)) }
        return h == "127.0.0.1" || h == "::1" || h == "localhost"
    }

    public static let commonHeaders: [(String, String)] = [
        ("Cache-Control", "no-store"),
        ("Connection", "close"),
    ]

    public static func playlistHead(length: Int) -> Data {
        CastHTTPRouter.head(status: 200, headers: [
            ("Content-Type", "application/vnd.apple.mpegurl"),
            ("Content-Length", String(length)),
        ] + commonHeaders)
    }

    public static func redirectHead(location: String) -> Data {
        var s = "HTTP/1.1 302 Found\r\n"
        for (k, v) in [("Location", location), ("Content-Length", "0")] + commonHeaders {
            s += "\(k): \(v)\r\n"
        }
        s += "\r\n"
        return Data(s.utf8)
    }

    public static func mediaHead(mime: String, range: CastByteRange, total: Int64) -> (status: Int, data: Data) {
        var h: [(String, String)] = [("Content-Type", mime), ("Accept-Ranges", "bytes")]
        switch range {
        case .full:
            h.append(("Content-Length", String(total)))
            return (200, CastHTTPRouter.head(status: 200, headers: h + commonHeaders))
        case .partial(let r):
            h.append(("Content-Length", String(r.upperBound - r.lowerBound + 1)))
            h.append(("Content-Range", "bytes \(r.lowerBound)-\(r.upperBound)/\(total)"))
            return (206, CastHTTPRouter.head(status: 206, headers: h + commonHeaders))
        case .unsatisfiable:
            return (416, CastHTTPRouter.head(status: 416, headers: [
                ("Content-Range", "bytes */\(total)"),
                ("Content-Length", "0"),
            ] + commonHeaders))
        }
    }

    public static func errorHead(_ status: Int) -> Data {
        CastHTTPRouter.head(status: status, headers: [("Content-Length", "0")] + commonHeaders)
    }
}
