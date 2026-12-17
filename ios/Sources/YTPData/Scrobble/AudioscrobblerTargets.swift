import Foundation
import YTPCore

/// Last.fm as a `ScrobbleTarget`: wraps `LastFmClient` with the full first-class feature set.
public final class LastFmTarget: ScrobbleTarget, @unchecked Sendable {
    public let id = ScrobbleTargetID.lastfm
    public let displayName = "Last.fm"
    /// `track.scrobble` accepts up to 50 tracks.
    public let maxBatch = 50
    let client: LastFmClient
    init(client: LastFmClient) { self.client = client }

    public var isConnected: Bool { client.hasSession }
    public var username: String? { client.session().flatMap { $0.user.isEmpty ? nil : $0.user } }
    public func nowPlaying(_ track: Track) async throws { try await client.updateNowPlaying(track) }
    public func scrobble(_ listens: [ScrobbleListen]) async throws { try await client.scrobble(listens) }
    public func validate() async throws -> String {
        _ = try await client.call("user.getInfo", [("user", username ?? "")], signed: false, withSession: false)
        return username ?? ""
    }

    public func lovedTracks() async throws -> [LastFmTrackRef] { try await client.lovedTracks() }
    public func setLoved(artist: String, title: String, loved: Bool, recordingMBID: String?, recordingMSID: String?) async throws {
        try await client.setLoved(artist: artist, title: title, loved: loved)
    }
    public func isLoved(_ track: Track) async -> Bool? { await client.isLoved(track) }
    public func topTracks(period: String, limit: Int) async throws -> [LastFmTrackRef] {
        try await client.topTracks(period: period, limit: limit)
    }
    public func recentTracks(limit: Int) async throws -> [LastFmTrackRef] {
        try await client.recentTracks(limit: limit)
    }
    public func similarTracks(artist: String, title: String, limit: Int) async throws -> [LastFmTrackRef] {
        guard client.hasKeys else { return [] }
        return try await client.similarTracks(artist: artist, title: title, limit: limit)
    }
    public func recommendedTracks(limit: Int) async throws -> [LastFmTrackRef] {
        guard client.hasSession else { return [] }
        let top = (try? await client.topTracks(limit: 6)) ?? []
        var out: [LastFmTrackRef] = []
        for t in top {
            if let sim = try? await client.similarTracks(artist: t.artist, title: t.title, limit: 8) {
                out.append(contentsOf: sim.prefix(4))
            }
            if out.count >= limit { break }
        }
        return Array(out.prefix(limit))
    }
    public func listPlaylists() async throws -> [ScrobbleRemotePlaylist] {
        guard isConnected else { throw YTPError.notConfigured("Connect Last.fm in Settings first") }
        return smartPlaylists()
    }
    public func fetchPlaylist(remoteId: String) async throws -> ScrobbleFetchedPlaylist {
        if let smart = try await fetchSmartPlaylist(remoteId) { return smart }
        throw YTPError.notFound("Playlist not found")
    }
}

/// Libre.fm: the Last.fm-compatible API at `https://libre.fm/2.0/` with the same signing (`LastFmSigner`) and the mobile
/// session auth. Libre.fm does not issue API keys, so a fixed client key is used. The password is never stored.
public final class LibreFmTarget: ScrobbleTarget, @unchecked Sendable {
    public static let api = "https://libre.fm/2.0/"
    static let apiKey = "5e0e0b0d1a2f4c3b8a9d7c6e5f4a3b2c"
    static let apiSecret = "ytp-music-librefm"
    static let similarTTL = 7 * 86400
    static let topTTL = 6 * 3600
    public let id = ScrobbleTargetID.librefm
    public let displayName = "Libre.fm"
    public let maxBatch = 50
    let http: any HTTPTransport
    let settings: any KeyValueStore
    let secrets: any SecretStore
    let cache: (any ResponseCacheStore)?
    let clock: any Clock
    let gate: RateLimitGate

    init(http: any HTTPTransport, settings: any KeyValueStore, secrets: any SecretStore,
         cache: (any ResponseCacheStore)? = nil, clock: any Clock) {
        self.http = http; self.settings = settings; self.secrets = secrets; self.cache = cache; self.clock = clock
        gate = RateLimitGate(clock: clock)
    }

    var sessionKey: String? { secrets.secret(SecretKey.librefmSessionKey).flatMap { $0.isEmpty ? nil : $0 } }
    public var isConnected: Bool { sessionKey != nil }
    public var username: String? { settings.string(SettingsKey.librefmUsername).flatMap { $0.isEmpty ? nil : $0 } }

