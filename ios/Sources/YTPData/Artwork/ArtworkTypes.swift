import Foundation
import YTPCore

/// What to look a cover up for.
public struct ArtworkQuery: Hashable, Sendable {
    public var artist: String
    public var album: String?
    public var title: String
    public var duration: Int?

    public init(artist: String, album: String?, title: String, duration: Int? = nil) {
        self.artist = artist; self.album = album; self.title = title; self.duration = duration
    }

    public init(_ t: Track) { self.init(artist: t.artist, album: t.album, title: t.title, duration: t.duration) }

    /// Cleaned album, nil when unknown or when it is just the song title again (YouTube "singles").
    public var cleanAlbum: String? {
        guard let a = album else { return nil }
        let n = ArtworkText.normalize(a)
        guard !n.isEmpty, n != ArtworkText.normalize(title) else { return nil }
        return n
    }

    /// Cache key: normalised artist + album, or artist + title for singles.
    public var key: String {
        let artist = ArtworkText.primaryArtist(self.artist)
        if let a = cleanAlbum { return "a|\(artist)|\(a)" }
        return "t|\(artist)|\(ArtworkText.normalize(title))"
    }
}

/// A provider's best cover.
public struct ArtworkMatch: Hashable, Sendable {
    /// `https://…` or a pseudo URL (`ytp-plex://…`) that `ArtworkResolver.url(for:)` completes.
    public var url: String
    /// 0...1: how sure the provider is that this is the right cover.
    public var confidence: Double
    public init(url: String, confidence: Double) { self.url = url; self.confidence = confidence }
}

public enum ArtworkSourceID: String, CaseIterable, Codable, Sendable {
    case plex, itunes, deezer, coverart, lastfm, youtube

    public var title: String {
        switch self {
        case .plex: "Plex library"
        case .itunes: "Apple Music (iTunes)"
        case .deezer: "Deezer"
        case .coverart: "Cover Art Archive"
        case .lastfm: "Last.fm"
        case .youtube: "YouTube thumbnail"
        }
    }

    public var shortTitle: String {
        switch self {
        case .plex: "Plex"
        case .itunes: "iTunes"
        case .deezer: "Deezer"
        case .coverart: "Cover Art"
        case .lastfm: "Last.fm"
        case .youtube: "YouTube"
        }
    }

    public var detail: String {
        switch self {
        case .plex: "Covers from your own Plex music library"
        case .itunes: "High-resolution covers, no account needed"
        case .deezer: "Large covers, no account needed"
        case .coverart: "MusicBrainz and the Cover Art Archive"
        case .lastfm: "Needs your Last.fm API key"
        case .youtube: "Always the last resort"
        }
    }
}

public struct ArtworkSourcePref: Hashable, Codable, Sendable {
    public var id: ArtworkSourceID
    public var on: Bool
    public init(id: ArtworkSourceID, on: Bool) { self.id = id; self.on = on }
}

public enum ArtworkSources {
    /// Device-only: not in `SettingsKey.syncedSettingsKeys` (the server doesn't know the key, and the covers depend on
    /// each device's Plex / Last.fm setup).
    public static let settingsKey = "prefs.artwork_sources"
    public static let defaultOrder: [ArtworkSourceID] = [.plex, .itunes, .deezer, .coverart, .lastfm, .youtube]

    /// Stored list, repaired: unknown ids dropped, missing ones appended (on), YouTube always on.
    public static func load(_ kv: any KeyValueStore) -> [ArtworkSourcePref] {
        var out: [ArtworkSourcePref] = []
        if let s = kv.string(settingsKey), let list = try? JSONDecoder().decode([ArtworkSourcePref].self, from: Data(s.utf8)) {
            for p in list where !out.contains(where: { $0.id == p.id }) { out.append(p) }
        }
        for id in defaultOrder where !out.contains(where: { $0.id == id }) { out.append(ArtworkSourcePref(id: id, on: true)) }
        for i in out.indices where out[i].id == .youtube { out[i].on = true }
        return out
    }

    public static func save(_ list: [ArtworkSourcePref], _ kv: any KeyValueStore) {
        guard let d = try? JSONEncoder().encode(list) else { return }
        kv.set(settingsKey, String(decoding: d, as: UTF8.self))
    }

    /// The enabled ids up to and including YouTube (later ones are never reached).
    public static func walk(_ list: [ArtworkSourcePref]) -> [ArtworkSourceID] {
        var out: [ArtworkSourceID] = []
        for p in list where p.on {
            out.append(p.id)
            if p.id == .youtube { break }
        }
        return out
    }

    /// Changes whenever the order or toggles change; cached results made under another signature are re-resolved.
    public static func signature(_ list: [ArtworkSourcePref]) -> String { walk(list).map(\.rawValue).joined(separator: ",") }
}

/// A user-chosen per-track cover override stored in `artwork_overrides`. Never expires and survives cache clears.
public struct ArtworkOverride: Hashable, Sendable {
    public static let originalSource = "original"
    public static let customSource = "custom"
    public static let photoSource = "photo"

    public var videoId: String
    /// `nil` when `source == "original"` (suppresses automatic lookup and displays `track.thumbnail`).
    public var url: String?
    /// Provider rawValue (`"itunes"`, `"deezer"`, …), `"custom"`, `"photo"`, or `"original"`.
    public var source: String
    public var at: Int

    public init(videoId: String, url: String?, source: String, at: Int) {
        self.videoId = videoId
        self.url = url
        self.source = source
        self.at = at
    }

    public var isOriginal: Bool { source == Self.originalSource || url == nil }

    public var sourceDisplayName: String {
        if let id = ArtworkSourceID(rawValue: source) { return id.title }
        switch source {
        case Self.originalSource: return "Original thumbnail"
        case Self.customSource: return "Custom URL"
        case Self.photoSource: return "Photo library"
        default: return source
        }
    }
}

