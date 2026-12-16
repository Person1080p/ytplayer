import Foundation
import YTPCore

/// Apple iTunes Search API: no key, about 20 requests a minute. `artworkUrl100` is upscaled to 1200x1200bb.
public struct ITunesArtworkProvider: ArtworkProvider {
    public let id = ArtworkSourceID.itunes
    let fetch: ArtworkFetcher
    let interactiveFetch: ArtworkFetcher

    public init(http: any HTTPTransport, interval: TimeInterval = 3.2) {
        fetch = ArtworkFetcher(http: http, limiter: ArtworkRateLimiter(interval: interval))
        interactiveFetch = ArtworkFetcher(http: http, limiter: ArtworkRateLimiter(interval: 0))
    }

    public func find(_ q: ArtworkQuery) async throws -> ArtworkMatch? {
        let artist = ArtworkText.primaryArtist(q.artist)
        if let album = q.cleanAlbum {
            let json = try await fetch.json("https://itunes.apple.com/search",
                                            [("term", "\(artist) \(album)"), ("entity", "album"), ("media", "music"), ("limit", "10")])
            if let m = Self.best(json, q, albumLookup: true), m.confidence >= ArtworkText.minimumConfidence { return m }
        }
        // Singles, or an album the album search didn't surface: the song's own cover.
        let json = try await fetch.json("https://itunes.apple.com/search",
                                        [("term", "\(artist) \(ArtworkText.normalize(q.title))"), ("entity", "song"), ("media", "music"), ("limit", "10")])
        return Self.best(json, q, albumLookup: false)
    }

    public func search(_ query: String, limit: Int) async throws -> [ArtworkCandidate] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, limit > 0 else { return [] }
        let fetchLimit = String(min(max(limit, 8), 20))
        async let albumTask: Result<JSONValue?, Error> = {
            do { return .success(try await interactiveFetch.json("https://itunes.apple.com/search", [("term", q), ("entity", "album"), ("media", "music"), ("limit", fetchLimit)])) }
            catch { return .failure(error) }
        }()
        async let songTask: Result<JSONValue?, Error> = {
            do { return .success(try await interactiveFetch.json("https://itunes.apple.com/search", [("term", q), ("entity", "song"), ("media", "music"), ("limit", fetchLimit)])) }
            catch { return .failure(error) }
        }()
        let (aRes, sRes) = await (albumTask, songTask)
        var raw: [ArtworkCandidate] = []
        var firstError: Error?
        switch aRes {
        case .success(let v): raw += Self.parseCandidates(v, query: q)
        case .failure(let e): firstError = e
        }
        switch sRes {
        case .success(let v): raw += Self.parseCandidates(v, query: q)
        case .failure(let e): if firstError == nil { firstError = e }
        }
        if raw.isEmpty, let firstError, case .failure = aRes, case .failure = sRes { throw firstError }
        return Self.dedupeAndLimit(raw, limit: limit)
    }

    static func parseCandidates(_ json: JSONValue?, query: String) -> [ArtworkCandidate] {
        var out: [ArtworkCandidate] = []
        for r in json?["results"]?.arrayValue ?? [] {
            guard let art = r["artworkUrl100"]?.stringValue, !art.isEmpty else { continue }
            let collection = r["collectionName"]?.stringValue
            let track = r["trackName"]?.stringValue
            let artist = r["artistName"]?.stringValue ?? ""
            let title = collection ?? track ?? ""
            guard !title.isEmpty || !artist.isEmpty else { continue }
            let c = ArtworkText.searchRelevance(query: query, title: title, subtitle: artist, extraTitle: track)
            out.append(ArtworkCandidate(url: upscale(art), source: .itunes, title: title, subtitle: artist, confidence: c))
        }
        return out
    }

    static func best(_ json: JSONValue?, _ q: ArtworkQuery, albumLookup: Bool) -> ArtworkMatch? {
        var best: ArtworkMatch?
        for r in json?["results"]?.arrayValue ?? [] {
            guard let art = r["artworkUrl100"]?.stringValue,
                  let name = (albumLookup ? r["collectionName"] : r["trackName"])?.stringValue else { continue }
            let c = ArtworkText.confidence(query: q, candidateArtist: r["artistName"]?.stringValue ?? "", candidateName: name, albumLookup: albumLookup)
            if c > (best?.confidence ?? 0) { best = ArtworkMatch(url: upscale(art), confidence: c) }
        }
        return best
    }

    /// `…/source/100x100bb.jpg` -> `…/source/1200x1200bb.jpg`.
    static func upscale(_ url: String) -> String {
        guard let r = url.range(of: #"\d+x\d+(bb)?\.(jpg|png)\z"#, options: .regularExpression) else { return url }
        let ext = url.hasSuffix(".png") ? "png" : "jpg"
        return String(url[..<r.lowerBound]) + "1200x1200bb." + ext
    }

    fileprivate static func dedupeAndLimit(_ items: [ArtworkCandidate], limit: Int) -> [ArtworkCandidate] {
        var byURL: [String: ArtworkCandidate] = [:]
        for item in items {
            if let cur = byURL[item.url], cur.confidence >= item.confidence { continue }
            byURL[item.url] = item
        }
        return byURL.values.sorted { $0.confidence > $1.confidence }.prefix(limit).map { $0 }
    }
}