    /// `auth.getMobileSession` (signed POST). Stores the session key and the user name, not the password.
    public func connect(username: String, password: String) async throws -> String {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !password.isEmpty else { throw YTPError.badRequest("Enter your Libre.fm user name and password") }
        // `authToken` is the classic scrobbler form md5(user + md5(password)); `password` is the newer one. Servers read either.
        let fields = [("username", user), ("password", password), ("authToken", Digest.md5Hex(user + Digest.md5Hex(password)))]
        let v: Response
        do { v = try await call("auth.getMobileSession", fields, signed: true, session: false) } catch let e as ScrobbleError {
            throw YTPError.unavailable(e.message)
        }
        guard let key = v.session, !key.isEmpty else { throw YTPError.unavailable("Libre.fm gave no session") }
        secrets.setSecret(SecretKey.librefmSessionKey, key)
        settings.set(SettingsKey.librefmUsername, v.name ?? user)
        return v.name ?? user
    }

    public func disconnect() {
        secrets.setSecret(SecretKey.librefmSessionKey, nil)
        settings.deleteAll(withPrefix: SettingsKey.librefmUsername)
    }

    struct Response { var session: String?; var name: String? }

    /// Same request shape as Last.fm (spec-server 9.2), asking for JSON; Libre.fm (GNU FM) may still answer XML, so both parse.
    func call(_ method: String, _ params: [(String, String)], signed: Bool, session: Bool) async throws -> Response {
        try gate.check()
        var p: [String: String] = [:]
        for (k, v) in params { p[k] = v }
        p["method"] = method
        p["api_key"] = Self.apiKey
        if session {
            guard let sk = sessionKey else { throw ScrobbleError.rejected("Libre.fm is not connected") }
            p["sk"] = sk
        }
        if signed { p["api_sig"] = LastFmSigner.signature(p, secret: Self.apiSecret) }
        p["format"] = "json"
        let fields = p.keys.sorted().map { ($0, p[$0] ?? "") }
        let req = HTTPRequest.form(url: URL(string: Self.api)!, fields: fields, headers: ["User-Agent": "YTP Music/1.0"], timeout: 20)
        let res: HTTPResponse
        do { res = try await http.send(req) } catch { throw ScrobbleError.retry(after: nil, "Libre.fm: \(YTPError.wrap(error).message)") }
        gate.observe(res)
        if res.status == 429 {
            let wait = gate.retryAfter(res)
            gate.block(for: wait)
            throw ScrobbleError.retry(after: wait, "Libre.fm rate limit")
        }
        let r = try Self.parse(res.body, method: method)
        if res.status >= 500 { throw ScrobbleError.retry(after: nil, "Libre.fm HTTP \(res.status)") }
        return r
    }

    /// Accepts the JSON (`{"session":{"key","name"}}`, `{"error":9,"message":".."}`) and the XML (`<lfm status="ok"><session><name/><key/>`) forms.
    static func parse(_ body: Data, method: String) throws -> Response {
        if let v = try? JSONValue.parse(body) {
            if let code = v["error"]?.intValue {
                throw ScrobbleError.retry(after: nil, "libre.fm \(method) error \(code): \(v["message"]?.stringValue ?? "")")
            }
            return Response(session: v.at("session", "key")?.stringValue, name: v.at("session", "name")?.stringValue)
        }
        let text = String(decoding: body, as: UTF8.self)
        if text.contains("status=\"failed\"") {
            let code = attribute("code", in: text) ?? "?"
            throw ScrobbleError.retry(after: nil, "libre.fm \(method) error \(code): \(tag("error", in: text) ?? "")")
        }
        guard text.contains("status=\"ok\"") else { throw ScrobbleError.retry(after: nil, "libre.fm \(method): unexpected answer") }
        return Response(session: tag("key", in: text), name: tag("name", in: text))
    }

