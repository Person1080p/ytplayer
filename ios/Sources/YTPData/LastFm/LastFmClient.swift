import Foundation
import YTPCore

/// `api_sig` = md5(sorted key+value pairs + secret); `format`/`callback` excluded (spec-server 9.2).
/// Vector: method=track.love, api_key=abc, sk=xyz, artist=Cher, track=Believe, secret shh -> 64f04c6aec23b2eea80b7e2ced2aee4c.
public enum LastFmSigner {
    public static func signature(_ params: [String: String], secret: String) -> String {
        var base = ""
        let keys = params.keys.filter { $0 != "format" && $0 != "callback" }
            .sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
        for k in keys { base += k + (params[k] ?? "") }
        base += secret
        return Digest.md5Hex(base)
    }
}

/// `LastFmService` (spec-server 9). Keys and the session key live in the secret store (Keychain); the user name in
/// settings. Scrobble retries are driven by the `history.scrobbled` flag (see `PlaybackReporter`).
public final class LastFmClient: LastFmService, Sendable {
    static let api = "https://ws.audioscrobbler.com/2.0/"
    static let similarTTL = 7 * 86400
    static let topTTL = 6 * 3600

    let http: any HTTPTransport
    let settings: any KeyValueStore
    let secrets: any SecretStore
    let cache: any ResponseCacheStore
    let clock: any Clock
    let changes: ChangeBroadcaster

    public init(http: any HTTPTransport, settings: any KeyValueStore, secrets: any SecretStore, cache: any ResponseCacheStore,
                clock: any Clock, changes: ChangeBroadcaster) {
        self.http = http; self.settings = settings; self.secrets = secrets; self.cache = cache; self.clock = clock; self.changes = changes
    }

    // MARK: State

    func keys() -> (key: String, secret: String)? {
        guard let k = secrets.secret(SecretKey.lastfmApiKey), !k.isEmpty,
              let s = secrets.secret(SecretKey.lastfmApiSecret), !s.isEmpty else { return nil }
        return (k, s)
    }

    /// Session key + user name, nil when not connected.
    func session() -> (key: String, user: String)? {
        guard let sk = secrets.secret(SecretKey.lastfmSessionKey), !sk.isEmpty else { return nil }
        return (sk, settings.string(SettingsKey.lastfmUsername) ?? "")
    }

    public var hasSession: Bool { session() != nil }
    public var hasKeys: Bool { keys() != nil }

    public func info() async -> LastFmInfo {
        let s = session()
        return LastFmInfo(configured: keys() != nil, connected: s != nil, username: s.flatMap { $0.user.isEmpty ? nil : $0.user })
    }

    public func setKeys(apiKey: String, apiSecret: String) async throws {
        let k = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = apiSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty, !s.isEmpty else { throw YTPError.badRequest("Enter both the Last.fm API key and the shared secret") }
        secrets.setSecret(SecretKey.lastfmApiKey, k)
        secrets.setSecret(SecretKey.lastfmApiSecret, s)
        changes.publish(.lastfm)
    }

    public func authURL(callback: String) async throws -> URL {
        guard let (key, _) = keys() else { throw YTPError.notConfigured("Last.fm API key/secret not configured") }
        guard let url = URL(string: "https://www.last.fm/api/auth/?api_key=\(URLEncoding.formComponent(key))&cb=\(URLEncoding.formComponent(callback))") else {
            throw YTPError.badRequest("Invalid callback")
        }
        return url
    }

    public func completeAuth(token: String) async throws -> String {
        let v = try await call("auth.getSession", [("token", token)], signed: true, withSession: false)
        return try saveSession(v)
    }

    /// Fallback when the custom URL scheme is rejected: `auth.getMobileSession` (the password is never stored).
    public func completeMobileAuth(username: String, password: String) async throws -> String {
        let v = try await call("auth.getMobileSession", [("username", username), ("password", password)], signed: true, withSession: false)
        return try saveSession(v)
    }

    private func saveSession(_ v: JSONValue) throws -> String {
        guard let sk = v.at("session", "key")?.stringValue, !sk.isEmpty else { throw YTPError.unavailable("no session key") }
        let name = v.at("session", "name")?.stringValue ?? ""
        secrets.setSecret(SecretKey.lastfmSessionKey, sk)
        settings.set(SettingsKey.lastfmUsername, name)
        changes.publish(.lastfm)
        return name
    }

    public func disconnect() async {
        secrets.setSecret(SecretKey.lastfmSessionKey, nil)
        settings.deleteAll(withPrefix: SettingsKey.lastfmUsername)
        changes.publish(.lastfm)
    }