/// Deezer search API: no key. `album.cover_xl` (1000x1000).
public struct DeezerArtworkProvider: ArtworkProvider {
    public let id = ArtworkSourceID.deezer
    let fetch: ArtworkFetcher
    let interactiveFetch: ArtworkFetcher

    public init(http: any HTTPTransport, interval: TimeInterval = 0.5) {
        fetch = ArtworkFetcher(http: http, limiter: ArtworkRateLimiter(interval: interval))
        interactiveFetch = ArtworkFetcher(http: http, limiter: ArtworkRateLimiter(interval: 0))
    }

    public func find(_ q: ArtworkQuery) async throws -> ArtworkMatch? {
        let artist = ArtworkText.primaryArtist(q.artist).replacingOccurrences(of: "\"", with: "")
        let title = ArtworkText.normalize(q.title).replacingOccurrences(of: "\"", with: "")
        let json = try await fetch.json("https://api.deezer.com/search", [("q", "artist:\"\(artist)\" track:\"\(title)\""), ("limit", "10")])
        return Self.best(json, q)
    }

    public func search(_ query: String, limit: Int) async throws -> [ArtworkCandidate] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, limit > 0 else { return [] }
        let fetchLimit = String(min(max(limit, 8), 20))
        async let albumTask: Result<JSONValue?, Error> = {
            do { return .success(try await interactiveFetch.json("https://api.deezer.com/search/album", [("q", q), ("limit", fetchLimit)])) }
            catch { return .failure(error) }
        }()
        async let trackTask: Result<JSONValue?, Error> = {
            do { return .success(try await interactiveFetch.json("https://api.deezer.com/search", [("q", q), ("limit", fetchLimit)])) }
            catch { return .failure(error) }
        }()
        let (aRes, tRes) = await (albumTask, trackTask)
        var raw: [ArtworkCandidate] = []
        var firstError: Error?
        switch aRes {
        case .success(let v): raw += Self.parseAlbumCandidates(v, query: q)
        case .failure(let e): firstError = e
        }
        switch tRes {
        case .success(let v): raw += Self.parseTrackCandidates(v, query: q)
        case .failure(let e): if firstError == nil { firstError = e }
        }
        if raw.isEmpty, let firstError, case .failure = aRes, case .failure = tRes { throw firstError }
        return ITunesArtworkProvider.dedupeAndLimit(raw, limit: limit)
    }

    static func parseAlbumCandidates(_ json: JSONValue?, query: String) -> [ArtworkCandidate] {
        var out: [ArtworkCandidate] = []
        for r in json?["data"]?.arrayValue ?? [] {
            guard let cover = r["cover_xl"]?.stringValue ?? r["cover_big"]?.stringValue,
                  !cover.isEmpty, !cover.contains("/images/cover//") else { continue }
            let title = r["title"]?.stringValue ?? ""
            let artist = r["artist"]?["name"]?.stringValue ?? ""
            let c = ArtworkText.searchRelevance(query: query, title: title, subtitle: artist)
            out.append(ArtworkCandidate(url: cover, source: .deezer, title: title, subtitle: artist, confidence: c))
        }
        return out
    }

    static func parseTrackCandidates(_ json: JSONValue?, query: String) -> [ArtworkCandidate] {
        var out: [ArtworkCandidate] = []
        for r in json?["data"]?.arrayValue ?? [] {
            guard let cover = r["album"]?["cover_xl"]?.stringValue ?? r["album"]?["cover_big"]?.stringValue,
                  !cover.isEmpty, !cover.contains("/images/cover//") else { continue }
            let albumTitle = r["album"]?["title"]?.stringValue
            let trackTitle = r["title"]?.stringValue
            let artist = r["artist"]?["name"]?.stringValue ?? ""
            let title = albumTitle ?? trackTitle ?? ""
            let c = ArtworkText.searchRelevance(query: query, title: title, subtitle: artist, extraTitle: trackTitle)
            out.append(ArtworkCandidate(url: cover, source: .deezer, title: title, subtitle: artist, confidence: c))
        }
        return out
    }

    static func best(_ json: JSONValue?, _ q: ArtworkQuery) -> ArtworkMatch? {
        var best: ArtworkMatch?
        for r in json?["data"]?.arrayValue ?? [] {
            guard let cover = r["album"]?["cover_xl"]?.stringValue ?? r["album"]?["cover_big"]?.stringValue,
                  !cover.contains("/images/cover//") else { continue }   // the empty-cover placeholder has no hash
            var c = ArtworkText.confidence(query: q, candidateArtist: r["artist"]?["name"]?.stringValue ?? "",
                                           candidateName: r["title"]?.stringValue ?? "", albumLookup: false)
            if let want = q.cleanAlbum, let got = r["album"]?["title"]?.stringValue {
                c = min(1, c + 0.1 * Matching.similarity(want, ArtworkText.normalize(got)))
            }
            if c > (best?.confidence ?? 0) { best = ArtworkMatch(url: cover, confidence: c) }
        }
        return best
    }
}

