import Foundation
import YTPCore

/// services/matching.rs ported verbatim (spec-server 6.9, spec-playback 5): normalize, primaryArtist, similarity
/// (UTF-16 length, web parity), score, rank, looksLive, name_key, song/local ids, folder `fromPath`.
public enum Matching {
    public static let matchThreshold = 0.82
    public static let resolverThreshold = 0.62
    public static let videoThreshold = 0.8

    // MARK: Regexes (compiled once; patterns can't fail, but never crash if they do)

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static let brackets = regex(#"[\(\[][^\)\]]*(official|video|audio|lyric|lyrics|visuali[sz]er|remaster(ed)?|explicit|clean|hd|hq|4k|mv|m/v|feat\.?|ft\.?|with |prod\.?|from |version|edit)[^\)\]]*[\)\]]"#)
    private static let feat = regex(#"\s+(feat\.?|ft\.?|featuring)\s+.*\z"#)
    private static let dashSuffix = regex(#"\s+-\s+(\d{4}\s+)?remaster(ed)?.*\z|\s+-\s+(radio|single|album) (edit|version).*\z"#)
    private static let nonAlnum = try? NSRegularExpression(pattern: #"[^\p{L}\p{N}]+"#)
    private static let liveWords = regex(#"\b(live|concert|tour|festival|session|sessions|unplugged|bootleg|in concert|acoustic)\b|\b\d{4}[.\-/]\d{2}[.\-/]\d{2}\b|\b\d{2}[.\-/]\d{2}[.\-/]\d{4}\b"#)
    private static let discDir = regex(#"^(cd|dis[ck])\s*\d+$"#)
    private static let trackNumberOnly = try? NSRegularExpression(pattern: #"^\d{1,3}([-.]\d{1,3})?$"#)
    private static let leadingTrackNumber = try? NSRegularExpression(pattern: #"^\d{1,3}([-.]\d{1,3})?(\s*-\s*|\.\s*|\s+)"#)
    private static let dashSplit = try? NSRegularExpression(pattern: #"^(.+?)\s+-\s+(.+)$"#, options: [.dotMatchesLineSeparators])
    private static let albumYearSuffix = try? NSRegularExpression(pattern: #"\s*[(\[]\d{4}[)\]]\s*\z"#)
    private static let albumYearPrefix = try? NSRegularExpression(pattern: #"^\d{4}\s*-\s*"#)

    static func replace(_ re: NSRegularExpression?, in s: String, with template: String, firstOnly: Bool = false) -> String {
        guard let re else { return s }
        let ns = s as NSString
        let full = NSRange(location: 0, length: ns.length)
        if firstOnly {
            guard let m = re.firstMatch(in: s, range: full) else { return s }
            return ns.replacingCharacters(in: m.range, with: template)
        }
        return re.stringByReplacingMatches(in: s, range: full, withTemplate: template)
    }

    static func matches(_ re: NSRegularExpression?, _ s: String) -> Bool {
        guard let re else { return false }
        return re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    static func firstMatchGroups(_ re: NSRegularExpression?, _ s: String) -> [String]? {
        guard let re else { return nil }
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? "" : ns.substring(with: r)
        }
    }

    // MARK: Normalization

    /// Lowercase, strip decorations like "(Official Video)", "feat. X", punctuation.
    public static func normalize(_ s: String) -> String {
        var t = replace(brackets, in: s, with: " ")
        t = replace(feat, in: t, with: "", firstOnly: true)
        t = replace(dashSuffix, in: t, with: "", firstOnly: true)
        t = t.lowercased().replacingOccurrences(of: "&", with: " and ").replacingOccurrences(of: " - topic", with: "")
        t = replace(nonAlnum, in: t, with: " ")
        return t.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// First listed artist ("A, B & C" -> "a").
    public static func primaryArtist(_ s: String) -> String {
        var first = s.split(separator: ",", omittingEmptySubsequences: false).first.map(String.init) ?? s
        first = first.split(separator: ";", omittingEmptySubsequences: false).first.map(String.init) ?? first
        first = first.split(separator: "/", omittingEmptySubsequences: false).first.map(String.init) ?? first
        if let r = first.range(of: " & ") { first = String(first[..<r.lowerBound]) }
        if let r = first.range(of: " x ") { first = String(first[..<r.lowerBound]) }
        return normalize(first)
    }

    /// Similarity in 0...1 between two already-normalized strings.
    public static func similarity(_ a: String, _ b: String) -> Double {
        if a.isEmpty || b.isEmpty { return 0 }
        if a == b { return 1 }
        if a.contains(b) || b.contains(a) {
            let (short, long) = a.utf16.count < b.utf16.count ? (a, b) : (b, a)
            return 0.7 + 0.25 * (Double(short.utf16.count) / Double(long.utf16.count))
        }
        let ta = Set(a.split(separator: " ", omittingEmptySubsequences: false))
        let tb = Set(b.split(separator: " ", omittingEmptySubsequences: false))
        let inter = Double(ta.intersection(tb).count)
        let union = Double(ta.union(tb).count)
        return union == 0 ? 0 : inter / union
    }

    public static func scoreUnclamped(wantTitle: String, wantArtist: String, wantDuration: Int?,
                                      candTitle: String, candArtist: String, candDuration: Int?) -> Double {
        let wt = normalize(wantTitle)
        let ct = normalize(candTitle)
        let title = similarity(wt, ct)
        let wa = primaryArtist(wantArtist)
        let caFull = normalize(candArtist)
        let artist: Double
        if !wa.isEmpty && caFull.contains(wa) {
            artist = 1
        } else {
            artist = max(similarity(wa, primaryArtist(candArtist)), (!wa.isEmpty && ct.contains(wa)) ? 0.8 : 0)
        }
        var s = title * 0.6 + artist * 0.4
        if let a = wantDuration, let b = candDuration {
            let diff = abs(a - b)
            if diff <= 3 { s += 0.1 } else if diff > 20 { s -= 0.25 }
            s -= Double(min(diff, 30)) * 0.002
        }
        return s
    }

    public static func score(wantTitle: String, wantArtist: String, wantDuration: Int?,
                             candTitle: String, candArtist: String, candDuration: Int?) -> Double {
        min(1, max(0, scoreUnclamped(wantTitle: wantTitle, wantArtist: wantArtist, wantDuration: wantDuration,
                                     candTitle: candTitle, candArtist: candArtist, candDuration: candDuration)))
    }

    /// A live, session or acoustic recording, judging by its title or album.
    public static func looksLive(title: String, album: String?) -> Bool {
        matches(liveWords, title) || (album.map { matches(liveWords, $0) } ?? false)
    }

    // MARK: Ranking

    public struct Want: Hashable, Sendable {
        public var title: String
        public var artist: String
        public var album: String?
        public var duration: Int?
        public init(title: String, artist: String, album: String? = nil, duration: Int? = nil) {
            self.title = title; self.artist = artist; self.album = album; self.duration = duration
        }
        public init(_ t: Track) { self.init(title: t.title, artist: t.artist, album: t.album, duration: t.duration) }
    }

    public struct Candidate: Hashable, Sendable {
        public var title: String
        public var artist: String
        public var albumArtist: String?
        public var album: String?
        public var duration: Int?
        public init(title: String, artist: String, albumArtist: String? = nil, album: String? = nil, duration: Int? = nil) {
            self.title = title; self.artist = artist; self.albumArtist = albumArtist; self.album = album; self.duration = duration
        }
    }

    /// `(score, order)`: the clamped score decides acceptance, `order` sorts candidates.
    public static func rank(want: Want, cand: Candidate) -> (score: Double, order: Double) {
        func s(_ artist: String) -> Double {
            scoreUnclamped(wantTitle: want.title, wantArtist: want.artist, wantDuration: want.duration,
                           candTitle: cand.title, candArtist: artist, candDuration: cand.duration)
        }
        var base = s(cand.artist)
        if let aa = cand.albumArtist { base = max(base, s(aa)) }
        var order = base
        if let wa = want.album, let ca = cand.album {
            order += 0.15 * similarity(normalize(wa), normalize(ca))
        }
        if looksLive(title: cand.title, album: cand.album) && !looksLive(title: want.title, album: want.album) {
            order -= 0.2
        }
        return (min(1, max(0, base)), order)
    }

    /// Hits ranked by `order` descending (stable) with their clamped score.
    public static func rankHits<T>(_ hits: [T], want: Want, candidate: (T) -> Candidate) -> [(hit: T, score: Double)] {
        let ranked = hits.enumerated().map { (i, h) -> (Int, T, Double, Double) in
            let r = rank(want: want, cand: candidate(h))
            return (i, h, r.score, r.order)
        }
        return ranked.sorted { $0.3 != $1.3 ? $0.3 > $1.3 : $0.0 < $1.0 }.map { ($0.1, $0.2) }
    }

    // MARK: Ids

    /// `primaryArtist(artist) + "|" + normalize(title)`.
    public static func nameKey(artist: String, title: String) -> String { primaryArtist(artist) + "|" + normalize(title) }
    /// `song_` + first 8 bytes of sha256(nameKey) as hex.
    public static func songId(artist: String, title: String) -> String {
        MediaID.songPrefix + String(Digest.sha256Hex(nameKey(artist: artist, title: title)).prefix(16))
    }
    /// `local_` + `%016x` FNV-1a 64 of nameKey.
    public static func localId(artist: String, title: String) -> String {
        MediaID.localPrefix + Digest.hex16(Digest.fnv1a64(nameKey(artist: artist, title: title)))
    }

    // MARK: Folder helpers (spec-playback 4.2)

    public struct PathGuess: Hashable, Sendable {
        public var title: String
        public var artist: String?
        public var album: String?
    }

    /// Title, artist and album from a file's name and folders, for files without tags.
    public static func fromPath(_ path: String) -> PathGuess {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var file = parts.last ?? ""
        if let dot = file.lastIndex(of: "."), !file[file.index(after: dot)...].isEmpty {
            file = String(file[..<dot])
        }
        let base = file.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        var dirs = Array(parts.dropLast())
        if let last = dirs.last, matches(discDir, last) { dirs.removeLast() }
        let album = dirs.last.map(cleanAlbum)
        let folderArtist: String? = dirs.count >= 2 ? dirs[dirs.count - 2] : nil

        if let m = firstMatchGroups(dashSplit, base), !matches(trackNumberOnly, m[1].trimmingCharacters(in: .whitespaces)) {
            return PathGuess(title: m[2].trimmingCharacters(in: .whitespaces), artist: m[1].trimmingCharacters(in: .whitespaces), album: album)
        }
        var rest = replace(leadingTrackNumber, in: base, with: "", firstOnly: true).trimmingCharacters(in: .whitespaces)
        if rest.isEmpty { rest = base }
        if let m = firstMatchGroups(dashSplit, rest) {
            return PathGuess(title: m[2].trimmingCharacters(in: .whitespaces), artist: m[1].trimmingCharacters(in: .whitespaces), album: album)
        }
        return PathGuess(title: rest, artist: folderArtist, album: album)
    }

    public static func cleanAlbum(_ s: String) -> String {
        var t = replace(albumYearSuffix, in: s, with: "", firstOnly: true)
        t = replace(albumYearPrefix, in: t, with: "", firstOnly: true).trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? s : t
    }

    /// Folder candidate pre-filter (`candidates`): exact normalized title, or mutual containment for titles >= 3.
    public static func folderCandidates(_ rows: [FolderFileRow], for want: Want) -> [(row: FolderFileRow, score: Double)] {
        let wt = normalize(want.title)
        if wt.isEmpty { return [] }
        let kept = rows.filter { r in
            r.normTitle == wt || (wt.utf16.count >= 3 && r.normTitle.utf16.count >= 3 && (r.normTitle.contains(wt) || wt.contains(r.normTitle)))
        }
        return rankHits(kept, want: want) {
            Candidate(title: $0.title, artist: $0.artist, albumArtist: $0.albumArtist, album: $0.album, duration: $0.duration)
        }.map { ($0.hit, $0.score) }
    }
}
