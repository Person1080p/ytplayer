import Foundation
import YTPCore

/// `YouTubeMusicAPI` over `InnerTubeClient` + parsers + `ResponseCache` (spec-server 2.3-2.9).
///
/// Request budget (docs/YOUTUBE-BUDGET.md): Home is one request (page 2 loads only when the user scrolls, through
/// `homeMore`); browse pages are served stale-while-revalidate; searches and radio are cached a day / 12 h;
/// a playlist fetch also stores its header, so the collection screen's header + tracks cost one request.
public final class YouTubeMusicClient: YouTubeMusicAPI, Sendable {
    // Search filter params, already percent-decoded (spec-server 2.5).
    static let songsFilter = "EgWKAQIIAWoKEAkQBRAKEAMQBA=="
    static let videosFilter = "EgWKAQIQAWoKEAkQBRAKEAMQBA=="
    static let artistsFilter = "EgWKAQIgAWoSEAUQCRAKEAMQEBAEEBUQDhAR"
    static let albumsFilter = "EgWKAQIYAWoSEAUQCRAKEAMQEBAEEBUQDhAR"

    static let minute = 60, hour = 3600, day = 86400
    /// How long an expired browse page may still be shown (while one background request refreshes it).
    static let browseStale = 7 * day

    let client: InnerTubeClient
    let cache: any ResponseCacheStore
    let settings: any KeyValueStore
    let clock: any Clock
    let random: any RandomSource
    let responses: ResponseCache

    public init(client: InnerTubeClient, cache: any ResponseCacheStore, settings: any KeyValueStore, clock: any Clock,
                random: any RandomSource = SystemRandom()) {
        self.client = client
        self.cache = cache
        self.settings = settings
        self.clock = clock
        self.random = random
        self.responses = ResponseCache(store: cache, clock: clock, log: client.log, governor: client.governor)
    }

    /// `yt:{profile}:{signedIn 0|1}:{kind}:{arg}`.
    func key(_ kind: String, _ arg: String) -> String {
        "yt:\(client.profile.rawValue):\(client.signedInNow() ? 1 : 0):\(kind):\(arg)"
    }