/// MusicBrainz (1 request a second, a descriptive User-Agent) for the release, then the Cover Art Archive for the image.
public struct CoverArtArchiveProvider: ArtworkProvider {
    public let id = ArtworkSourceID.coverart
    let mb: ArtworkFetcher
    let caa: ArtworkFetcher
    public static let userAgent = "YTPMusic/1.0 ( https://github.com/Person1080p/ytplayer )"

    public init(http: any HTTPTransport, interval: TimeInterval = 1.1) {
        mb = ArtworkFetcher(http: http, limiter: ArtworkRateLimiter(interval: interval), headers: ["User-Agent": Self.userAgent])
        caa = ArtworkFetcher(http: http, limiter: ArtworkRateLimiter(interval: 0), headers: ["User-Agent": Self.userAgent])
    }

    public func find(_ q: ArtworkQuery) async throws -> ArtworkMatch? {
        let artist = ArtworkText.primaryArtist(q.artist)
        let albumLookup = q.cleanAlbum != nil
        let lucene = albumLookup ? "release:\"\(q.cleanAlbum ?? "")\" AND artist:\"\(artist)\""
                                 : "recording:\"\(ArtworkText.normalize(q.title))\" AND artist:\"\(artist)\""
        let json = try await mb.json("https://musicbrainz.org/ws/2/\(albumLookup ? "release" : "recording")",
                                     [("query", lucene), ("fmt", "json"), ("limit", "8")])
        for cand in Self.candidates(json, q, albumLookup: albumLookup) where cand.confidence >= ArtworkText.minimumConfidence {
            guard let url = URL(string: "https://coverartarchive.org/release/\(cand.mbid)/front-1200") else { continue }
            if await caa.exists(url) { return ArtworkMatch(url: url.absoluteString, confidence: cand.confidence) }
        }
        return nil
    }