/// A selectable cover candidate returned by a provider during manual artwork search.
public struct ArtworkCandidate: Hashable, Identifiable, Sendable {
    public var id: String { url }
    /// `https://…` or a pseudo URL (`ytp-plex://…`) resolved by `ArtworkResolver.url(for:)`.
    public var url: String
    public var source: ArtworkSourceID
    public var title: String
    public var subtitle: String
    public var confidence: Double

    public init(url: String, source: ArtworkSourceID, title: String, subtitle: String, confidence: Double) {
        self.url = url
        self.source = source
        self.title = title
        self.subtitle = subtitle
        self.confidence = confidence
    }
}

/// Snapshot of where a track's currently shown artwork comes from (for the picker UI).
public struct ArtworkCurrentInfo: Equatable, Sendable {
    public var url: String?
    public var sourceLabel: String
    public var isOverridden: Bool
    public var isOriginalOverride: Bool
    public var override: ArtworkOverride?

    public init(url: String?, sourceLabel: String, isOverridden: Bool, isOriginalOverride: Bool, override: ArtworkOverride? = nil) {
        self.url = url
        self.sourceLabel = sourceLabel
        self.isOverridden = isOverridden
        self.isOriginalOverride = isOriginalOverride
        self.override = override
    }
}

/// A source of album covers. Throws on transport trouble (the walk then skips it and doesn't negative-cache).
public protocol ArtworkProvider: Sendable {
    var id: ArtworkSourceID { get }
    func find(_ query: ArtworkQuery) async throws -> ArtworkMatch?
    func search(_ query: String, limit: Int) async throws -> [ArtworkCandidate]
}

public extension ArtworkProvider {
    func search(_ query: String, limit: Int) async throws -> [ArtworkCandidate] {
        let q = ArtworkQuery(artist: query, album: nil, title: query)
        guard let m = try await find(q) else { return [] }
        return [ArtworkCandidate(url: m.url, source: id, title: query, subtitle: id.title, confidence: m.confidence)]
    }
}

/// Title / artist cleaning and the confidence maths shared by the providers.
public enum ArtworkText {
    /// Providers below this are ignored: a wrong cover is worse than the YouTube thumbnail.
    public static let minimumConfidence = 0.72

    private static let videoId = try? NSRegularExpression(pattern: #"\s*[\[\(][A-Za-z0-9_-]{11}[\]\)]\s*"#)
    private static let edition = try? NSRegularExpression(
        pattern: #"[\(\[][^\)\]]*(deluxe|expanded|anniversary|bonus|edition|remaster(ed)?|mono|stereo|version)[^\)\]]*[\)\]]|\s+-\s+(single|ep|deluxe.*|remaster(ed)?.*)\z"#)

    public static func normalize(_ s: String) -> String {
        var t = s
        if let r = videoId { t = r.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: " ") }
        if let r = edition {
            let lower = t.lowercased()
            t = r.stringByReplacingMatches(in: lower, range: NSRange(lower.startIndex..., in: lower), withTemplate: " ")
        }
        return Matching.normalize(t)
    }

    public static func primaryArtist(_ s: String) -> String { Matching.primaryArtist(s) }

    /// artist 40 %, title (or album) 60 %, both against already-clean candidate strings.
    public static func confidence(query: ArtworkQuery, candidateArtist: String, candidateName: String, albumLookup: Bool) -> Double {
        let wantName = albumLookup ? (query.cleanAlbum ?? "") : normalize(query.title)
        let name = Matching.similarity(wantName, normalize(candidateName))
        let candArtist = normalize(candidateArtist)
        let wantArtist = primaryArtist(query.artist)
        var artist = Matching.similarity(wantArtist, primaryArtist(candidateArtist))
        if artist < 0.5, !candArtist.isEmpty, normalize(query.artist).contains(primaryArtist(candidateArtist)) { artist = 0.9 }
        return 0.4 * artist + 0.6 * name
    }

    public static func hasEnough(_ q: ArtworkQuery) -> Bool {
        !normalize(q.title).isEmpty && !primaryArtist(q.artist).isEmpty
    }

    /// Relevance score (0...1) for a free-text manual artwork query against a candidate's title and subtitle (artist/album).
    public static func searchRelevance(query: String, title: String, subtitle: String, extraTitle: String? = nil) -> Double {
        let qNorm = normalize(query)
        guard !qNorm.isEmpty else { return 0 }
        let tNorm = normalize(title)
        let sNorm = normalize(subtitle)
        let combined = normalize("\(subtitle) \(title)")
        let reversed = normalize("\(title) \(subtitle)")
        var best = max(
            Matching.similarity(qNorm, combined),
            Matching.similarity(qNorm, reversed),
            Matching.similarity(qNorm, tNorm) * 0.92
        )
        if let extra = extraTitle, !extra.isEmpty {
            let eCombined = normalize("\(subtitle) \(extra)")
            best = max(best, Matching.similarity(qNorm, eCombined), Matching.similarity(qNorm, normalize(extra)) * 0.9)
        }
        let qTokens = Set(qNorm.split(separator: " ").map(String.init))
        var cTokens = Set(combined.split(separator: " ").map(String.init))
        if let extra = extraTitle, !extra.isEmpty {
            cTokens.formUnion(normalize(extra).split(separator: " ").map(String.init))
        }
        if !qTokens.isEmpty {
            let overlap = Double(qTokens.intersection(cTokens).count) / Double(qTokens.count)
            let tokenScore = overlap * 0.85 + best * 0.15
            if !sNorm.isEmpty || !tNorm.isEmpty { best = max(best, tokenScore) }
        }
        return min(1.0, max(0.0, best))
    }
}