    static func queryKey(_ q: String) -> String { q.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    // MARK: Home

    /// The first page only (spec-server 2.4 prefetched page 2; here it loads when the user scrolls to the end).
    /// 30 min fresh, then shown stale for up to 12 h while one background request refreshes it.
    public func home(refresh: Bool) async throws -> HomeFeed {
        try await responses.cached(key("home-page", ""), ttl: 30 * Self.minute, refresh: refresh, staleFor: 12 * Self.hour) { [client] in
            let v = try await client.post("browse", body: ["browseId": "FEmusic_home"])
            let visitor = v.at("responseContext", "visitorData")?.stringValue
            return HomeFeed(shelves: PageParsers.parseShelves(v), continuation: PageParsers.homeContinuation(v, visitor: visitor))
        }
    }

    public func homeMore(token: String) async throws -> HomeFeed {
        guard let bar = token.firstIndex(of: "|") else { throw YTPError.badRequest("invalid continuation") }
        let visitor = String(token[..<bar])
        let t = String(token[token.index(after: bar)...])
        return try await responses.cached(key("home-more", Digest.sha1Hex(token)), ttl: 30 * Self.minute, refresh: false) { [client] in
            let vis = visitor.isEmpty ? nil : visitor
            let v = try await Self.postContinuation(client, token: t, visitor: vis)
            return HomeFeed(shelves: PageParsers.parseShelves(v), continuation: PageParsers.homeContinuation(v, visitor: vis))
        }
    }

    /// The token is tied to the session that got it: the first page's visitor goes in the body (and header).
    static func postContinuation(_ client: InnerTubeClient, token: String, visitor: String?) async throws -> JSONValue {
        var body: [String: JSONValue] = ["continuation": .string(token)]
        if let visitor { body["context"] = ["client": ["visitorData": .string(visitor)]] }
        return try await client.post("browse", body: .object(body))
    }

    // MARK: Search

    public func searchSongs(_ query: String, limit: Int) async throws -> [Track] {
        try await responses.cached(key("search", "\(limit):\(Self.queryKey(query))"), ttl: Self.day, refresh: false) { [client] in
            let v = try await client.post("search", body: ["query": .string(query), "params": .string(Self.songsFilter)])
            return Array(PageParsers.parseResponsiveItems(v).prefix(limit))
        }
    }

    public func searchVideos(_ query: String, limit: Int) async throws -> [Track] {
        try await responses.cached(key("search-videos", "\(limit):\(Self.queryKey(query))"), ttl: Self.day, refresh: false) { [client] in
            let v = try await client.post("search", body: ["query": .string(query), "params": .string(Self.videosFilter)])
            return Array(PageParsers.parseResponsiveItems(v).prefix(limit))
        }
    }

    public func searchAll(_ query: String, filter: SearchFilter?) async throws -> SearchResults {
        let params: String?
        switch filter {
        case .songs: return SearchResults(songs: try await searchSongs(query, limit: 30))
        case .artists: params = Self.artistsFilter
        case .albums: params = Self.albumsFilter
        case nil: params = nil
        }
        let k = key("search_all", "\(filter?.rawValue ?? "all"):\(Self.queryKey(query))")
        return try await responses.cached(k, ttl: Self.day, refresh: false) { [client] in
            var body: [String: JSONValue] = ["query": .string(query)]
            if let params { body["params"] = .string(params) }
            return PageParsers.parseSearch(try await client.post("search", body: .object(body)))
        }
    }

    // MARK: Artist / grid

    public func artist(id: String) async throws -> ArtistPage {
        try await responses.cached(key("artist", id), ttl: 12 * Self.hour, refresh: false, staleFor: Self.browseStale) { [client] in
            let v = try await client.post("browse", body: ["browseId": .string(id)])
            guard let page = PageParsers.parseArtist(v, id: id) else { throw YTPError.notFound("not an artist page") }
            return page
        }
    }

    public func artistID(forName name: String) async throws -> String? {
        let found = try await searchAll(name, filter: .artists)
        let want = NameNormalizer.normalize(name)
        let ids: [(String, String)] = ([found.top].compactMap { $0 } + found.artists)
            .filter { $0.kind == .artist }
            .compactMap { a in a.browseId.map { (NameNormalizer.normalize(a.title), $0) } }
        return (ids.first { $0.0 == want } ?? ids.first)?.1
    }

    public func browseGrid(id: String, params: String?) async throws -> GridPage {
        try await responses.cached(key("grid", "\(id):\(params ?? "")"), ttl: Self.day, refresh: false, staleFor: Self.browseStale) { [client] in
            var body: [String: JSONValue] = ["browseId": .string(id)]
            if let p = params { body["params"] = .string(p.removingPercentEncoding ?? p) }
            let v = try await client.post("browse", body: .object(body))
            // Grid pages now use a plain `musicHeaderRenderer` (title only), which the server's headerInfo misses.
            let title = PageParsers.headerInfo(v).title ?? JSONWalk.text(JSONWalk.firstDeep(v["header"], "musicHeaderRenderer")?["title"])
            return GridPage(title: title,
                            items: JSONWalk.findAll(v, "musicTwoRowItemRenderer").compactMap(RowParsers.parseTwoRow))
        }
    }

    // MARK: Watch playlist / playlists

    /// Cached per seed, not per limit: a stored list serves every limit it covers (or every limit, when the
    /// radio had no more pages), so radio, autofill and Discover from the same song share one request.
    public func watchPlaylist(videoId: String?, playlistId: String?, limit: Int) async throws -> [Track] {
        let k = key("watch2", "\(videoId ?? ""):\(playlistId ?? "")")
        if let hit = await responses.peek(k, as: WatchList.self), hit.fresh, hit.value.exhausted || hit.value.tracks.count >= limit {
            return Array(hit.value.tracks.prefix(limit))
        }
        let list = try await responses.cached(k, ttl: 12 * Self.hour, refresh: true) { [client] in
            try await Self.fetchWatchList(client, videoId: videoId, playlistId: playlistId, limit: limit)
        }
        return Array(list.tracks.prefix(limit))
    }

    struct WatchList: Codable, Sendable {
        var tracks: [Track]
        /// No continuation was left.
        var exhausted: Bool
    }

    static func watchBody(videoId: String?, playlistId: String?) throws -> JSONValue {
        var body: [String: JSONValue] = [
            "enablePersistentPlaylistPanel": true, "isAudioOnly": true, "tunerSettingValue": "AUTOMIX_SETTING_NORMAL",
        ]
        switch (videoId, playlistId) {
        case let (v?, p?):
            body["videoId"] = .string(v)
            body["playlistId"] = .string(p)
        case let (v?, nil):
            body["videoId"] = .string(v)
            body["playlistId"] = .string("RDAMVM" + v)
            body["watchEndpointMusicSupportedConfigs"] = [
                "watchEndpointMusicConfig": ["hasPersistentPlaylistPanel": true, "musicVideoType": "MUSIC_VIDEO_TYPE_ATV"],
            ]
        case let (nil, p?):
            body["playlistId"] = .string(p)
        case (nil, nil):
            throw YTPError.badRequest("video_id or playlist_id required")
        }
        return .object(body)
    }

    static func fetchWatchPlaylist(_ client: InnerTubeClient, videoId: String?, playlistId: String?, limit: Int) async throws -> [Track] {
        try await fetchWatchList(client, videoId: videoId, playlistId: playlistId, limit: limit).tracks
    }

    static func fetchWatchList(_ client: InnerTubeClient, videoId: String?, playlistId: String?, limit: Int) async throws -> WatchList {
        let v = try await client.post("next", body: try watchBody(videoId: videoId, playlistId: playlistId))
        var tracks = PageParsers.parsePanelItems(v)
        var token = PageParsers.findContinuation(v)
        var pages = 0
        while tracks.count < limit && pages < 5, let t = token {
            let next = try await client.post("next", body: ["continuation": .string(t), "enablePersistentPlaylistPanel": true, "isAudioOnly": true])
            let more = PageParsers.parsePanelItems(next)
            if more.isEmpty { token = nil; break }
            tracks += more
            token = PageParsers.findContinuation(next)
            pages += 1
        }
        return WatchList(tracks: JSONWalk.dedupe(tracks), exhausted: token == nil)
    }

    public func playlistTracks(id: String, limit: Int) async throws -> [Track] {
        let ttl = id == "LM" ? 10 * Self.minute : id.hasPrefix("MPRE") ? 7 * Self.day : 12 * Self.hour
        let stale = id == "LM" ? Self.day : Self.browseStale
        let infoKey = key("playlist-info", id)
        let responses = self.responses
        return try await responses.cached(key("playlist", "\(id):\(limit)"), ttl: ttl, refresh: false, staleFor: stale) { [client] in
            let (tracks, header) = try await Self.fetchPlaylistPage(client, id: id, limit: limit)
            // The collection screen asks for the header too: it comes with the first page.
            if let header, !id.hasPrefix("RD") { await responses.store(infoKey, header, ttl: 12 * Self.hour) }
            return tracks
        }
    }

    static func fetchPlaylistTracks(_ client: InnerTubeClient, id: String, limit: Int) async throws -> [Track] {
        try await fetchPlaylistPage(client, id: id, limit: limit).tracks
    }

    static func fetchPlaylistPage(_ client: InnerTubeClient, id: String, limit: Int) async throws -> (tracks: [Track], header: HeaderInfo?) {
        if id.hasPrefix("RD") { return (Array(try await fetchWatchPlaylist(client, videoId: nil, playlistId: id, limit: limit).prefix(limit)), nil) }
        let browseId = InnerTubeParsers.playlistBrowseId(id)
        let v = try await client.post("browse", body: ["browseId": .string(browseId)])
        let header = PageParsers.headerInfo(v)
        var tracks = PageParsers.parseResponsiveItems(v)
        var token = PageParsers.listContinuation(v)
        var pages = 0
        while tracks.count < limit && pages < 200, let t = token {
            let next = try await client.post("browse", body: ["continuation": .string(t)])
            let more = PageParsers.parseResponsiveItems(next)
            if more.isEmpty { break }
            tracks += more
            token = PageParsers.listContinuation(next)
            pages += 1
        }
        // Album rows don't carry artist/thumbnail: inherit them from the header.
        for i in tracks.indices {
            if tracks[i].artist.isEmpty { tracks[i].artist = header.artist ?? "" }
            if tracks[i].thumbnail == nil { tracks[i].thumbnail = header.thumbnail }
            if tracks[i].album == nil && browseId.hasPrefix("MPRE") { tracks[i].album = header.title }
        }
        return (Array(JSONWalk.dedupe(tracks).prefix(limit)), header)
    }

    public func playlistInfo(id: String) async throws -> HeaderInfo {
        let browseId = id.hasPrefix("MPSP") ? id : InnerTubeParsers.playlistBrowseId(id)
        return try await responses.cached(key("playlist-info", id), ttl: 12 * Self.hour, refresh: false, staleFor: Self.browseStale) { [client] in
            PageParsers.headerInfo(try await client.post("browse", body: ["browseId": .string(browseId)]))
        }
    }

    // MARK: Podcasts

    public func podcast(id: String) async throws -> TrackPage {
        let pl = id.hasPrefix("MPSP") ? String(id.dropFirst(4)) : id
        return try await responses.cached(key("podcast", pl), ttl: Self.hour, refresh: false, staleFor: Self.day) { [client] in
            PageParsers.trackPage(try await client.post("browse", body: ["browseId": .string("VL" + pl)]))
        }
    }

    public func podcastMore(token: String) async throws -> TrackPage {
        try await responses.cached(key("podcast-more", Digest.sha1Hex(token)), ttl: Self.hour, refresh: false) { [client] in
            PageParsers.trackPage(try await client.post("browse", body: ["continuation": .string(token)]))
        }
    }

    // MARK: Player (song info, history)

    func playerBody(_ videoId: String) async -> JSONValue {
        let sts = await client.signatureTimestamp()
        return [
            "videoId": .string(videoId),
            "playbackContext": ["contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS", "signatureTimestamp": .number(Double(sts))]],
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]
    }

