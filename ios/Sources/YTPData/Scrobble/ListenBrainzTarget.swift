import Foundation
import YTPCore

/// Builds the ListenBrainz submission JSON (https://listenbrainz.readthedocs.io/en/latest/users/json.html).
public enum ListenBrainzPayload {
    public static let clientName = "YTP Music"

    /// `listen_type` `playing_now` (no `listened_at`), `single` (one listen) or `import` (several).
    public static func body(type: String, listens: [ScrobbleListen], clientVersion: String) -> Data {
        let payload: [[String: Any]] = listens.map { l in
            var entry: [String: Any] = ["track_metadata": trackMetadata(l.track, clientVersion: clientVersion)]
            if type != "playing_now" { entry["listened_at"] = l.listenedAt }
            return entry
        }
        let root: [String: Any] = ["listen_type": type, "payload": payload]
        return (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])) ?? Data()
    }

    static func trackMetadata(_ t: Track, clientVersion: String) -> [String: Any] {
        var info: [String: Any] = ["media_player": clientName, "submission_client": clientName,
                                   "submission_client_version": clientVersion]
        if let d = t.duration, d > 0 { info["duration_ms"] = d * 1000 }
        let id = t.videoId
        if MediaID.isPlexId(id) { info["music_service_name"] = "Plex" }
        else if MediaID.isJellyfinId(id) { info["music_service_name"] = "Jellyfin" }
        else if MediaID.isLocalId(id) { info["music_service_name"] = "Local files" }
        else if MediaID.isYouTubeId(id) {
            info["music_service"] = "youtube.com"
            info["origin_url"] = "https://music.youtube.com/watch?v=\(id)"
            info["youtube_id"] = id
        }
        var meta: [String: Any] = ["artist_name": t.artist, "track_name": t.title, "additional_info": info]
        if let a = t.album, !a.isEmpty { meta["release_name"] = a }
        return meta
    }
}

/// ListenBrainz and any ListenBrainz-compatible server (Maloja `/apis/listenbrainz`, Koito, multi-scrobbler, ...):
/// `Authorization: Token <token>`, `POST <base>/1/submit-listens`, `GET <base>/1/validate-token`.
public final class ListenBrainzTarget: ScrobbleTarget, @unchecked Sendable {
    public static let officialBase = "https://api.listenbrainz.org"
    public static let labsSimilarAPI = "https://labs.api.listenbrainz.org/similar-recordings/json"
    /// `MAX_LISTENS_PER_REQUEST` of the official server.
    public static let batchLimit = 1000
    public static let clientVersion = "1.0"
    static let mbidTTL = 30 * 86400
    static let mbidNegativeTTL = 7 * 86400
    static let topTTL = 6 * 3600
    static let similarTTL = 7 * 86400

    public let id: String
    public let displayName: String
    public var maxBatch: Int { Self.batchLimit }
    public var supportsCustomPlaylists: Bool { true }
    let http: any HTTPTransport
    let settings: any KeyValueStore
    let secrets: any SecretStore
    let cache: (any ResponseCacheStore)?
    let clock: any Clock
    let gate: RateLimitGate
    let tokenKey: String
    let usernameKey: String
    /// nil = not configured (custom server without a URL).
    let baseURL: @Sendable () -> String?

    init(id: String, displayName: String, http: any HTTPTransport, settings: any KeyValueStore, secrets: any SecretStore,
         cache: (any ResponseCacheStore)? = nil, clock: any Clock,
         tokenKey: String, usernameKey: String, baseURL: @escaping @Sendable () -> String?) {
        self.id = id; self.displayName = displayName; self.http = http; self.settings = settings; self.secrets = secrets
        self.cache = cache; self.clock = clock
        self.tokenKey = tokenKey; self.usernameKey = usernameKey; self.baseURL = baseURL
        gate = RateLimitGate(clock: clock)
    }

