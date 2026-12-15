import Foundation

/// Title / artist clean-up for lyrics lookups, and candidate choice among search results.
public enum LyricsMatching {
    /// Words that mark a bracketed group as noise: "(Official Video)", "[Lyrics]", "(feat. X)", "(Remastered 2011)".
    private static let noise = ["official", "video", "audio", "lyric", "visuali", "hd", "hq", "4k", "remaster", "explicit", "clean",
                                "mv", "m/v", "feat", "ft.", "ft ", "featuring", "with ", "live", "version", "radio edit", "mono", "stereo"]

    public static func cleanTitle(_ raw: String) -> String {
        var s = raw
        // Bracketed noise, repeatedly (nested/adjacent groups).
        let group = try! NSRegularExpression(pattern: "\\s*[\\(\\[\\{]([^\\)\\]\\}]*)[\\)\\]\\}]")
        var changed = true
        while changed {
            changed = false
            let ns = s as NSString
            for m in group.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed() {
                let inner = ns.substring(with: m.range(at: 1)).lowercased()
                if noise.contains(where: { inner.contains($0) }) {
                    s = ns.replacingCharacters(in: m.range, with: "")
                    changed = true
                    break
                }
            }
        }
        // Unbracketed tails: "feat. X", "- Remastered 2011", "| Official ...", "- Topic".
        s = s.replacingOccurrences(of: "\\s+[-–—|]\\s+(?:\\d{4}\\s+)?(?:remaster|remastered|official|live|radio edit|single version|mono|stereo|lyric|audio|video).*$",
                                   with: "", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "\\s+(?:feat\\.?|ft\\.?|featuring)\\s+.*$", with: "", options: [.regularExpression, .caseInsensitive])
        return collapse(s)
    }

    /// Lead artist: drops " - Topic", "VEVO", "feat." tails and keeps the first of "A, B" / "A & B" / "A x B".
    public static func cleanArtist(_ raw: String) -> String {
        var s = raw
        s = s.replacingOccurrences(of: "\\s*-\\s*Topic$", with: "", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "VEVO$", with: "", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "\\s+(?:feat\\.?|ft\\.?|featuring|with)\\s+.*$", with: "", options: [.regularExpression, .caseInsensitive])
        for sep in [", ", " & ", " x ", " × ", " and ", "; ", " / "] {
            if let r = s.range(of: sep, options: .caseInsensitive) { s = String(s[..<r.lowerBound]); break }
        }
        return collapse(s)
    }

    /// "Artist - Title" uploads: when the title starts with the artist, drop it.
    public static func stripArtistPrefix(title: String, artist: String) -> String {
        let a = artist.lowercased()
        guard !a.isEmpty else { return title }
        for dash in [" - ", " – ", " — "] where title.lowercased().hasPrefix(a + dash) {
            return String(title.dropFirst(a.count + dash.count))
        }
        return title
    }

    /// Cleaned query values used by every provider.
    public static func normalized(_ q: LyricsQuery) -> (title: String, artist: String, album: String?) {
        let artist = cleanArtist(q.artist)
        var title = cleanTitle(q.title)
        title = stripArtistPrefix(title: title, artist: artist)
        title = cleanTitle(title)
        let album = q.album.map(collapse).flatMap { $0.isEmpty ? nil : $0 }
        return (title.isEmpty ? collapse(q.title) : title, artist, album)
    }

    /// Lowercased letters and digits only, for equality tests.
    public static func fold(_ s: String) -> String {
        String(s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    public static func titlesMatch(_ a: String, _ b: String) -> Bool {
        let x = fold(cleanTitle(a)), y = fold(cleanTitle(b))
        guard !x.isEmpty, !y.isEmpty else { return false }
        return x == y || ((x.count >= 4 && y.count >= 4) && (x.contains(y) || y.contains(x)))
    }

    public static func artistsMatch(_ a: String, _ b: String) -> Bool {
        let x = fold(cleanArtist(a)), y = fold(cleanArtist(b))
        if x.isEmpty || y.isEmpty { return true }
        return x == y || x.contains(y) || y.contains(x)
    }

    public static let durationTolerance = 3

    public static func durationMatches(_ wanted: Int?, _ got: Double?, tolerance: Int = durationTolerance) -> Bool {
        guard let wanted, wanted > 0, let got, got > 0 else { return true }   // unknown: don't reject
        return abs(Double(wanted) - got) <= Double(tolerance)
    }

    public struct Candidate: Sendable {
        public var title: String, artist: String, duration: Double?, instrumental: Bool, hasSynced: Bool, hasPlain: Bool
        public init(title: String, artist: String, duration: Double?, instrumental: Bool, hasSynced: Bool, hasPlain: Bool) {
            self.title = title; self.artist = artist; self.duration = duration; self.instrumental = instrumental
            self.hasSynced = hasSynced; self.hasPlain = hasPlain
        }
    }

    /// The best candidate index: title + artist match, duration within ±3 s, synced first, then the closest duration.
    public static func best(_ candidates: [Candidate], for q: LyricsQuery) -> Int? {
        let n = normalized(q)
        var best: (index: Int, score: Double)?
        for (i, c) in candidates.enumerated() {
            guard !c.instrumental, c.hasSynced || c.hasPlain,
                  titlesMatch(c.title, n.title), artistsMatch(c.artist, n.artist),
                  durationMatches(q.duration, c.duration) else { continue }
            let diff = (q.duration != nil && c.duration != nil) ? abs(Double(q.duration!) - c.duration!) : 1.5
            let score = (c.hasSynced ? 100 : 0) - diff
            if best == nil || score > best!.score { best = (i, score) }
        }
        return best?.index
    }

    static func collapse(_ s: String) -> String {
        s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