    // MARK: API call

    /// `signed` adds `api_sig` and POSTs; `withSession` adds `sk`.
    func call(_ method: String, _ params: [(String, String)], signed: Bool, withSession: Bool) async throws -> JSONValue {
        guard let (key, secret) = keys() else { throw YTPError.notConfigured("Last.fm API key/secret not configured") }
        var p: [String: String] = [:]
        for (k, v) in params { p[k] = v }
        p["method"] = method
        p["api_key"] = key
        if withSession {
            guard let s = session() else { throw YTPError.notConfigured("Last.fm not connected") }
            p["sk"] = s.key
        }
        if signed { p["api_sig"] = LastFmSigner.signature(p, secret: secret) }
        p["format"] = "json"
        let fields = p.keys.sorted().map { ($0, p[$0] ?? "") }
        let headers = ["User-Agent": "ytp/0.1"]
        let req: HTTPRequest
        if signed {
            req = HTTPRequest.form(url: URL(string: Self.api)!, fields: fields, headers: headers, timeout: 20)
        } else {
            guard let url = URLEncoding.url(Self.api, query: fields) else { throw YTPError.badRequest("bad request") }
            req = HTTPRequest(method: .get, url: url, headers: headers, timeout: 20)
        }
        let res = try await http.send(req)
        let v: JSONValue
        do { v = try JSONValue.parse(res.body) } catch {
            throw YTPError.unavailable("last.fm \(method): HTTP \(res.status)")
        }
        if let code = v["error"]?.intValue {
            throw YTPError.unavailable("last.fm \(method) error \(code): \(v["message"]?.stringValue ?? "")")
        }
        return v
    }

    static func trackParams(_ t: Track) -> [(String, String)] {
        var p = [("artist", Format.firstArtist(t.artist)), ("track", t.title)]
        if let a = t.album { p.append(("album", a)) }
        if let d = t.duration { p.append(("duration", String(d))) }
        return p
    }

    // MARK: Calls

    public func updateNowPlaying(_ track: Track) async throws {
        _ = try await call("track.updateNowPlaying", Self.trackParams(track), signed: true, withSession: true)
    }

    public func scrobble(_ track: Track, startedAt: Int) async throws {
        var p = Self.trackParams(track)
        p.append(("timestamp", String(startedAt)))
        let v = try await call("track.scrobble", p, signed: true, withSession: true)
        if (v.at("scrobbles", "@attr", "ignored")?.intValue ?? 0) > 0 {
            Log.warn("last.fm ignored scrobble of \(track.artist) - \(track.title)")
        }
    }

    /// Batched `track.scrobble` (`artist[0]`, `track[0]`, `timestamp[0]`, ...; up to 50 per call).
    static func batchParams(_ listens: [ScrobbleListen]) -> [(String, String)] {
        var p: [(String, String)] = []
        for (i, l) in listens.enumerated() {
            for (k, v) in trackParams(l.track) { p.append(("\(k)[\(i)]", v)) }
            p.append(("timestamp[\(i)]", String(l.listenedAt)))
        }
        return p
    }

    public func scrobble(_ listens: [ScrobbleListen]) async throws {
        guard !listens.isEmpty else { return }
        let v = try await call("track.scrobble", Self.batchParams(listens), signed: true, withSession: true)
        if (v.at("scrobbles", "@attr", "ignored")?.intValue ?? 0) > 0 { Log.warn("last.fm ignored part of a scrobble batch") }
    }

    public func setLoved(_ track: Track, loved: Bool) async throws {
        try await setLoved(artist: Format.firstArtist(track.artist), title: track.title, loved: loved)
    }

    func setLoved(artist: String, title: String, loved: Bool) async throws {
        _ = try await call(loved ? "track.love" : "track.unlove", [("artist", artist), ("track", title)], signed: true, withSession: true)
    }

    public func isLoved(_ track: Track) async -> Bool? {
        guard let s = session() else { return nil }
        let params = [("artist", Format.firstArtist(track.artist)), ("track", Matching.normalize(track.title)),
                      ("username", s.user), ("autocorrect", "1")]
        guard let v = try? await call("track.getInfo", params, signed: false, withSession: false) else { return nil }
        return v.at("track", "userloved")?.stringValue.map { $0 == "1" }
    }