    public var token: String? { secrets.secret(tokenKey).flatMap { $0.isEmpty ? nil : $0 } }
    public var isConnected: Bool { token != nil && endpoint("1/validate-token") != nil }
    public var username: String? { settings.string(usernameKey).flatMap { $0.isEmpty ? nil : $0 } }

    /// The base URL as the user typed it, normalised (no trailing slash, a pasted `/1/submit-listens` removed).
    public static func normalizeBase(_ s: String) -> String? {
        var u = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while u.hasSuffix("/") { u.removeLast() }
        for tail in ["/1/submit-listens", "/1/validate-token", "/1"] where u.hasSuffix(tail) { u.removeLast(tail.count) }
        guard let url = URL(string: u), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host != nil else { return nil }
        return u
    }

    func endpoint(_ path: String) -> URL? {
        guard let b = baseURL().flatMap(Self.normalizeBase) else { return nil }
        return URL(string: b + "/" + path)
    }

    /// Stores the token and checks it; the token is removed again when invalid.
    public func connect(token: String) async throws -> String {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { throw YTPError.badRequest("Enter your token") }
        secrets.setSecret(tokenKey, t)
        do { return try await validate() } catch {
            secrets.setSecret(tokenKey, nil)
            settings.deleteAll(withPrefix: usernameKey)
            throw error
        }
    }

    public func disconnect() {
        secrets.setSecret(tokenKey, nil)
        settings.deleteAll(withPrefix: usernameKey)
    }

    private func authorized(_ method: HTTPRequest.Method, _ url: URL, body: Data? = nil) throws -> HTTPRequest {
        guard let token else { throw ScrobbleError.rejected("\(displayName) is not connected") }
        var headers = ["Authorization": "Token \(token)", "User-Agent": "YTP Music/\(Self.clientVersion)"]
        if body != nil { headers["Content-Type"] = "application/json" }
        return HTTPRequest(method: method, url: url, headers: headers, body: body, timeout: 20)
    }

    private func send(_ req: HTTPRequest) async throws -> HTTPResponse {
        try gate.check()
        let res: HTTPResponse
        do { res = try await http.send(req) } catch { throw ScrobbleError.retry(after: nil, "\(displayName): \(YTPError.wrap(error).message)") }
        gate.observe(res)
        switch res.status {
        case 200..<300: return res
        case 429:
            let wait = gate.retryAfter(res)
            gate.block(for: wait)
            throw ScrobbleError.retry(after: wait, "\(displayName) rate limit")
        case 400, 413, 422: throw ScrobbleError.rejected("\(displayName) HTTP \(res.status): \(Self.errorText(res))")
        case 401, 403: throw ScrobbleError.retry(after: nil, "\(displayName): token not accepted (HTTP \(res.status))")
        default: throw ScrobbleError.retry(after: nil, "\(displayName) HTTP \(res.status)")
        }
    }

    static func errorText(_ res: HTTPResponse) -> String {
        (try? JSONValue.parse(res.body))?["error"]?.stringValue ?? ""
    }

    public func nowPlaying(_ track: Track) async throws {
        guard let url = endpoint("1/submit-listens") else { throw ScrobbleError.rejected("\(displayName) is not configured") }
        let body = ListenBrainzPayload.body(type: "playing_now", listens: [ScrobbleListen(track: track, listenedAt: 0)], clientVersion: Self.clientVersion)
        _ = try await send(try authorized(.post, url, body: body))
    }

    public func scrobble(_ listens: [ScrobbleListen]) async throws {
        guard !listens.isEmpty else { return }
        guard let url = endpoint("1/submit-listens") else { throw ScrobbleError.rejected("\(displayName) is not configured") }
        for chunk in stride(from: 0, to: listens.count, by: maxBatch).map({ Array(listens[$0..<min($0 + maxBatch, listens.count)]) }) {
            let body = ListenBrainzPayload.body(type: chunk.count == 1 ? "single" : "import", listens: chunk, clientVersion: Self.clientVersion)
            _ = try await send(try authorized(.post, url, body: body))
        }
    }

