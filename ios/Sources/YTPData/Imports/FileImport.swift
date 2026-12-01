import Foundation
import YTPCore

/// `fileimport.rs`: sniff and unpack an export file, turn it into a JSON tree and walk it for track-shaped objects.
extension ImportParsers {
    static let maxDepth = 64
    static let maxUnpacked = 256 * 1024 * 1024

    static let ytURL = try? NSRegularExpression(pattern: #"(?:youtube\.com/(?:watch\?(?:.*&)?v=|embed/|shorts/|v/)|youtu\.be/|music\.youtube\.com/watch\?(?:.*&)?v=)([A-Za-z0-9_-]{11})"#)
    static let ytID = try? NSRegularExpression(pattern: #"^[A-Za-z0-9_-]{11}$"#)

    static func youtubeID(in s: String) -> String? {
        Matching.firstMatchGroups(ytURL, s).flatMap { $0.count > 1 ? $0[1] : nil }
    }

    /// `fileimport::parse`: zip, gzip, SQLite, plist (NSKeyedArchiver), JSON/JSONL, M3U, YouTube links, text.
    public static func parseFile(_ data: Data, filename: String) throws -> [ImportItem] {
        var items: [ImportItem] = []
        try collect(Array(data), filename, 0, &items)
        var seen = Set<String>()
        items = items.filter { seen.insert($0.providerId).inserted }
        if items.isEmpty {
            throw YTPError.badRequest("No tracks found in \(filename). Supported: Demus exports, JSON, plist, SQLite, zip, M3U, CSV, or 'Artist - Title' lines.")
        }
        return items
    }

    static func collect(_ bytes: [UInt8], _ name: String, _ depth: Int, _ out: inout [ImportItem]) throws {
        if depth > 4 { return }
        let lower = name.lowercased()
        if bytes.starts(with: [0x50, 0x4B, 3, 4]) {
            for e in try Zip.entries(bytes, maxEntry: maxUnpacked) where !e.name.hasPrefix("__MACOSX") {
                try? collect(e.data, e.name, depth + 1, &out)
            }
            return
        }
        if bytes.starts(with: [0x1f, 0x8b]) {
            let buf = try Inflate.gunzip(bytes, maxOutput: maxUnpacked)
            try collect(buf, lower.hasSuffix(".gz") ? String(lower.dropLast(3)) : lower, depth + 1, &out)
            return
        }
        if bytes.starts(with: Array("SQLite format 3\0".utf8)) {
            walk(try SQLiteDump.toJSON(bytes), 0, &out)
            return
        }
        if PlistReader.isBinary(bytes) || lower.hasSuffix(".plist") || looksLikeXMLPlist(bytes) {
            let v = try PlistReader.toJSON(bytes)
            walk(KeyedUnarchiver.unarchive(v), 0, &out)
            return
        }
        var text = String(decoding: bytes, as: UTF8.self)
        if text.hasPrefix("\u{feff}") { text.removeFirst() }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            if let v = try? JSONValue.parse(Data(trimmed.utf8)) { walk(v, 0, &out); return }
            var any = false
            for line in trimmed.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
                if let v = try? JSONValue.parse(Data(line.utf8)) { walk(v, 0, &out); any = true }
            }
            if any { return }
        }
        if trimmed.hasPrefix("#EXTM3U") || lower.hasSuffix(".m3u") || lower.hasSuffix(".m3u8") {
            out += parseM3U(trimmed)
            return
        }
        let lines = trimmed.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }).map(String.init)
        let links: [ImportItem] = lines.compactMap { l in
            youtubeID(in: l).map { ImportItem(providerId: $0, title: "", artist: "", videoId: $0) }
        }
        if !links.isEmpty && links.count * 2 >= lines.filter({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }).count {
            out += links
            return
        }
        if !trimmed.isEmpty { out += try parseText(trimmed) }
    }

    static func looksLikeXMLPlist(_ b: [UInt8]) -> Bool {
        let head = String(decoding: b.prefix(512), as: UTF8.self)
        return head.contains("<plist") || head.contains("PropertyList-1.0.dtd")
    }

    // MARK: Track extraction

    static func getCI(_ m: JSONValue, _ keys: [String]) -> JSONValue? {
        for k in keys {
            for (mk, v) in m.sortedEntries where mk.caseInsensitiveCompare(k) == .orderedSame && !v.isNull { return v }
        }
        return nil
    }

    static func asText(_ v: JSONValue) -> String? {
        switch v {
        case .string(let s):
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        case .array(let a):
            let parts = a.compactMap(asText)
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        case .object:
            return getCI(v, ["name", "title", "text", "displayName"]).flatMap(asText)
        default: return nil
        }
    }

    static func isYTID(_ s: String) -> Bool { Matching.matches(ytID, s) }

    static func findVideoID(_ m: JSONValue) -> String? {
        for k in ["videoId", "youtubeId", "youtubeVideoId", "ytId", "ytVideoId", "video_id", "youtube_id", "sourceId", "externalId"] {
            if let s = getCI(m, [k])?.stringValue {
                if isYTID(s) { return s }
                if let id = youtubeID(in: s) { return id }
            }
        }
        for (_, v) in m.sortedEntries { if let s = v.stringValue, let id = youtubeID(in: s) { return id } }
        if let s = getCI(m, ["id", "identifier"])?.stringValue {
            let hint = m.objectValue?.keys.contains { k in
                let l = k.lowercased()
                return l.contains("youtube") || l.contains("channel") || l.contains("thumbnail") || l.contains("video")
            } ?? false
            if hint && isYTID(s) { return s }
        }
        return nil
    }

    static func durationSecs(_ v: JSONValue) -> Int? {
        switch v {
        case .number(let n):
            if n <= 0 || !n.isFinite { return nil }
            return n > 36_000 ? Int(n / 1000) : Int(n)
        case .string(let s):
            return CSV.parseDuration(s) ?? Double(s).flatMap { $0.isFinite ? Int($0) : nil }
        default: return nil
        }
    }

    static func trackFrom(_ m: JSONValue) -> ImportItem? {
        let title = getCI(m, ["title", "trackName", "songName", "trackTitle", "songTitle", "name", "song", "track"]).flatMap(asText)
        var artist = getCI(m, ["artist", "artistName", "artists", "artistNames", "author", "creator", "channel", "channelTitle", "channelName", "uploader", "subtitle", "performer"]).flatMap(asText)
        if let a = artist, a.hasSuffix(" - Topic") { artist = String(a.dropLast(" - Topic".count)) }
        let videoId = findVideoID(m)
        let album = getCI(m, ["album", "albumName", "albumTitle", "collectionName"]).flatMap(asText)
        let duration = getCI(m, ["duration", "durationSeconds", "lengthSeconds", "length", "durationMs", "duration_ms", "durationInSeconds"]).flatMap(durationSecs)
        guard (title != nil && artist != nil) || (title != nil && videoId != nil) || videoId != nil else { return nil }
        if videoId == nil, m.objectValue?.values.contains(where: { v in
            if case .array(let a) = v { return a.count > 1 && a.allSatisfy { $0.objectValue != nil } }
            return false
        }) == true { return nil }
        var t = title ?? "", a = artist ?? ""
        if a.isEmpty, let r = t.range(of: " - ") {
            let na = t[..<r.lowerBound].trimmingCharacters(in: .whitespaces), nt = t[r.upperBound...].trimmingCharacters(in: .whitespaces)
            a = na; t = nt
        }
        return ImportItem(providerId: videoId ?? lowerKey(a, t), title: t, artist: a, album: album, duration: duration, videoId: videoId)
    }

    static func walk(_ v: JSONValue, _ depth: Int, _ out: inout [ImportItem]) {
        if depth > maxDepth { return }
        switch v {
        case .object:
            if let t = trackFrom(v) { out.append(t); return }
            for (_, c) in v.sortedEntries { walk(c, depth + 1, &out) }
        case .array(let a):
            for c in a { walk(c, depth + 1, &out) }
        case .string(let s) where s.utf8.count > 20 && (s.hasPrefix("{") || s.hasPrefix("[")):
            if let inner = try? JSONValue.parse(Data(s.utf8)) { walk(inner, depth + 1, &out) }
        default: break
        }
    }

    static func parseM3U(_ text: String) -> [ImportItem] {
        var out: [ImportItem] = []
        var pending: (Int?, String)?
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXTINF:") {
                let info = String(line.dropFirst("#EXTINF:".count))
                let (dur, name): (String, String) = info.firstIndex(of: ",").map { (String(info[..<$0]), String(info[info.index(after: $0)...])) } ?? ("", info)
                pending = (Int(dur.trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? $0 : nil }, name.trimmingCharacters(in: .whitespaces))
            } else if !line.hasPrefix("#") {
                let (duration, name) = pending ?? (nil, "")
                pending = nil
                let videoId = youtubeID(in: line)
                var fallback = line.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? line
                if let dot = fallback.lastIndex(of: ".") { fallback = String(fallback[..<dot]) }
                let display = name.isEmpty ? (fallback.removingPercentEncoding ?? "") : name
                var artist = "", title = display
                if let r = display.range(of: " - ") {
                    artist = display[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
                    title = display[r.upperBound...].trimmingCharacters(in: .whitespaces)
                }
                if title.isEmpty && videoId == nil { continue }
                out.append(ImportItem(providerId: videoId ?? lowerKey(artist, title), title: title, artist: artist, duration: duration, videoId: videoId))
            }
        }
        return out
    }
}