    public func lovedTracks() async throws -> [LastFmTrackRef] {
        guard let s = session() else { throw YTPError.notConfigured("Last.fm not connected") }
        var out: [LastFmTrackRef] = []
        var page = 1
        while true {
            let v = try await call("user.getLovedTracks", [("user", s.user), ("limit", "1000"), ("page", String(page))], signed: false, withSession: false)
            let tracks = LastFmClient.trackList(v["lovedtracks"]?["track"])
            for t in tracks {
                if let a = t.at("artist", "name")?.stringValue, let n = t["name"]?.stringValue {
                    out.append(LastFmTrackRef(artist: a, title: n))
                }
            }
            let total = v.at("lovedtracks", "@attr", "totalPages")?.intValue ?? 1
            if tracks.isEmpty || page >= total { break }
            page += 1
        }
        return out
    }

    /// Last.fm returns a single object instead of an array when there is one item.
    static func trackList(_ v: JSONValue?) -> [JSONValue] {
        guard let v else { return [] }
        if let a = v.arrayValue { return a }
        if v.objectValue != nil { return [v] }
        return []
    }

    public func similar(to track: Track, limit: Int) async throws -> [LastFmTrackRef] {
        try await similarTracks(artist: track.artist, title: track.title, limit: limit)
    }

    func similarTracks(artist: String, title: String, limit: Int) async throws -> [LastFmTrackRef] {
        let key = "lastfm:similar:\(limit):\(Matching.primaryArtist(artist))|\(Matching.normalize(title))"
        if let cached = cachedRefs(key) { return cached }
        let v = try await call("track.getSimilar", [("artist", Format.firstArtist(artist)), ("track", Matching.normalize(title)),
                                                    ("autocorrect", "1"), ("limit", String(limit))], signed: false, withSession: false)
        let refs: [LastFmTrackRef] = LastFmClient.trackList(v["similartracks"]?["track"]).compactMap { t in
            guard let a = t.at("artist", "name")?.stringValue, let n = t["name"]?.stringValue else { return nil }
            return LastFmTrackRef(artist: a, title: n, match: t["match"]?.doubleValue ?? 0)
        }
        storeRefs(key, refs, ttl: Self.similarTTL)
        return refs
    }

    public func topTracks(limit: Int) async throws -> [LastFmTrackRef] {
        try await topTracks(period: "1month", limit: limit)
    }

    public func topTracks(period: String, limit: Int) async throws -> [LastFmTrackRef] {
        guard let s = session() else { return [] }
        let key = "lastfm:top:\(s.user):\(period):\(limit)"
        if let cached = cachedRefs(key) { return cached }
        let v = try await call("user.getTopTracks", [("user", s.user), ("period", period), ("limit", String(limit))], signed: false, withSession: false)
        let refs: [LastFmTrackRef] = LastFmClient.trackList(v["toptracks"]?["track"]).compactMap { t in
            guard let a = t.at("artist", "name")?.stringValue, let n = t["name"]?.stringValue else { return nil }
            return LastFmTrackRef(artist: a, title: n, match: 1)
        }
        storeRefs(key, refs, ttl: Self.topTTL)
        return refs
    }

    public func recentTracks(limit: Int) async throws -> [LastFmTrackRef] {
        guard let s = session() else { return [] }
        let v = try await call("user.getRecentTracks", [("user", s.user), ("limit", String(min(limit, 200)))], signed: false, withSession: false)
        var seen = Set<String>()
        var out: [LastFmTrackRef] = []
        for t in LastFmClient.trackList(v["recenttracks"]?["track"]) {
            let a = t.at("artist", "#text")?.stringValue ?? t.at("artist", "name")?.stringValue ?? ""
            let n = t["name"]?.stringValue ?? ""
            guard !a.isEmpty, !n.isEmpty else { continue }
            let k = Matching.nameKey(artist: a, title: n)
            if seen.insert(k).inserted {
                let alb = t.at("album", "#text")?.stringValue
                out.append(LastFmTrackRef(artist: a, title: n, match: 1, album: alb?.isEmpty == true ? nil : alb))
            }
        }
        return out
    }

    private func cachedRefs(_ key: String) -> [LastFmTrackRef]? {
        guard let e = cache.entry(key), e.expiresAt > clock.unixNow(), let data = e.value.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([LastFmTrackRef].self, from: data)
    }

    private func storeRefs(_ key: String, _ refs: [LastFmTrackRef], ttl: Int) {
        guard let data = try? JSONEncoder().encode(refs), let s = String(data: data, encoding: .utf8) else { return }
        cache.put(key, value: s, expiresAt: clock.unixNow() + ttl)
    }
}