    /// `GET /1/validate-token`; returns and remembers `user_name`.
    public func validate() async throws -> String {
        guard let url = endpoint("1/validate-token") else { throw YTPError.notConfigured("Enter the server URL first") }
        let res: HTTPResponse
        do { res = try await send(try authorized(.get, url)) } catch let e as ScrobbleError {
            throw YTPError.unavailable(e.message)
        }
        let name = try Self.parseValidation(res.body)
        settings.set(usernameKey, name)
        return name
    }

    /// `{"code":200,"message":"Token valid.","valid":true,"user_name":"x"}`. Servers without a user name (some compatible ones) give "".
    static func parseValidation(_ body: Data) throws -> String {
        guard let v = try? JSONValue.parse(body) else { throw YTPError.decoding("Unexpected answer from the server") }
        guard v["valid"]?.boolValue == true else { throw YTPError.badRequest(v["message"]?.stringValue ?? "Token invalid") }
        return v["user_name"]?.stringValue ?? ""
    }

    // MARK: Full first-class features (loves/feedback, top & recent listens, JSPF playlists, recommendations)

    private func requireUsername() async throws -> String {
        if let u = username, !u.isEmpty { return u }
        let validated = try await validate()
        guard !validated.isEmpty else {
            throw YTPError.unavailable("\(displayName) didn't provide a username for this token")
        }
        return validated
    }

