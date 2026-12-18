import Foundation

/// Parsed representation of a spoken or typed voice search query such as
/// `"Oblivion by Grimes"`, `"Play Oblivion by Grimes on YTP Music"`, or `"songs by Daft Punk"`.
public struct VoiceSearchQuery: Equatable, Sendable {
    public let raw: String
    /// Cleaned search string sent to YouTube Music / library search APIs.
    public let searchQuery: String
    /// Title hint extracted from `"<title> by <artist>"` or `"<artist> - <title>"`, if any.
    public let titleHint: String?
    /// Artist hint extracted from `"by <artist>"` or explicit parameter, if any.
    public let artistHint: String?
    /// True when the user asked for an artist generally (`"songs by Grimes"`, `"music by Daft Punk"`).
    public let artistOnly: Bool

    public init(raw: String, searchQuery: String, titleHint: String?, artistHint: String?, artistOnly: Bool) {
        self.raw = raw
        self.searchQuery = searchQuery
        self.titleHint = titleHint
        self.artistHint = artistHint
        self.artistOnly = artistOnly
    }
}

/// Lightweight candidate passed into `VoiceSearchParser.rankCandidates` so ranking can be unit-tested on Linux
/// without pulling in full app or SQLite types.
public struct VoiceSearchCandidate: Equatable, Sendable {
    public let id: String
    public let title: String
    public let artist: String
    /// Prefer tracks already in the user's library / local folder when match quality ties.
    public let inLibrary: Bool

    public init(id: String, title: String, artist: String, inLibrary: Bool = false) {
        self.id = id
        self.title = title
        self.artist = artist
        self.inLibrary = inLibrary
    }
}

public enum VoiceSearchParser {
    private static let leadingPhrases: [String] = [
        "play some ",
        "play the song ",
        "play song ",
        "play the track ",
        "play track ",
        "play ",
        "listen to ",
        "put on ",
        "queue ",
    ]

    private static let trailingAppPhrases: [String] = [
        " on ytp music",
        " in ytp music",
        " with ytp music",
        " using ytp music",
        " on ytp",
        " in ytp",
        " with ytp",
        " using ytp",
    ]

    private static let artistOnlyPrefixes: [String] = [
        "songs by ",
        "music by ",
        "tracks by ",
        "some ",
        "anything by ",
        "by ",
    ]

