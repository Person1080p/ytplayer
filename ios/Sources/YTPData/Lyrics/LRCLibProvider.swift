import Foundation
import YTPCore

/// LRCLIB (https://lrclib.net/docs): free, no key. `/api/get` with artist, title, album and duration (the server
/// accepts ±2 s), then `/api/search` as a fallback; synced lyrics (LRC) preferred, plain as the fallback.
public struct LRCLibProvider: LyricsProvider {
    public static let base = "https://lrclib.net"
    private let http: any HTTPTransport
    private let userAgent: String

    public init(http: any HTTPTransport, appVersion: String = "1.0") {
        self.http = http
        userAgent = "YTP-Music/\(appVersion) (https://github.com/Person1080p/ytplayer)"
    }

    /// One LRCLIB record (`/api/get`, `/api/search` items).
    struct Record: Decodable, Sendable {
        var id: Int?
        var trackName: String?
        var artistName: String?
        var albumName: String?
        var duration: Double?
        var instrumental: Bool?
        var plainLyrics: String?
        var syncedLyrics: String?

        var hasSynced: Bool { !(syncedLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var hasPlain: Bool { !(plainLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    public func lyrics(for query: LyricsQuery) async throws -> Lyrics? {
        let n = LyricsMatching.normalized(query)
        guard !n.title.isEmpty else { return nil }
        // 1. Exact lookup.
        var items: [(String, String)] = [("track_name", n.title), ("artist_name", n.artist)]
        if let album = n.album { items.append(("album_name", album)) }
        if let d = query.duration, d > 0 { items.append(("duration", String(d))) }
        if !n.artist.isEmpty, let r = try await fetch("/api/get", items) {
            if let rec = try? JSONDecoder().decode(Record.self, from: r),
               !(rec.instrumental ?? false), rec.hasSynced || rec.hasPlain,
               LyricsMatching.durationMatches(query.duration, rec.duration) {
                return Self.lyrics(from: rec)
            }
        }
        // 2. Search.
        var search: [(String, String)] = [("track_name", n.title)]
        if !n.artist.isEmpty { search.append(("artist_name", n.artist)) }
        guard let data = try await fetch("/api/search", search),
              let records = try? JSONDecoder().decode([Record].self, from: data) else { return nil }
        return Self.choose(records, for: query)
    }

    static func choose(_ records: [Record], for query: LyricsQuery) -> Lyrics? {
        let cands = records.map {
            LyricsMatching.Candidate(title: $0.trackName ?? "", artist: $0.artistName ?? "", duration: $0.duration,
                                     instrumental: $0.instrumental ?? false, hasSynced: $0.hasSynced, hasPlain: $0.hasPlain)
        }
        guard let i = LyricsMatching.best(cands, for: query) else { return nil }
        return lyrics(from: records[i])
    }

    static func parseRecord(_ data: Data) -> Lyrics? {
        guard let rec = try? JSONDecoder().decode(Record.self, from: data), !(rec.instrumental ?? false) else { return nil }
        return lyrics(from: rec)
    }

    static func parseSearch(_ data: Data, for query: LyricsQuery) -> Lyrics? {
        guard let records = try? JSONDecoder().decode([Record].self, from: data) else { return nil }
        return choose(records, for: query)
    }

    static func lyrics(from rec: Record) -> Lyrics? {
        var lines: [LyricLine] = []
        if rec.hasSynced, let s = rec.syncedLyrics {
            lines = LRCParser.parse(s).lines
        }
        let plain = rec.hasPlain ? rec.plainLyrics?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        guard !lines.isEmpty || plain != nil else { return nil }
        return Lyrics(lines: lines, plain: plain, source: .lrclib, credit: "Lyrics: LRCLIB")
    }

    /// nil on 404 (and on an empty body); throws on transport failure, 429 and 5xx.
    private func fetch(_ path: String, _ query: [(String, String)]) async throws -> Data? {
        guard let url = URLEncoding.url(Self.base + path, query: query) else { return nil }
        let resp = try await http.send(HTTPRequest(url: url, headers: ["User-Agent": userAgent, "Accept": "application/json"], timeout: 12))
        switch resp.status {
        case 200..<300: return resp.body.isEmpty ? nil : resp.body
        case 400..<500 where resp.status != 429: return nil
        default: throw YTPError.http(status: resp.status, message: "LRCLIB answered \(resp.status)")
        }
    }
}

/// YouTube Music's own (plain) lyrics, only as a fallback. Goes through `YouTubeMusicAPI.lyrics`, which uses the
/// governor at the caller's lane.
public struct YouTubeLyricsProvider: LyricsProvider {
    private let youtube: any YouTubeMusicAPI
    public init(youtube: any YouTubeMusicAPI) { self.youtube = youtube }

    public func lyrics(for query: LyricsQuery) async throws -> Lyrics? {
        guard MediaID.isYouTubeId(query.videoId), let l = try await youtube.lyrics(videoId: query.videoId) else { return nil }
        let credit = l.source.map { $0.isEmpty ? "Lyrics: YouTube Music" : $0 } ?? "Lyrics: YouTube Music"
        return Lyrics(plain: l.text, source: .youtubeMusic, credit: credit)
    }
}
