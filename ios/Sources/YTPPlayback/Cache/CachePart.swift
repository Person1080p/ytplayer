import Foundation
import YTPCore

/// Byte ranges received for one `.part` file (port of audiocache.rs `Part.add`, spec-playback 3.4).
public struct CachePart: Hashable, Sendable {
    public let total: Int64
    public private(set) var ranges: [Range<Int64>] = []
    public private(set) var done = false

    public init(total: Int64) { self.total = total }

    /// Adds `[start, end)`; returns true exactly once, when the ranges first cover `0..<total`.
    public mutating func add(_ start: Int64, _ end: Int64) -> Bool {
        guard end > start, !done else { return false }
        ranges.append(start..<end)
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int64>] = []
        merged.reserveCapacity(ranges.count)
        for r in ranges {
            if let last = merged.last, r.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        ranges = merged
        if let first = ranges.first, first.lowerBound <= 0, first.upperBound >= total {
            done = true
            return true
        }
        return false
    }

    /// How many bytes from `offset` on are already present (0 when `offset` falls in a gap).
    public func available(from offset: Int64) -> Int64 {
        if done { return max(0, total - offset) }
        for r in ranges where r.contains(offset) { return r.upperBound - offset }
        return 0
    }

    /// Whether every byte of `range` is present.
    public func covers(_ range: Range<Int64>) -> Bool {
        guard !range.isEmpty else { return true }
        return available(from: range.lowerBound) >= Int64(range.count)
    }

    /// Bytes present in total.
    public var receivedBytes: Int64 { ranges.reduce(0) { $0 + Int64($1.count) } }
}

/// `file_stem` / `safe_name` / `cached_id` (spec-playback 3.4).
public enum CacheNaming {
    /// Longest the "Artist - Title" part of a name may be, in UTF-8 bytes.
    public static let maxLabelBytes = 150
    public static let fileExtension = "m4a"

    /// "Artist - Title [videoId]": readable and safe as a file name everywhere.
    public static func fileStem(videoId: String, artist: String?, title: String?) -> String {
        func clean(_ v: String?) -> String? {
            guard let v else { return nil }
            let s = safeName(v)
            return s.isEmpty ? nil : s
        }
        let label: String
        switch (clean(artist), clean(title)) {
        case let (a?, t?): label = "\(a) - \(t)"
        case let (a, t): label = a ?? t ?? ""
        }
        var truncated = ""
        var bytes = 0
        for ch in label {
            let n = String(ch).utf8.count
            if bytes + n > maxLabelBytes { break }
            truncated.append(ch)
            bytes += n
        }
        let trimmed = trimEnd(truncated, of: [".", " "])
        return trimmed.isEmpty ? "[\(videoId)]" : "\(trimmed) [\(videoId)]"
    }

    /// Drops or replaces characters that aren't allowed in file names somewhere.
    public static func safeName(_ s: String) -> String {
        var out = ""
        for c in s.unicodeScalars {
            switch c {
            case "/", "\\", "|": out.append("-")
            case ":": out.append(" -")
            case "\"": out.append("'")
            case "<", ">", "?", "*": continue
            default:
                if c.properties.generalCategory == .control { continue }
                out.unicodeScalars.append(c)
            }
        }
        let collapsed = out.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return trimEnd(trimStart(collapsed, of: [".", " "]), of: [".", " "])
    }

    /// Folder (inside the cache directory) of songs downloaded from the server (server cache sync, docs/SYNC.md 7).
    public static let pinnedDirectoryName = "Synced"
    /// The same folder before the cache moved to Documents; migrated on first launch.
    public static let legacyPinnedDirectoryName = "pinned"
    /// Hidden folders inside the cache (dot names do not show in Files).
    public static let partsDirectoryName = ".parts"
    public static let tempDirectoryName = ".tmp"
    /// Extension of server-style copies (`Artist - Title [videoId].mp3`).
    public static let serverExtension = "mp3"

