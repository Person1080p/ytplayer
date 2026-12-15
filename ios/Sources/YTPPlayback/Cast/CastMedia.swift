import Foundation
import YTPCore

/// How a Google Cast receiver gets the bytes of a song. The receiver fetches media itself, so every source needs a URL
/// it can reach on the LAN.
public enum CastFetch: Hashable, Sendable {
    /// The receiver fetches this URL itself (a googlevideo link, a Plex/Jellyfin stream with its token in the query).
    case direct(URL)
    /// The phone's cast server serves this local file (cache copy, music-folder file, server-synced file).
    case servedFile(URL)
    /// The phone's cast server fetches this URL with these headers and passes the bytes on (a link the receiver can't
    /// open by itself: headers it can't send, a name it can't resolve).
    case proxied(URL, headers: [String: String])

    public var isDirect: Bool {
        if case .direct = self { return true }
        return false
    }
}

/// What to load on the receiver for one queue item.
public struct CastMediaPlan: Hashable, Sendable {
    public var fetch: CastFetch
    /// MIME type for the receiver (`audio/mp4`, `audio/mpeg`, `application/x-mpegURL`, ...).
    public var contentType: String
    public var isLive: Bool
    /// Tried once when the receiver can't play `fetch` (a direct link it couldn't open): through the phone.
    public var fallback: CastFetch?

    public init(fetch: CastFetch, contentType: String, isLive: Bool = false, fallback: CastFetch? = nil) {
        self.fetch = fetch; self.contentType = contentType; self.isLive = isLive; self.fallback = fallback
    }

    /// The same media through its fallback (nil when there is none).
    public func usingFallback() -> CastMediaPlan? {
        guard let fallback else { return nil }
        return CastMediaPlan(fetch: fallback, contentType: contentType, isLive: isLive, fallback: nil)
    }
}

/// Maps a resolved playback source to what the Cast receiver loads (pure; unit-tested on Linux).
///
/// - YouTube: the resolved googlevideo URL directly (it carries `ip=` of the resolving address, which is the same LAN
///   egress the receiver uses), with the phone as a proxy fallback (it sends the client's headers).
/// - YouTube livestream: its HLS manifest.
/// - Plex / Jellyfin: the stream URL with the token in the query (already there; a header-only Plex token is moved
///   into the query). A Plex HLS transcode becomes the progressive MP3 transcode of the same session, which every
///   receiver plays. Fallback through the phone with the headers.
/// - Cache copy / music folder / synced files, and any item whose player asset is a local file: served by the phone.
public enum CastMediaMapper {
    /// `localAsset`: the file the phone's own player item reads (a finished cache copy behind a YouTube source), which
    /// wins over the source's remote URL. `sniffedMIME`: the type from the file's first bytes, when known.
    public static func plan(for source: PlayableSource, localAsset: URL? = nil, sniffedMIME: String? = nil) -> CastMediaPlan {
        if let file = localAsset, file.isFileURL, !source.isLive {
            return CastMediaPlan(fetch: .servedFile(file), contentType: sniffedMIME ?? mime(forPath: file.path))
        }
        switch source {
        case .cachedFile(let url, _):
            return CastMediaPlan(fetch: .servedFile(url), contentType: sniffedMIME ?? mime(forPath: url.path))
        case .localFile(let url, _):
            return CastMediaPlan(fetch: .servedFile(url), contentType: sniffedMIME ?? mime(forPath: url.path))
        case .youtube(let r):
            if r.isLive, let hls = r.hlsManifestURL {
                return CastMediaPlan(fetch: .direct(hls), contentType: "application/x-mpegURL", isLive: true)
            }
            let headers = r.headers.filter { $0.key.lowercased() != "cookie" }
            return CastMediaPlan(fetch: .direct(r.url), contentType: baseMIME(r.mime) ?? "audio/mp4",
                                 fallback: .proxied(r.url, headers: headers))
        case .library(let stream, _):
            let url = castableLibraryURL(stream)
            let type: String
            if stream.isTranscode {
                type = url.path.lowercased().hasSuffix(".m3u8") ? "application/x-mpegURL" : "audio/mpeg"
            } else {
                type = mime(forPath: url.path, fallback: "audio/mpeg")
            }
            let headers = stream.headers.filter { $0.key.lowercased() != "cookie" }
            return CastMediaPlan(fetch: .direct(url), contentType: type, fallback: .proxied(url, headers: headers))
        }
    }

    /// The library URL a receiver can open by itself: the Plex token in the query, a Plex HLS transcode as the
    /// progressive MP3 transcode.
    static func castableLibraryURL(_ stream: LibraryStream) -> URL {
        guard var c = URLComponents(url: stream.url, resolvingAgainstBaseURL: false) else { return stream.url }
        var items = c.queryItems ?? []
        if let token = stream.headers.first(where: { $0.key.lowercased() == "x-plex-token" })?.value,
           !items.contains(where: { $0.name == "X-Plex-Token" }) {
            items.append(URLQueryItem(name: "X-Plex-Token", value: token))
        }
        if stream.isTranscode, c.path.hasSuffix("/transcode/universal/start.m3u8") {
            c.path = String(c.path.dropLast("start.m3u8".count)) + "start.mp3"
            items = items.map { $0.name == "protocol" ? URLQueryItem(name: "protocol", value: "http") : $0 }
        }
        c.queryItems = items.isEmpty ? nil : items
        // `URLComponents` leaves `+` alone in values; a token never contains one, and the rest came from a valid URL.
        return c.url ?? stream.url
    }

    /// `audio/mp4; codecs="mp4a.40.2"` → `audio/mp4`.
    static func baseMIME(_ mime: String) -> String? {
        let base = mime.split(separator: ";", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        return base.isEmpty ? nil : base
    }

    /// The MIME type for a file name.
    public static func mime(forPath path: String, fallback: String = "audio/mp4") -> String {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        case "m4a", "mp4", "m4b", "aac", "alac": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "flac": return "audio/flac"
        case "ogg", "oga", "opus": return "audio/ogg"
        case "webm", "weba": return "audio/webm"
        case "wav": return "audio/wav"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "webp": return "image/webp"
        default: return fallback
        }
    }
}
