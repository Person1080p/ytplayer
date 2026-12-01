import Foundation
import YTPCore

/// Spotify playlist logic (services/spotify.rs): link parsing, embed page, export CSV, export merge.
public enum Spotify {
    public static let embedLimit = 100
    public static let resyncAfter = 3600
    public static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:133.0) Gecko/20100101 Firefox/133.0"

    static func isBase62ID(_ s: String) -> Bool { s.utf8.count == 22 && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) } }

    public static func trackID(_ videoId: String) -> String? {
        guard videoId.hasPrefix(MediaID.spotifyPrefix) else { return nil }
        let rest = String(videoId.dropFirst(MediaID.spotifyPrefix.count))
        return isBase62ID(rest) ? rest : nil
    }

    /// The playlist id in a link, `spotify:playlist:` uri or bare id.
    public static func playlistID(_ input: String) -> String? {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if isBase62ID(s) { return s }
        if s.hasPrefix("spotify:playlist:") {
            let rest = String(s.dropFirst("spotify:playlist:".count))
            return isBase62ID(rest) ? rest : nil
        }
        guard let r = s.range(of: "/playlist/") else { return nil }
        let id = String(s[r.upperBound...].prefix { $0.isASCII && ($0.isLetter || $0.isNumber) })
        return isBase62ID(id) ? id : nil
    }

    static func cellTrackID(_ cell: String) -> String? {
        let c = cell.trimmingCharacters(in: .whitespacesAndNewlines)
        var id = c
        if c.hasPrefix("spotify:track:") { id = String(c.dropFirst("spotify:track:".count)) }
        else if let r = c.range(of: "open.spotify.com/track/") {
            id = String(c[r.upperBound...].prefix { !"?/#".contains($0) })
        }
        return isBase62ID(id) ? id : nil
    }

    /// The songs in a playlist export CSV (Chosic, Exportify, ...), recognised by their Spotify track id.
    public static func parseExportify(_ csvText: String) throws -> [Track] {
        var text = csvText
        if text.hasPrefix("\u{feff}") { text.removeFirst() }
        let all = CSV.parse(text)
        guard let head = all.first else { throw YTPError.badRequest("This doesn't look like a Spotify playlist export (no Spotify track ids in it)") }
        let headers = head.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let records = Array(all.dropFirst())
        func find(_ names: [String]) -> Int? { headers.firstIndex { names.contains($0) } }
        let idNamed = find(["track uri", "spotify track uri", "uri", "spotify uri", "spotify track id", "spotify id", "track id", "id",
                            "spotify track url", "track url", "spotify url", "url", "link"])
        let titleI = find(["track name", "song", "song name", "name", "title", "track", "track title"])
        let artistI = find(["artist name(s)", "artist names", "artist name", "artists", "artist", "artist(s)"])
        let albumI = find(["album name", "album", "album title"])
        let durMsI = find(["track duration (ms)", "duration (ms)", "duration_ms", "duration ms"])
        let durI = find(["time", "duration", "length", "track duration"])
        let artI = find(["album image url", "spotify track img", "spotify track image", "track image", "album image", "album art url",
                         "album art", "image url", "image", "cover", "artwork"])
        func cell(_ r: [String], _ i: Int?) -> String? {
            guard let i, r.indices.contains(i) else { return nil }
            let t = r[i].trimmingCharacters(in: .whitespaces)
            return t.isEmpty ? nil : t
        }
        let sample = records.prefix(20)
        func hits(_ i: Int) -> Int { sample.filter { cell($0, i).flatMap(cellTrackID) != nil }.count }
        var idI: Int?
        if let n = idNamed, hits(n) > 0 { idI = n }
        if idI == nil {
            let need = (min(records.count, 20) + 1) / 2
            idI = headers.indices.first { hits($0) >= need && hits($0) > 0 }
        }
        guard let idCol = idI else { throw YTPError.badRequest("This doesn't look like a Spotify playlist export (no Spotify track ids in it)") }
        guard let titleCol = titleI else { throw YTPError.badRequest("no song title column") }
        var out: [Track] = []
        var seen = Set<String>()
        for rec in records {
            guard let tid = cell(rec, idCol).flatMap(cellTrackID), let title = cell(rec, titleCol), seen.insert(tid).inserted else { continue }
            let duration = cell(rec, durMsI).flatMap(Double.init).map { Int(($0 / 1000).rounded()) } ?? cell(rec, durI).flatMap(CSV.parseDuration)
            let art = cell(rec, artI).flatMap { $0.hasPrefix("https://") ? $0 : nil }
            out.append(Track(videoId: MediaID.spotifyPrefix + tid, title: title,
                             artist: (cell(rec, artistI) ?? "").replacingOccurrences(of: ";", with: ", ").replacingOccurrences(of: "\\,", with: ","),
                             album: cell(rec, albumI), duration: duration, thumbnail: art))
        }
        if out.isEmpty { throw YTPError.badRequest("No Spotify songs in that file") }
        return out
    }

    /// Embed page `__NEXT_DATA__` -> playlist.
    public static func parseEmbed(html: String, id: String, now: Int) throws -> SpotifyPlaylist {
        let open = #"<script id="__NEXT_DATA__" type="application/json">"#
        guard let r = html.range(of: open), let end = html[r.upperBound...].range(of: "</script>") else {
            throw YTPError.unavailable("unexpected Spotify page (no playlist data)")
        }
        let json = String(html[r.upperBound..<end.lowerBound])
        guard let v = try? JSONValue.parse(Data(json.utf8)) else { throw YTPError.unavailable("reading Spotify's playlist data") }
        guard let e = v.at("props", "pageProps", "state", "data", "entity"), !e.isNull else {
            throw YTPError.notFound("Spotify didn't return that playlist (is it public?)")
        }
        let thumb = bestImage(e.at("coverArt", "sources"))
        var tracks: [Track] = []
        for t in e["trackList"]?.arrayValue ?? [] {
            guard let uri = t["uri"]?.stringValue, uri.hasPrefix("spotify:track:"), let title = t["title"]?.stringValue else { continue }
            let tid = String(uri.dropFirst("spotify:track:".count))
            tracks.append(Track(videoId: MediaID.spotifyPrefix + tid, title: title,
                                artist: (t["subtitle"]?.stringValue ?? "").replacingOccurrences(of: "\u{a0}", with: " "),
                                duration: t["duration"]?.intValue.map { $0 / 1000 }, thumbnail: thumb))
        }
        let note = tracks.count >= embedLimit
            ? "Spotify's public page only lists the first \(embedLimit) songs. Press Sync now to import the rest from an Exportify or Chosic CSV." : nil
        let owner = e["subtitle"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        return SpotifyPlaylist(id: id, name: e["name"]?.stringValue ?? e["title"]?.stringValue ?? "Spotify playlist", owner: owner,
                               thumbnail: thumb, tracks: tracks, source: .embed, syncedAt: now, note: note)
    }

    static func bestImage(_ sources: JSONValue?) -> String? {
        var best: (Int, String)?
        for s in sources?.arrayValue ?? [] {
            guard let u = s["url"]?.stringValue else { continue }
            let w = s["width"]?.intValue ?? 0
            if best == nil || w >= best!.0 { best = (w, u) }
        }
        return best?.1
    }

    /// A resync with an export: Spotify's current first 100 songs, then the file's songs past those.
    public static func mergeExport(fresh: SpotifyPlaylist, old: SpotifyPlaylist, now: Int) -> SpotifyPlaylist {
        if fresh.tracks.count < embedLimit { return fresh }
        let head = Set(fresh.tracks.map(\.videoId))
        let lastShown = old.tracks.lastIndex { head.contains($0.videoId) }
        let skip = lastShown.map { $0 + 1 } ?? old.tracks.count
        let tail = old.tracks.dropFirst(skip).filter { !head.contains($0.videoId) }
        let when: String = {
            guard let at = old.exportAt else { return "earlier" }
            let days = (now - at) / 86400
            return days < 1 ? "today" : days == 1 ? "yesterday" : "\(days) days ago"
        }()
        var m = fresh
        m.tracks = fresh.tracks + tail
        m.source = .export
        m.note = tail.isEmpty ? nil : "The first \(embedLimit) songs follow Spotify; the \(tail.count) after them are from your playlist export (\(when)). Press Sync now to export it again and update those."
        m.exportAt = old.exportAt
        return m
    }

    static func withExport(_ fresh: SpotifyPlaylist, old: SpotifyPlaylist?, now: Int) -> SpotifyPlaylist {
        if let o = old, o.source == .export { return mergeExport(fresh: fresh, old: o, now: now) }
        return fresh
    }
}