    static func tag(_ name: String, in s: String) -> String? {
        guard let open = s.range(of: "<\(name)>"), let close = s.range(of: "</\(name)>", range: open.upperBound..<s.endIndex) else { return nil }
        return String(s[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func attribute(_ name: String, in s: String) -> String? {
        guard let r = s.range(of: "\(name)=\"") , let e = s.range(of: "\"", range: r.upperBound..<s.endIndex) else { return nil }
        return String(s[r.upperBound..<e.lowerBound])
    }

    public func nowPlaying(_ track: Track) async throws {
        _ = try await call("track.updateNowPlaying", LastFmClient.trackParams(track), signed: true, session: true)
    }

    public func scrobble(_ listens: [ScrobbleListen]) async throws {
        guard !listens.isEmpty else { return }
        _ = try await call("track.scrobble", LastFmClient.batchParams(listens), signed: true, session: true)
    }

    /// There is no cheap authenticated read; a session key is the credential. Returns the stored name.
    public func validate() async throws -> String {
        guard isConnected else { throw YTPError.notConfigured("Libre.fm is not connected") }
        return username ?? ""
    }

    // MARK: Full first-class features (Audioscrobbler 2.0 read/write methods)

    /// Raw call returning the response body (JSON or GNU FM XML) for read methods (`user.getLovedTracks`, `user.getTopTracks`, ...).
    func callRaw(_ method: String, _ params: [(String, String)], signed: Bool, session: Bool) async throws -> Data {
        try? gate.check()
        var p: [String: String] = [:]
        for (k, v) in params { p[k] = v }
        p["method"] = method
        p["api_key"] = Self.apiKey
        if session {
            guard let sk = sessionKey else { throw YTPError.notConfigured("Libre.fm is not connected") }
            p["sk"] = sk
        }
        if signed { p["api_sig"] = LastFmSigner.signature(p, secret: Self.apiSecret) }
        p["format"] = "json"
        let fields = p.keys.sorted().map { ($0, p[$0] ?? "") }
        let headers = ["User-Agent": "YTP Music/1.0"]
        let req: HTTPRequest
        if signed {
            req = HTTPRequest.form(url: URL(string: Self.api)!, fields: fields, headers: headers, timeout: 20)
        } else {
            guard let url = URLEncoding.url(Self.api, query: fields) else { throw YTPError.badRequest("bad request") }
            req = HTTPRequest(method: .get, url: url, headers: headers, timeout: 20)
        }
        let res = try await http.send(req)
        gate.observe(res)
        if res.status == 429 {
            let wait = gate.retryAfter(res)
            gate.block(for: wait)
            throw YTPError.rateLimited("Libre.fm rate limit")
        }
        if let v = try? JSONValue.parse(res.body), let code = v["error"]?.intValue {
            throw YTPError.unavailable("libre.fm \(method) error \(code): \(v["message"]?.stringValue ?? "")")
        }
        let text = String(decoding: res.body, as: UTF8.self)
        if text.contains("status=\"failed\"") {
            let code = Self.attribute("code", in: text) ?? "?"
            throw YTPError.unavailable("libre.fm \(method) error \(code): \(Self.tag("error", in: text) ?? "")")
        }
        if res.status >= 500 { throw YTPError.unavailable("Libre.fm HTTP \(res.status)") }
        return res.body
    }

    public func setLoved(artist: String, title: String, loved: Bool, recordingMBID: String?, recordingMSID: String?) async throws {
        do {
            _ = try await call(loved ? "track.love" : "track.unlove", [("artist", artist), ("track", title)], signed: true, session: true)
        } catch let e as ScrobbleError {
            throw YTPError.unavailable(e.message)
        }
    }

    public func isLoved(_ track: Track) async -> Bool? {
        guard isConnected, let user = username, !user.isEmpty else { return nil }
        let params = [("artist", Format.firstArtist(track.artist)), ("track", Matching.normalize(track.title)),
                      ("username", user), ("autocorrect", "1")]
        guard let body = try? await callRaw("track.getInfo", params, signed: false, session: false) else { return nil }
        if let v = try? JSONValue.parse(body) {
            return v.at("track", "userloved")?.stringValue.map { $0 == "1" }
        }
        let text = String(decoding: body, as: UTF8.self)
        return Self.tag("userloved", in: text).map { $0 == "1" }
    }

    public func lovedTracks() async throws -> [LastFmTrackRef] {
        guard isConnected, let user = username, !user.isEmpty else { throw YTPError.notConfigured("Connect Libre.fm in Settings first") }
        var out: [LastFmTrackRef] = []
        var page = 1
        while true {
            let body = try await callRaw("user.getLovedTracks", [("user", user), ("limit", "1000"), ("page", String(page))], signed: false, session: false)
            let (refs, totalPages) = Self.parseTrackPage(body, container: "lovedtracks")
            out.append(contentsOf: refs)
            if refs.isEmpty || page >= totalPages || page >= 20 { break }
            page += 1
        }
        return out
    }

    public func topTracks(period: String, limit: Int) async throws -> [LastFmTrackRef] {
        guard isConnected, let user = username, !user.isEmpty else { return [] }
        let key = "librefm:top:\(user):\(period):\(limit)"
        if let cached = cachedRefs(key) { return cached }
        let body = try await callRaw("user.getTopTracks", [("user", user), ("period", period), ("limit", String(limit))], signed: false, session: false)
        let (refs, _) = Self.parseTrackPage(body, container: "toptracks")
        storeRefs(key, refs, ttl: Self.topTTL)
        return refs
    }

    public func recentTracks(limit: Int) async throws -> [LastFmTrackRef] {
        guard isConnected, let user = username, !user.isEmpty else { return [] }
        let body = try await callRaw("user.getRecentTracks", [("user", user), ("limit", String(min(limit, 200)))], signed: false, session: false)
        let (refs, _) = Self.parseTrackPage(body, container: "recenttracks")
        var seen = Set<String>()
        return refs.filter { seen.insert(Matching.nameKey(artist: $0.artist, title: $0.title)).inserted }
    }

    public func similarTracks(artist: String, title: String, limit: Int) async throws -> [LastFmTrackRef] {
        guard isConnected else { return [] }
        let key = "librefm:similar:\(limit):\(Matching.primaryArtist(artist))|\(Matching.normalize(title))"
        if let cached = cachedRefs(key) { return cached }
        let body = try await callRaw("track.getSimilar", [("artist", Format.firstArtist(artist)), ("track", Matching.normalize(title)),
                                                          ("autocorrect", "1"), ("limit", String(limit))], signed: false, session: false)
        let (refs, _) = Self.parseTrackPage(body, container: "similartracks")
        storeRefs(key, refs, ttl: Self.similarTTL)
        return refs
    }

    public func recommendedTracks(limit: Int) async throws -> [LastFmTrackRef] {
        guard isConnected else { return [] }
        let top = (try? await topTracks(period: "1month", limit: 6)) ?? []
        var out: [LastFmTrackRef] = []
        for t in top {
            if let sim = try? await similarTracks(artist: t.artist, title: t.title, limit: 8) {
                out.append(contentsOf: sim.prefix(4))
            }
            if out.count >= limit { break }
        }
        return out.isEmpty ? Array(top.prefix(limit)) : Array(out.prefix(limit))
    }

    public func listPlaylists() async throws -> [ScrobbleRemotePlaylist] {
        guard isConnected else { throw YTPError.notConfigured("Connect Libre.fm in Settings first") }
        return smartPlaylists()
    }

    public func fetchPlaylist(remoteId: String) async throws -> ScrobbleFetchedPlaylist {
        if let smart = try await fetchSmartPlaylist(remoteId) { return smart }
        throw YTPError.notFound("Playlist not found")
    }

    /// Parses Audioscrobbler JSON or GNU FM XML track lists (`lovedtracks`, `toptracks`, `recenttracks`, `similartracks`).
    static func parseTrackPage(_ body: Data, container: String) -> ([LastFmTrackRef], totalPages: Int) {
        if let v = try? JSONValue.parse(body) {
            let list = LastFmClient.trackList(v[container]?["track"])
            let refs: [LastFmTrackRef] = list.compactMap { t in
                let a = t.at("artist", "name")?.stringValue ?? t.at("artist", "#text")?.stringValue ?? t["artist"]?.stringValue ?? ""
                let n = t["name"]?.stringValue ?? ""
                guard !a.isEmpty, !n.isEmpty else { return nil }
                let alb = t.at("album", "#text")?.stringValue ?? t.at("album", "name")?.stringValue
                let m = t["match"]?.doubleValue ?? 1
                return LastFmTrackRef(artist: a, title: n, match: m, album: alb?.isEmpty == true ? nil : alb)
            }
            let total = v.at(container, "@attr", "totalPages")?.intValue ?? 1
            return (refs, max(1, total))
        }
        // XML fallback for GNU FM endpoints that ignore format=json.
        let xml = String(decoding: body, as: UTF8.self)
        let total = attribute("totalPages", in: xml).flatMap(Int.init) ?? 1
        var out: [LastFmTrackRef] = []
        var pos = xml.startIndex
        while let open = xml.range(of: "<track", range: pos..<xml.endIndex),
              let close = xml.range(of: "</track>", range: open.upperBound..<xml.endIndex) {
            let block = String(xml[open.lowerBound..<close.upperBound])
            pos = close.upperBound
            let title = decodeXML(tag("name", in: block) ?? "")
            var artist = ""
            if let aOpen = block.range(of: "<artist"), let aClose = block.range(of: "</artist>", range: aOpen.upperBound..<block.endIndex) {
                let aBlock = String(block[aOpen.lowerBound..<aClose.upperBound])
                if let inner = tag("name", in: aBlock) {
                    artist = decodeXML(inner)
                } else if let gt = aBlock.firstIndex(of: ">") {
                    let after = aBlock.index(after: gt)
                    if let lt = aBlock[after...].firstIndex(of: "<") {
                        artist = decodeXML(String(aBlock[after..<lt]).trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                }
            }
            guard !artist.isEmpty, !title.isEmpty else { continue }
            let m = tag("match", in: block).flatMap(Double.init) ?? 1
            out.append(LastFmTrackRef(artist: artist, title: title, match: m))
        }
        return (out, max(1, total))
    }

    private static func decodeXML(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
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