    private func encodedPathComponent(_ s: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func getJSON(_ path: String, query: [(String, String)] = [], auth: Bool = true) async throws -> (status: Int, json: JSONValue?) {
        guard let base = endpoint(path) else { throw YTPError.notConfigured("\(displayName) is not configured") }
        let url: URL
        if query.isEmpty {
            url = base
        } else {
            guard let built = URLEncoding.url(base.absoluteString, query: query) else { throw YTPError.badRequest("bad request") }
            url = built
        }
        var headers = ["User-Agent": "YTP Music/\(Self.clientVersion)"]
        if auth, let token { headers["Authorization"] = "Token \(token)" }
        let req = HTTPRequest(method: .get, url: url, headers: headers, timeout: 20)
        try? gate.check()
        let res = try await http.send(req)
        gate.observe(res)
        if res.status == 429 {
            let wait = gate.retryAfter(res)
            gate.block(for: wait)
            throw YTPError.rateLimited("\(displayName) rate limit")
        }
        if res.status == 204 { return (204, nil) }
        if res.status == 404 || res.status == 405 || res.status == 501 { return (res.status, nil) }
        guard (200..<300).contains(res.status) else {
            let msg = Self.errorText(res)
            throw YTPError.unavailable("\(displayName) HTTP \(res.status)\(msg.isEmpty ? "" : ": \(msg)")")
        }
        return (res.status, try? JSONValue.parse(res.body))
    }

    /// Resolves a MusicBrainz recording MBID via `GET /1/metadata/lookup/` (cached in `api_cache`).
    public func lookupRecordingMBID(artist: String, title: String) async -> String? {
        let cleanArtist = Format.firstArtist(artist)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanArtist.isEmpty, !cleanTitle.isEmpty else { return nil }
        let cacheKey = "\(id):mbid:\(Matching.nameKey(artist: cleanArtist, title: cleanTitle))"
        if let e = cache?.entry(cacheKey), e.expiresAt > clock.unixNow() {
            return e.value.isEmpty ? nil : e.value
        }
        let query = [("artist_name", cleanArtist), ("recording_name", cleanTitle)]
        guard let (status, v) = try? await getJSON("1/metadata/lookup/", query: query, auth: false),
              status == 200 else { return nil }
        let mbid = v?["recording_mbid"]?.stringValue ?? ""
        cache?.put(cacheKey, value: mbid, expiresAt: clock.unixNow() + (mbid.isEmpty ? Self.mbidNegativeTTL : Self.mbidTTL))
        return mbid.isEmpty ? nil : mbid
    }

    public func lovedTracks() async throws -> [LastFmTrackRef] {
        guard isConnected else { throw YTPError.notConfigured("Connect \(displayName) in Settings first") }
        let user = try await requireUsername()
        var out: [LastFmTrackRef] = []
        var offset = 0
        let pageSize = 100
        let maxTotal = 5000
        while offset < maxTotal {
            let (status, v) = try await getJSON(
                "1/feedback/user/\(encodedPathComponent(user))/get-feedback",
                query: [("score", "1"), ("metadata", "true"), ("count", String(pageSize)), ("offset", String(offset))]
            )
            if status == 404 || status == 405 || status == 501 {
                throw YTPError.unavailable("\(displayName) doesn't support loved tracks")
            }
            guard let v, let list = v["feedback"]?.arrayValue else { break }
            for entry in list {
                let meta = entry["track_metadata"]
                let artist = meta?["artist_name"]?.stringValue ?? ""
                let title = meta?["track_name"]?.stringValue ?? ""
                guard !artist.isEmpty, !title.isEmpty else { continue }
                let album = meta?["release_name"]?.stringValue
                let durMs = meta?.at("additional_info", "duration_ms")?.intValue
                let mbid = entry["recording_mbid"]?.stringValue ?? meta?.at("mbid_mapping", "recording_mbid")?.stringValue
                let msid = entry["recording_msid"]?.stringValue
                if let mbid, !mbid.isEmpty {
                    let k = "\(id):mbid:\(Matching.nameKey(artist: artist, title: title))"
                    cache?.put(k, value: mbid, expiresAt: clock.unixNow() + Self.mbidTTL)
                }
                out.append(LastFmTrackRef(artist: artist, title: title, match: 1,
                                          album: album?.isEmpty == true ? nil : album,
                                          duration: durMs.map { $0 / 1000 },
                                          recordingMBID: mbid, recordingMSID: msid))
            }
            let totalCount = v["total_count"]?.intValue ?? 0
            if list.count < pageSize || (totalCount > 0 && offset + list.count >= totalCount) { break }
            offset += list.count
        }
        return out
    }

    public func setLoved(artist: String, title: String, loved: Bool, recordingMBID: String?, recordingMSID: String?) async throws {
        guard let url = endpoint("1/feedback/recording-feedback") else {
            throw YTPError.notConfigured("\(displayName) is not configured")
        }
        var payload: [String: Any] = ["score": loved ? 1 : 0]
        if let mbid = recordingMBID, !mbid.isEmpty {
            payload["recording_mbid"] = mbid
        } else if let msid = recordingMSID, !msid.isEmpty {
            payload["recording_msid"] = msid
        } else if let resolved = await lookupRecordingMBID(artist: artist, title: title) {
            payload["recording_mbid"] = resolved
        } else {
            throw YTPError.notFound("Couldn't find MusicBrainz recording ID for \(artist) - \(title)")
        }
        let body = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        do {
            _ = try await send(try authorized(.post, url, body: body))
        } catch let e as ScrobbleError {
            throw YTPError.unavailable(e.message)
        }
    }

    public func isLoved(_ track: Track) async -> Bool? {
        guard isConnected, let user = username, !user.isEmpty else { return nil }
        guard let mbid = await lookupRecordingMBID(artist: track.artist, title: track.title) else { return nil }
        guard let (status, v) = try? await getJSON(
            "1/feedback/user/\(encodedPathComponent(user))/get-feedback-for-recordings",
            query: [("recording_mbids", mbid)]
        ), status == 200, let feedback = v?["feedback"]?.arrayValue else { return nil }
        guard let first = feedback.first, let score = first["score"]?.intValue else { return false }
        return score == 1
    }

    private static func statsRange(for period: String) -> String {
        switch period.lowercased() {
        case "7day", "week": return "week"
        case "1month", "month": return "month"
        case "3month", "quarter": return "quarter"
        case "6month", "half_yearly": return "half_yearly"
        case "12month", "year": return "year"
        default: return "all_time"
        }
    }

    public func topTracks(period: String, limit: Int) async throws -> [LastFmTrackRef] {
        guard isConnected else { return [] }
        let user = try await requireUsername()
        let range = Self.statsRange(for: period)
        let key = "\(id):top:\(user):\(range):\(limit)"
        if let cached = cachedRefs(key) { return cached }
        let (status, v) = try await getJSON(
            "1/stats/user/\(encodedPathComponent(user))/recordings",
            query: [("range", range), ("count", String(min(limit, 100)))]
        )
        if status == 204 || status == 404 || status == 405 || status == 501 {
            // Minimal custom servers (e.g. Maloja/Koito) or brand-new accounts without stats fall back to recent listens.
            return try await recentTracks(limit: limit)
        }
        let recs = v?.at("payload", "recordings")?.arrayValue ?? []
        let refs: [LastFmTrackRef] = recs.compactMap { r in
            guard let a = r["artist_name"]?.stringValue, let n = r["track_name"]?.stringValue,
                  !a.isEmpty, !n.isEmpty else { return nil }
            let alb = r["release_name"]?.stringValue
            let mbid = r["recording_mbid"]?.stringValue
            return LastFmTrackRef(artist: a, title: n, match: 1, album: alb?.isEmpty == true ? nil : alb, recordingMBID: mbid)
        }
        if refs.isEmpty { return try await recentTracks(limit: limit) }
        storeRefs(key, refs, ttl: Self.topTTL)
        return refs
    }

    public func recentTracks(limit: Int) async throws -> [LastFmTrackRef] {
        guard isConnected else { return [] }
        let user = try await requireUsername()
        let (status, v) = try await getJSON(
            "1/user/\(encodedPathComponent(user))/listens",
            query: [("count", String(min(max(limit, 1), 100)))]
        )
        guard status == 200, let listens = v?.at("payload", "listens")?.arrayValue else { return [] }
        var seen = Set<String>()
        var out: [LastFmTrackRef] = []
        for entry in listens {
            let meta = entry["track_metadata"]
            guard let a = meta?["artist_name"]?.stringValue, let n = meta?["track_name"]?.stringValue,
                  !a.isEmpty, !n.isEmpty else { continue }
            let k = Matching.nameKey(artist: a, title: n)
            guard seen.insert(k).inserted else { continue }
            let alb = meta?["release_name"]?.stringValue
            let durMs = meta?.at("additional_info", "duration_ms")?.intValue
            let mbid = meta?.at("mbid_mapping", "recording_mbid")?.stringValue ?? meta?.at("additional_info", "recording_mbid")?.stringValue
            let msid = entry["recording_msid"]?.stringValue
            out.append(LastFmTrackRef(artist: a, title: n, match: 1,
                                      album: alb?.isEmpty == true ? nil : alb,
                                      duration: durMs.map { $0 / 1000 },
                                      recordingMBID: mbid, recordingMSID: msid))
        }
        return out
    }

    public func similarTracks(artist: String, title: String, limit: Int) async throws -> [LastFmTrackRef] {
        // ListenBrainz Labs similar-recordings is only meaningful for official ListenBrainz.
        guard id == ScrobbleTargetID.listenbrainz else { return [] }
        let key = "\(id):similar:\(limit):\(Matching.primaryArtist(artist))|\(Matching.normalize(title))"
        if let cached = cachedRefs(key) { return cached }
        guard let mbid = await lookupRecordingMBID(artist: artist, title: title) else { return [] }
        guard let url = URL(string: Self.labsSimilarAPI) else { return [] }
        let payload: [[String: Any]] = [[
            "recording_mbid": mbid,
            "algorithm": "session_based_days_7500_session_300_contribution_5_threshold_10_limit_100_filter_True_skip_30",
        ]]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return [] }
        let req = HTTPRequest(method: .post, url: url,
                              headers: ["Content-Type": "application/json", "User-Agent": "YTP Music/\(Self.clientVersion)"],
                              body: body, timeout: 12)
        guard let res = try? await http.send(req), (200..<300).contains(res.status),
              let arr = (try? JSONValue.parse(res.body))?.arrayValue else { return [] }
        var out: [LastFmTrackRef] = []
        for item in arr.prefix(limit) {
            guard let a = item["artist_credit_name"]?.stringValue, let n = item["recording_name"]?.stringValue,
                  !a.isEmpty, !n.isEmpty else { continue }
            let score = item["score"]?.doubleValue ?? 1
            let recMBID = item["recording_mbid"]?.stringValue
            out.append(LastFmTrackRef(artist: a, title: n, match: score, recordingMBID: recMBID))
        }
        storeRefs(key, out, ttl: Self.similarTTL)
        return out
    }