/// SQLite (Core Data) dump to JSON (spec-server 7.4 step 3).
enum SQLiteDump {
    static func toJSON(_ bytes: [UInt8]) throws -> JSONValue {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ytp-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("import.sqlite")
        try Data(bytes).write(to: path)
        let db = try SQLiteDatabase(path: path.path)
        var out: [String: JSONValue] = [:]
        let tables = try db.query("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'").compactMap { $0[0].text }
        for t in tables {
            let rows = try db.query("SELECT * FROM \"\(t.replacingOccurrences(of: "\"", with: "\"\""))\" LIMIT 100000")
            var list: [JSONValue] = []
            for r in rows {
                var obj: [String: JSONValue] = [:]
                for (i, c) in r.columns.enumerated() {
                    let name = (c.hasPrefix("Z") && c.count > 1 && !c.hasPrefix("Z_")) ? String(c.dropFirst()) : c
                    switch r.values[i] {
                    case .null: obj[name] = .null
                    case .int(let n): obj[name] = .number(Double(n))
                    case .double(let d): obj[name] = .number(d)
                    case .text(let s): obj[name] = .string(s)
                    case .blob(let b):
                        let a = Array(b)
                        if PlistReader.isBinary(a) { obj[name] = (try? PlistReader.toJSON(a)).map(KeyedUnarchiver.unarchive) ?? .null }
                        else { obj[name] = (try? JSONValue.parse(b)) ?? .null }
                    }
                }
                list.append(.object(obj))
            }
            out[t] = .array(list)
        }
        return .object(out)
    }
}