    public func search(_ query: String, limit: Int) async throws -> [ArtworkCandidate] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, limit > 0 else { return [] }
        let json = try await mb.json("https://musicbrainz.org/ws/2/release",
                                     [("query", q), ("fmt", "json"), ("limit", String(min(max(limit, 8), 12)))])
        let parsed = Self.parseSearchReleases(json, query: q).prefix(min(limit, 6))
        return await withTaskGroup(of: ArtworkCandidate?.self) { group in
            for r in parsed {
                group.addTask {
                    guard let url = URL(string: "https://coverartarchive.org/release/\(r.mbid)/front-1200") else { return nil }
                    guard await caa.exists(url) else { return nil }
                    return ArtworkCandidate(url: url.absoluteString, source: .coverart, title: r.title, subtitle: r.artist, confidence: r.confidence)
                }
            }
            var out: [ArtworkCandidate] = []
            for await item in group { if let item { out.append(item) } }
            return out.sorted { $0.confidence > $1.confidence }
        }
    }

    static func parseSearchReleases(_ json: JSONValue?, query: String) -> [(mbid: String, title: String, artist: String, confidence: Double)] {
        var seen = Set<String>()
        var out: [(String, String, String, Double)] = []
        for r in json?["releases"]?.arrayValue ?? [] {
            guard let id = r["id"]?.stringValue, seen.insert(id).inserted,
                  let title = r["title"]?.stringValue else { continue }
            let artist = (r["artist-credit"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue ?? $0["artist"]?["name"]?.stringValue }.first ?? ""
            let c = ArtworkText.searchRelevance(query: query, title: title, subtitle: artist)
            out.append((id, title, artist, c))
        }
        return out.sorted { $0.3 > $1.3 }
    }

    /// Release ids, best first (a recording lists its releases).
    static func candidates(_ json: JSONValue?, _ q: ArtworkQuery, albumLookup: Bool) -> [(mbid: String, confidence: Double)] {
        var out: [(String, Double)] = []
        func artistName(_ r: JSONValue) -> String {
            (r["artist-credit"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue ?? $0["artist"]?["name"]?.stringValue }.first ?? ""
        }
        if albumLookup {
            for r in json?["releases"]?.arrayValue ?? [] {
                guard let id = r["id"]?.stringValue, let title = r["title"]?.stringValue else { continue }
                out.append((id, ArtworkText.confidence(query: q, candidateArtist: artistName(r), candidateName: title, albumLookup: true)))
            }
        } else {
            for rec in json?["recordings"]?.arrayValue ?? [] {
                guard let title = rec["title"]?.stringValue else { continue }
                let c = ArtworkText.confidence(query: q, candidateArtist: artistName(rec), candidateName: title, albumLookup: false)
                for rel in rec["releases"]?.arrayValue ?? [] {
                    if let id = rel["id"]?.stringValue { out.append((id, c)) }
                }
            }
        }
        return out.sorted { $0.1 > $1.1 }.prefix(4).map { (mbid: $0.0, confidence: $0.1) }
    }
}

/// Last.fm `album.getInfo` / `track.getInfo` with the app's own API key; the largest image, never the star placeholder.
public struct LastFmArtworkProvider: ArtworkProvider {
    public let id = ArtworkSourceID.lastfm
    let call: @Sendable (String, [(String, String)]) async throws -> JSONValue?
    let configured: @Sendable () -> Bool

    public init(call: @escaping @Sendable (String, [(String, String)]) async throws -> JSONValue?, configured: @escaping @Sendable () -> Bool) {
        self.call = call; self.configured = configured
    }

    public func find(_ q: ArtworkQuery) async throws -> ArtworkMatch? {
        guard configured() else { return nil }
        let artist = ArtworkText.primaryArtist(q.artist)
        if let album = q.album, q.cleanAlbum != nil {
            let v = try await call("album.getInfo", [("artist", artist), ("album", album), ("autocorrect", "1")])
            if let m = Self.parse(v?["album"], q, name: v?["album"]?["name"]?.stringValue, albumLookup: true) { return m }
        }
        let v = try await call("track.getInfo", [("artist", artist), ("track", q.title), ("autocorrect", "1")])
        let t = v?["track"]
        return Self.parse(t?["album"], q, name: t?["name"]?.stringValue, albumLookup: false, artistName: t?["artist"]?["name"]?.stringValue)
    }

    public func search(_ query: String, limit: Int) async throws -> [ArtworkCandidate] {
        guard configured() else { return [] }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, limit > 0 else { return [] }
        let v = try await call("album.search", [("album", q), ("limit", String(min(max(limit, 1), 15)))])
        return Array(Self.parseSearch(v, query: q).prefix(limit))
    }

    static func parseSearch(_ json: JSONValue?, query: String) -> [ArtworkCandidate] {
        var out: [ArtworkCandidate] = []
        for a in json?.at("results", "albummatches", "album")?.arrayValue ?? [] {
            guard let url = bestImage(a["image"]) else { continue }
            let name = a["name"]?.stringValue ?? ""
            let artist = a["artist"]?.stringValue ?? ""
            let c = ArtworkText.searchRelevance(query: query, title: name, subtitle: artist)
            out.append(ArtworkCandidate(url: url, source: .lastfm, title: name, subtitle: artist, confidence: c))
        }
        return ITunesArtworkProvider.dedupeAndLimit(out, limit: out.count)
    }

    static func parse(_ node: JSONValue?, _ q: ArtworkQuery, name: String?, albumLookup: Bool, artistName: String? = nil) -> ArtworkMatch? {
        guard let node, let url = bestImage(node["image"]) else { return nil }
        let artist = artistName ?? node["artist"]?.stringValue ?? q.artist
        let c = ArtworkText.confidence(query: q, candidateArtist: artist, candidateName: name ?? "", albumLookup: albumLookup)
        return ArtworkMatch(url: url, confidence: c)
    }

    /// Largest non-empty size; the grey star placeholder (hash 2a96cbd8…) counts as no image.
    static func bestImage(_ images: JSONValue?) -> String? {
        let order = ["mega", "extralarge", "large", "medium", "small"]
        var by: [String: String] = [:]
        for i in images?.arrayValue ?? [] {
            if let u = i["#text"]?.stringValue, !u.isEmpty, !u.contains("2a96cbd8b46e442fc41c2b86b821562f") { by[i["size"]?.stringValue ?? ""] = u }
        }
        for s in order { if let u = by[s] ?? (s == "mega" ? by[""] : nil) { return u } }
        return nil
    }
}

/// The user's own Plex library: the matched track's album cover, transcoded by Plex at use time (the token never
/// reaches the cache).
public struct PlexArtworkProvider: ArtworkProvider {
    public let id = ArtworkSourceID.plex
    let lookup: @Sendable (ArtworkQuery) async throws -> (thumb: String, confidence: Double)?
    let searchLookup: (@Sendable (String, Int) async throws -> [ArtworkCandidate])?

    public init(lookup: @escaping @Sendable (ArtworkQuery) async throws -> (thumb: String, confidence: Double)?,
                search: (@Sendable (String, Int) async throws -> [ArtworkCandidate])? = nil) {
        self.lookup = lookup
        self.searchLookup = search
    }

    public func find(_ q: ArtworkQuery) async throws -> ArtworkMatch? {
        try await lookup(q).map { ArtworkMatch(url: $0.thumb, confidence: $0.confidence) }
    }

    public func search(_ query: String, limit: Int) async throws -> [ArtworkCandidate] {
        if let searchLookup { return try await searchLookup(query, limit) }
        let q = ArtworkQuery(artist: query, album: nil, title: query)
        guard let m = try await find(q) else { return [] }
        return [ArtworkCandidate(url: m.url, source: .plex, title: query, subtitle: "Plex library", confidence: m.confidence)]
    }
}
