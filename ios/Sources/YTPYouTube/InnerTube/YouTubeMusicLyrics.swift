import Foundation
import YTPCore

/// Lyrics fallback (the LRCLIB provider lives in YTPData): `next` → the lyrics tab's browseId (`MPLY…`) → `browse`.
/// Two InnerTube calls through the governor at the caller's lane (foreground when the lyrics view asked for them).
/// Cached 30 days per video, including "no lyrics" (7 days), see docs/YOUTUBE-BUDGET.md row 21.
extension YouTubeMusicClient {
    struct LyricsEntry: Codable, Sendable { var lyrics: YouTubeLyrics? }

    public func lyrics(videoId: String) async throws -> YouTubeLyrics? {
        guard MediaID.isYouTubeId(videoId) else { return nil }
        let entry = try await responses.cached(key("lyrics", videoId), ttl: 7 * Self.day, refresh: false) { [client] in
            let next = try await client.post("next", body: ["videoId": .string(videoId), "isAudioOnly": true])
            guard let browseId = Self.lyricsBrowseId(next) else { return LyricsEntry(lyrics: nil) }
            let page = try await client.post("browse", body: ["browseId": .string(browseId)])
            return LyricsEntry(lyrics: Self.parseLyricsPage(page))
        }
        return entry.lyrics
    }

    /// The `MPLY…` browseId of the lyrics tab in a `next` response.
    static func lyricsBrowseId(_ next: JSONValue) -> String? {
        JSONWalk.findAll(next, "browseId").compactMap(\.stringValue).first { $0.hasPrefix("MPLY") }
    }

    /// `musicDescriptionShelfRenderer`: the lyrics text and the "Source: …" footer.
    static func parseLyricsPage(_ page: JSONValue) -> YouTubeLyrics? {
        guard let shelf = JSONWalk.findAll(page, "musicDescriptionShelfRenderer").first else { return nil }
        func text(_ v: JSONValue?) -> String {
            (v?["runs"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined()
        }
        let body = text(shelf["description"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        let footer = text(shelf["footer"]).trimmingCharacters(in: .whitespacesAndNewlines)
        return YouTubeLyrics(text: body, source: footer.isEmpty ? nil : footer)
    }
}