    public func recommendedTracks(limit: Int) async throws -> [LastFmTrackRef] {
        guard isConnected else { return [] }
        let user = try await requireUsername()
        let key = "\(id):recommended:\(user):\(limit)"
        if let cached = cachedRefs(key) { return cached }
        // Prefer ListenBrainz's "Created for you" playlists (Weekly Exploration / Weekly Jams), which already carry
        // artist + track metadata with zero extra MBID lookups; fall back to top tracks / recent listens.
        let createdFor = (try? await fetchJSPFPlaylistList("1/user/\(encodedPathComponent(user))/playlists/createdfor", count: 10, createdForYou: true)) ?? []
        let pick = createdFor.first { $0.title.lowercased().contains("exploration") }
            ?? createdFor.first { $0.title.lowercased().contains("jams") }
            ?? createdFor.first
        var refs: [LastFmTrackRef] = []
        if let pick, let fetched = try? await fetchJSPFPlaylist(mbid: pick.id), !fetched.tracks.isEmpty {
            refs = Array(fetched.tracks.prefix(limit))
        } else {
            refs = Array((try? await topTracks(period: "1month", limit: limit))?.prefix(limit) ?? [])
        }
        if !refs.isEmpty { storeRefs(key, refs, ttl: Self.topTTL) }
        return refs
    }