    private static let decorationRegex = try? NSRegularExpression(
        pattern: #"[\(\[][^\)\]]*(official|video|audio|lyric|lyrics|visuali[sz]er|remaster(ed)?|explicit|clean|hd|hq|4k|mv|feat\.?|ft\.?|version|edit)[^\)\]]*[\)\]]"#,
        options: [.caseInsensitive]
    )
    private static let featRegex = try? NSRegularExpression(
        pattern: #"\s+(feat\.?|ft\.?|featuring)\s+.*\z"#,
        options: [.caseInsensitive]
    )
    private static let nonAlnumRegex = try? NSRegularExpression(pattern: #"[^\p{L}\p{N}]+"#)

    public static func parse(_ rawInput: String, explicitArtist: String? = nil) -> VoiceSearchQuery {
        let trimmedRaw = collapseWhitespace(rawInput)
        let explicitArtistClean = explicitArtist.map(collapseWhitespace).flatMap { $0.isEmpty ? nil : $0 }

        var cleaned = trimmedRaw
        cleaned = stripLeadingCaseInsensitive(cleaned, prefixes: leadingPhrases)
        cleaned = stripTrailingCaseInsensitive(cleaned, suffixes: trailingAppPhrases)
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’?!. "))
        cleaned = collapseWhitespace(cleaned)

        // Explicit artist provided (e.g. from Shortcuts parameter).
        if let artist = explicitArtistClean {
            if cleaned.isEmpty {
                return VoiceSearchQuery(raw: trimmedRaw, searchQuery: artist, titleHint: nil, artistHint: artist, artistOnly: true)
            }
            return VoiceSearchQuery(
                raw: trimmedRaw,
                searchQuery: "\(cleaned) \(artist)",
                titleHint: cleaned,
                artistHint: artist,
                artistOnly: false
            )
        }

        // Artist-only phrases like "songs by Grimes", "music by Daft Punk", "by Grimes".
        for prefix in artistOnlyPrefixes where prefix != "some " {
            if cleaned.lowercased().hasPrefix(prefix) {
                let artist = collapseWhitespace(String(cleaned.dropFirst(prefix.count)))
                if !artist.isEmpty {
                    return VoiceSearchQuery(raw: trimmedRaw, searchQuery: artist, titleHint: nil, artistHint: artist, artistOnly: true)
                }
            }
        }

        // "<song> by <artist>" (use the LAST " by " so titles like "Stand By Me by Ben E. King" split cleanly).
        if let range = lastRangeCaseInsensitive(of: " by ", in: cleaned) {
            let left = collapseWhitespace(String(cleaned[..<range.lowerBound]))
            let right = collapseWhitespace(String(cleaned[range.upperBound...]))
            if !left.isEmpty && !right.isEmpty {
                let leftLower = left.lowercased()
                if leftLower == "songs" || leftLower == "music" || leftLower == "tracks" || leftLower == "something" || leftLower == "anything" {
                    return VoiceSearchQuery(raw: trimmedRaw, searchQuery: right, titleHint: nil, artistHint: right, artistOnly: true)
                }
                return VoiceSearchQuery(
                    raw: trimmedRaw,
                    searchQuery: "\(left) \(right)",
                    titleHint: left,
                    artistHint: right,
                    artistOnly: false
                )
            }
        }

        // "<artist> - <song>" (common typed/copied format).
        if let range = cleaned.range(of: " - ") {
            let left = collapseWhitespace(String(cleaned[..<range.lowerBound]))
            let right = collapseWhitespace(String(cleaned[range.upperBound...]))
            if !left.isEmpty && !right.isEmpty {
                return VoiceSearchQuery(
                    raw: trimmedRaw,
                    searchQuery: "\(left) \(right)",
                    titleHint: right,
                    artistHint: left,
                    artistOnly: false
                )
            }
        }

        return VoiceSearchQuery(
            raw: trimmedRaw,
            searchQuery: cleaned,
            titleHint: cleaned.isEmpty ? nil : cleaned,
            artistHint: nil,
            artistOnly: false
        )
    }

    public static func normalize(_ text: String) -> String {
        var s = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        if let re = decorationRegex {
            s = re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: " ")
        }
        if let re = featRegex {
            let ns = s as NSString
            if let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) {
                s = ns.replacingCharacters(in: m.range, with: "")
            }
        }
        s = s.lowercased()
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: " - topic", with: "")
        if let re = nonAlnumRegex {
            s = re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: " ")
        }
        return collapseWhitespace(s)
    }

    public static func score(candidate: VoiceSearchCandidate, for query: VoiceSearchQuery) -> Double {
        let candTitle = normalize(candidate.title)
        let candArtist = normalize(candidate.artist)
        let combined = collapseWhitespace("\(candTitle) \(candArtist)")

        var total: Double
        if query.artistOnly, let artistHint = query.artistHint {
            let wantArtist = normalize(artistHint)
            total = similarity(wantArtist, candArtist)
        } else if let titleHint = query.titleHint, let artistHint = query.artistHint {
            let wantTitle = normalize(titleHint)
            let wantArtist = normalize(artistHint)
            let titleScore = similarity(wantTitle, candTitle)
            let artistScore = max(
                similarity(wantArtist, candArtist),
                (!wantArtist.isEmpty && candArtist.contains(wantArtist)) ? 0.95 : 0
            )
            // Also check swapped order in case the user typed "Title - Artist" instead of "Artist - Title".
            let swappedTitle = similarity(wantArtist, candTitle)
            let swappedArtist = similarity(wantTitle, candArtist)
            let direct = titleScore * 0.62 + artistScore * 0.38
            let swapped = swappedTitle * 0.62 + swappedArtist * 0.38
            total = max(direct, swapped * 0.94)
        } else {
            let want = normalize(query.searchQuery)
            let titleScore = similarity(want, candTitle)
            let artistScore = similarity(want, candArtist) * 0.85
            let combinedScore = similarity(want, combined) * 0.95
            total = max(titleScore, max(artistScore, combinedScore))
        }

        if candidate.inLibrary && total >= 0.72 {
            total += 0.04
        }
        return total
    }

    public static func rankCandidates(
        _ candidates: [VoiceSearchCandidate],
        for query: VoiceSearchQuery
    ) -> [VoiceSearchCandidate] {
        candidates
            .enumerated()
            .map { (idx, cand) in (idx, cand, score(candidate: cand, for: query)) }
            .sorted { lhs, rhs in
                if abs(lhs.2 - rhs.2) > 0.0001 { return lhs.2 > rhs.2 }
                return lhs.0 < rhs.0
            }
            .map(\.1)
    }

    private static func similarity(_ a: String, _ b: String) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        if a == b { return 1.0 }
        if a.contains(b) || b.contains(a) {
            let (short, long) = a.utf16.count < b.utf16.count ? (a, b) : (b, a)
            return 0.72 + 0.24 * (Double(short.utf16.count) / Double(long.utf16.count))
        }
        let ta = Set(a.split(separator: " "))
        let tb = Set(b.split(separator: " "))
        let inter = Double(ta.intersection(tb).count)
        let union = Double(ta.union(tb).count)
        return union == 0 ? 0 : inter / union
    }

    private static func collapseWhitespace(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func stripLeadingCaseInsensitive(_ s: String, prefixes: [String]) -> String {
        let lower = s.lowercased()
        for p in prefixes where lower.hasPrefix(p) {
            return String(s.dropFirst(p.count))
        }
        return s
    }

    private static func stripTrailingCaseInsensitive(_ s: String, suffixes: [String]) -> String {
        let lower = s.lowercased()
        for suffix in suffixes where lower.hasSuffix(suffix) {
            return String(s.dropLast(suffix.count))
        }
        return s
    }

    private static func lastRangeCaseInsensitive(of needle: String, in haystack: String) -> Range<String.Index>? {
        haystack.range(of: needle, options: [.caseInsensitive, .backwards])
    }
}