    public func songInfo(videoId: String) async throws -> Track {
        try await responses.cached("yt:song:\(videoId)", ttl: 30 * Self.day, refresh: false) { [client] in
            var playerError: YTPError?
            do {
                let v = try await client.post("player", body: await self.playerBody(videoId))
                if let t = PageParsers.songInfo(v, videoId: videoId) { return t }
            } catch {
                playerError = YTPError.wrap(error)
                if playerError == .cancelled || playerError.map({ if case .rateLimited = $0 { return true }; return false }) == true {
                    throw playerError ?? .cancelled
                }
            }
            // Fallback (spec-server 2.9 iOS risk note): the first panel item of `next`.
            let n = try await client.post("next", body: ["videoId": .string(videoId), "isAudioOnly": true, "enablePersistentPlaylistPanel": true])
            if let t = PageParsers.parsePanelItems(n).first(where: { $0.videoId == videoId }) { return t }
            throw playerError ?? YTPError.notFound("no videoDetails for \(videoId)")
        }
    }

    public func likedSongs(limit: Int) async throws -> [Track] {
        guard client.signedInNow() else {
            throw YTPError.notConfigured("Liked songs need your YouTube Music sign-in (switch off Fresh start, or sign in in Settings)")
        }
        return try await playlistTracks(id: "LM", limit: limit)
    }