    public func listPlaylists() async throws -> [ScrobbleRemotePlaylist] {
        guard isConnected else { throw YTPError.notConfigured("Connect \(displayName) in Settings first") }
        let user = try await requireUsername()
        let enc = encodedPathComponent(user)
        async let created = (try? fetchJSPFPlaylistList("1/user/\(enc)/playlists/createdfor", count: 20, createdForYou: true)) ?? []
        async let owned = (try? fetchJSPFPlaylistList("1/user/\(enc)/playlists", count: 50, createdForYou: false)) ?? []
        let a = await created
        let b = await owned
        var seen = Set<String>()
        var out: [ScrobbleRemotePlaylist] = []
        for p in a + b where seen.insert(p.id).inserted { out.append(p) }
        out.append(contentsOf: smartPlaylists())
        return out
    }

    private func fetchJSPFPlaylistList(_ path: String, count: Int, createdForYou: Bool) async throws -> [ScrobbleRemotePlaylist] {
        let (status, v) = try await getJSON(path, query: [("count", String(count)), ("offset", "0")])
        guard status == 200, let arr = v?["playlists"]?.arrayValue else { return [] }
        return arr.compactMap { entry -> ScrobbleRemotePlaylist? in
            let pl = entry["playlist"] ?? entry
            guard let ident = pl["identifier"]?.stringValue,
                  let mbid = Self.playlistMBID(from: ident),
                  let title = pl["title"]?.stringValue, !title.isEmpty else { return nil }
            let creator = pl["creator"]?.stringValue
            let tracksCount = pl["track"]?.arrayValue?.count
            let subtitle = createdForYou ? "Created for you" : (creator.map { "By \($0)" })
            return ScrobbleRemotePlaylist(id: mbid, serviceId: id, title: title, creator: creator,
                                          subtitle: subtitle, trackCount: tracksCount, isCreatedForYou: createdForYou)
        }
    }

