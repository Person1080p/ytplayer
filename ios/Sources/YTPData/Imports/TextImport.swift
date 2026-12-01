import Foundation
import YTPCore

/// Text/CSV and file-format importers (spec-server 7.2-7.4).
public enum ImportParsers {
    static func lowerKey(_ a: String, _ b: String) -> String { "\(a.lowercased())|\(b.lowercased())" }

    /// `parse_text`: CSV (header aliases) or "Artist - Title" lines. Covers Exportify, TuneMyMusic, Soundiiz, Deezer exports.
    public static func parseText(_ content: String) throws -> [ImportItem] {
        let firstLine = (content.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }).first.map(String.init) ?? "").lowercased()
        let looksCSV = firstLine.contains(",") && (firstLine.contains("title") || firstLine.contains("track") || firstLine.contains("name"))
        if !looksCSV {
            var out: [ImportItem] = []
            for raw in content.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty { continue }
                let hit = [" - ", " – "].compactMap { sep in line.range(of: sep).map { (line.distance(from: line.startIndex, to: $0.lowerBound), $0) } }.min { $0.0 < $1.0 }?.1
                guard let r = hit else { continue }
                let artist = line[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
                let title = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
                out.append(ImportItem(providerId: lowerKey(artist, title), title: title, artist: artist))
            }
            return out
        }
        let all = CSV.parse(content.hasPrefix("\u{feff}") ? String(content.dropFirst()) : content)
        guard let head = all.first else { return [] }
        let headers = head.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        func find(_ names: [String]) -> Int? { headers.firstIndex { names.contains($0) } }
        guard let titleI = find(["track name", "title", "track", "name", "song", "track title"]) else { throw YTPError.badRequest("no title column in CSV") }
        guard let artistI = find(["artist name(s)", "artist name", "artist", "artists", "artist(s)"]) else { throw YTPError.badRequest("no artist column in CSV") }
        let albumI = find(["album name", "album", "album title"])
        let durMsI = find(["duration (ms)", "duration_ms", "track duration (ms)"])
        let durSI = find(["duration", "length"])
        let idI = find(["track uri", "spotify - id", "isrc", "id", "track id"])
        func cell(_ r: [String], _ i: Int?) -> String? {
            guard let i, r.indices.contains(i) else { return nil }
            let t = r[i].trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        var out: [ImportItem] = []
        for rec in all.dropFirst() {
            guard let title = cell(rec, titleI), let artist = cell(rec, artistI) else { continue }
            var duration = cell(rec, durMsI).flatMap { UInt64($0) }.map { Int($0 / 1000) }
            if duration == nil { duration = cell(rec, durSI).flatMap { CSV.parseDuration($0) ?? Int($0) } }
            out.append(ImportItem(providerId: cell(rec, idI) ?? lowerKey(artist, title), title: title,
                                  artist: artist.replacingOccurrences(of: ";", with: ", "), album: cell(rec, albumI), duration: duration))
        }
        return out
    }
}