    /// The video id of a finished copy: text between the last `[` and the trailing `].m4a` (or the server's `].mp3`),
    /// validated `[A-Za-z0-9_-]{1,64}`.
    public static func cachedId(fileName: String) -> String? {
        let suffix = fileName.hasSuffix("].\(fileExtension)") ? "].\(fileExtension)" : "].\(serverExtension)"
        guard fileName.hasSuffix(suffix) else { return nil }
        let body = fileName.dropLast(suffix.count)
        guard let open = body.lastIndex(of: "[") else { return nil }
        let id = String(body[body.index(after: open)...])
        guard (1...64).contains(id.utf8.count),
              id.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D || $0 == 0x5F })
        else { return nil }
        return id
    }

    /// Returns the YouTube 11-character video ID only when `fileName` is a YouTube cache file (`… [<11-char-id>].m4a`/`.mp3`).
    /// Non-YouTube files (including user files with brackets like `Artist - Song [Remix].m4a` or `Track [2024].mp3`) return `nil`.
    public static func youtubeVideoId(fileName: String) -> String? {
        guard let id = cachedId(fileName: fileName), MediaID.isYouTubeId(id) else { return nil }
        return id
    }

    /// True when `fileName` belongs to a cached YouTube video (as opposed to a user's own local music file).
    public static func isYouTubeCacheFile(_ fileName: String) -> Bool {
        youtubeVideoId(fileName: fileName) != nil
    }

    /// Parses `"Artist - Title [id].m4a"` into a fallback `Track` when metadata isn't in `TrackStore`.
    public static func parseTrack(fileName: String, videoId: String) -> Track {
        var base = fileName
        if let dot = base.lastIndex(of: "."), dot != base.startIndex {
            let ext = base[base.index(after: dot)...]
            if !ext.isEmpty && ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                base = String(base[..<dot])
            }
        }
        base = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = "[\(videoId)]"
        if base.hasSuffix(suffix) {
            base = String(base.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let sep = base.range(of: " - ") {
            let artist = String(base[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let title = String(base[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty {
                return Track(videoId: videoId, title: artist.isEmpty ? videoId : artist, artist: "")
            }
            return Track(videoId: videoId, title: title, artist: artist)
        }
        return Track(videoId: videoId, title: base.isEmpty ? videoId : base, artist: "")
    }

    /// `<stem>.m4a`.
    public static func fileName(videoId: String, artist: String?, title: String?) -> String {
        "\(fileStem(videoId: videoId, artist: artist, title: title)).\(fileExtension)"
    }

    /// `<stem>.<total>.part`.
    public static func partName(videoId: String, artist: String?, title: String?, total: Int64) -> String {
        "\(fileStem(videoId: videoId, artist: artist, title: title)).\(total).part"
    }

    private static func trimEnd(_ s: String, of chars: Set<Character>) -> String {
        var s = Substring(s)
        while let last = s.last, chars.contains(last) { s = s.dropLast() }
        return String(s)
    }

    private static func trimStart(_ s: String, of chars: Set<Character>) -> String {
        var s = Substring(s)
        while let first = s.first, chars.contains(first) { s = s.dropFirst() }
        return String(s)
    }
}

/// Retention rules of the audio cache (`Prefs.audioCacheHours`, spec-playback 3.4).
public struct CacheRetention: Hashable, Sendable {
    public static let forever = -1
    public static let maxHours = 24 * 30
    public static let defaultHours = 3
    /// Files stay on disk this long after they stop being offered, so a play that started from one can still seek.
    public static let grace: TimeInterval = 30 * 60
    /// Unfinished `.part` / `.tmp` files are removed after this much idle time.
    public static let partIdle: TimeInterval = 60 * 60
    /// Nothing bigger is cached (a 10-hour mix).
    public static let maxSourceBytes: Int64 = 200 * 1024 * 1024

    public let hours: Int

    public init(hours: Int) { self.hours = Self.normalize(hours) }

    /// `FOREVER`, or 0 (off) to `maxHours`.
    public static func normalize(_ hours: Int) -> Int {
        hours == forever ? forever : min(max(hours, 0), maxHours)
    }

    public var enabled: Bool { hours != 0 }
    /// How long copies are offered; nil when kept forever.
    public var ttl: TimeInterval? { hours == Self.forever ? nil : TimeInterval(max(hours, 0)) * 3600 }

    /// Offered for playback.
    public func isFresh(age: TimeInterval) -> Bool {
        guard enabled else { return false }
        guard let ttl else { return true }
        return age < ttl
    }

    /// A finished copy of this age is deleted by the purge.
    public func shouldDelete(age: TimeInterval) -> Bool {
        guard let ttl else { return false }
        return age > ttl + Self.grace
    }

    /// An unfinished part of this idle age is deleted by the purge.
    public static func shouldDeletePart(idle: TimeInterval) -> Bool { idle > partIdle }

    /// Whether a play may start a cache copy for a file of this size.
    public func mayCache(total: Int64) -> Bool { enabled && total > 0 && total <= Self.maxSourceBytes }

    /// `cache_ok`: a cached original (High level, ~130 kbps) may be used at this budget.
    public static func cacheOK(budgetKbps: Int?, fileKbps: Int = 130) -> Bool {
        guard let budget = budgetKbps else { return true }
        return budget >= min(fileKbps, 128)
    }
}