    public func fetchPlaylist(remoteId: String) async throws -> ScrobbleFetchedPlaylist {
        if let smart = try await fetchSmartPlaylist(remoteId) { return smart }
        guard let mbid = Self.playlistMBID(from: remoteId) else {
            throw YTPError.badRequest("Invalid playlist ID")
        }
        return try await fetchJSPFPlaylist(mbid: mbid)
    }

    /// Fetches one JSPF playlist by MBID (`GET /1/playlist/<mbid>`). Works for public playlists on official ListenBrainz even without a token.
    public func fetchJSPFPlaylist(mbid: String) async throws -> ScrobbleFetchedPlaylist {
        let (status, v) = try await getJSON("1/playlist/\(encodedPathComponent(mbid))", auth: isConnected)
        if status == 404 { throw YTPError.notFound("Playlist not found on \(displayName)") }
        if status == 405 || status == 501 { throw YTPError.unavailable("\(displayName) doesn't support playlists") }
        guard let pl = v?["playlist"] else { throw YTPError.decoding("Unexpected playlist format from \(displayName)") }
        return Self.parseJSPFPlaylist(pl)
    }

    /// Extracts a playlist UUID from a ListenBrainz / custom URL (`https://listenbrainz.org/playlist/<uuid>`) or bare UUID.
    public static func playlistMBID(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate: String
        if let r = trimmed.range(of: "/playlist/", options: .caseInsensitive) {
            let tail = trimmed[r.upperBound...]
            let stop = tail.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? tail.endIndex
            candidate = String(tail[..<stop])
        } else {
            candidate = trimmed
        }
        guard UUID(uuidString: candidate) != nil else { return nil }
        return candidate.lowercased()
    }

    static func parseJSPFPlaylist(_ pl: JSONValue) -> ScrobbleFetchedPlaylist {
        let title = pl["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Playlist"
        let creator = pl["creator"]?.stringValue
        var firstThumb: String?
        let tracks: [LastFmTrackRef] = (pl["track"]?.arrayValue ?? []).compactMap { t in
            let name = t["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let artist = t["creator"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty, !artist.isEmpty else { return nil }
            let album = t["album"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let dur = t["duration"]?.intValue.flatMap { $0 > 0 ? $0 / 1000 : nil }
            let ext = t.at("extension", "https://musicbrainz.org/doc/jspf#track")
            let add = ext?["additional_metadata"]
            if firstThumb == nil,
               let rel = add?["caa_release_mbid"]?.stringValue, !rel.isEmpty,
               let caaId = add?["caa_id"]?.intValue, caaId > 0 {
                firstThumb = "https://coverartarchive.org/release/\(rel)/\(caaId)-500.jpg"
            }
            let mbid = t["identifier"]?.arrayValue?.first?.stringValue.flatMap { s -> String? in
                guard let r = s.range(of: "/recording/") else { return nil }
                return String(s[r.upperBound...])
            }
            return LastFmTrackRef(artist: artist, title: name, match: 1,
                                  album: album?.isEmpty == true ? nil : album, duration: dur, recordingMBID: mbid)
        }
        return ScrobbleFetchedPlaylist(title: title, creator: creator, thumbnail: firstThumb, tracks: tracks)
    }

    private func cachedRefs(_ key: String) -> [LastFmTrackRef]? {
        guard let e = cache?.entry(key), e.expiresAt > clock.unixNow(), let data = e.value.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([LastFmTrackRef].self, from: data)
    }

    private func storeRefs(_ key: String, _ refs: [LastFmTrackRef], ttl: Int) {
        guard let data = try? JSONEncoder().encode(refs), let s = String(data: data, encoding: .utf8) else { return }
        cache?.put(key, value: s, expiresAt: clock.unixNow() + ttl)
    }
}