    public func addToHistory(videoId: String) async throws {
        let creds = client.activeCreds()
        guard case .cookie(let cookie) = creds else {
            throw YTPError.notConfigured("YouTube history needs your YouTube Music sign-in")
        }
        let v = try await client.post("player", body: await playerBody(videoId), creds: creds)
        guard let base = v.at("playbackTracking", "videostatsPlaybackUrl", "baseUrl")?.stringValue else {
            let status = v.at("playabilityStatus", "status")?.stringValue ?? "?"
            let reason = v.at("playabilityStatus", "reason")?.stringValue ?? "no reason given"
            await client.invalidateSignatureTimestamp()
            throw YTPError.unavailable("YouTube's player response has no history URL (\(status): \(reason))")
        }
        let cpn = random.string(length: 16, alphabet: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        guard let url = URLEncoding.url(base, query: [("ver", "2"), ("c", "WEB_REMIX"), ("cpn", cpn)]) else {
            throw YTPError.unavailable("YouTube's history URL is invalid")
        }
        let headers = ["user-agent": InnerTubeClient.userAgent, "origin": InnerTubeClient.origin]
        let started = clock.now()
        let resp = try await client.get(url, headers: headers, cookie: cookie)
        client.log.record(kind: "history", endpoint: "videostats", detail: videoId, outcome: resp.isSuccess ? "ok" : "http-error",
                          status: resp.status, ms: Int(clock.now().timeIntervalSince(started) * 1000), attempt: 1, error: nil,
                          at: clock.unixNow())
        guard resp.isSuccess else { throw YTPError.http(status: resp.status, message: "history ping failed: \(resp.status)") }
    }

    /// Waits for background revalidations (tests, simulations).
    public func drainBackground() async { await responses.drain() }

    /// Hourly purge of week-old cache entries.
    public func purgeCache() async { await responses.purge() }
}

/// `matching::normalize` (spec-server 6.9) for `artistID(forName:)`: YTPYouTube can't import YTPData's `Matching`.
enum NameNormalizer {
    private static let brackets = try? NSRegularExpression(pattern:
        #"(?i)[\(\[][^\)\]]*(official|video|audio|lyric|lyrics|visuali[sz]er|remaster(ed)?|explicit|clean|hd|hq|4k|mv|m/v|feat\.?|ft\.?|with |prod\.?|from |version|edit)[^\)\]]*[\)\]]"#)
    private static let feat = try? NSRegularExpression(pattern: #"(?i)\s+(feat\.?|ft\.?|featuring)\s+.*$"#)
    private static let dashSuffix = try? NSRegularExpression(pattern:
        #"(?i)\s+-\s+(\d{4}\s+)?remaster(ed)?.*$|\s+-\s+(radio|single|album) (edit|version).*$"#)
    private static let nonAlnum = try? NSRegularExpression(pattern: #"[^\p{L}\p{N}]+"#)

    static func normalize(_ input: String) -> String {
        func replace(_ re: NSRegularExpression?, _ s: String, _ with: String, all: Bool = true) -> String {
            guard let re else { return s }
            let range = NSRange(s.startIndex..., in: s)
            if all { return re.stringByReplacingMatches(in: s, range: range, withTemplate: with) }
            guard let m = re.firstMatch(in: s, range: range), let r = Range(m.range, in: s) else { return s }
            return s.replacingCharacters(in: r, with: with)
        }
        var s = replace(brackets, input, " ")
        s = replace(feat, s, "", all: false)
        s = replace(dashSuffix, s, "", all: false)
        s = s.lowercased().replacingOccurrences(of: "&", with: " and ").replacingOccurrences(of: " - topic", with: "")
        s = replace(nonAlnum, s, " ")
        return s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
