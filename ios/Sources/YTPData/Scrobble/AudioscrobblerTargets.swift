import Foundation
import YTPCore

/// Last.fm as a `ScrobbleTarget`: wraps `LastFmClient`. Loves, similar tracks and the loves sync stay Last.fm-only
/// (they keep using the client directly).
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
}

/// Libre.fm: the Last.fm-compatible API at `https://libre.fm/2.0/` with the same signing (`LastFmSigner`) and the mobile
/// session auth. Libre.fm does not issue API keys, so a fixed client key is used. The password is never stored.
public final class LibreFmTarget: ScrobbleTarget, @unchecked Sendable {
    public static let api = "https://libre.fm/2.0/"
    static let apiKey = "5e0e0b0d1a2f4c3b8a9d7c6e5f4a3b2c"
    static let apiSecret = "ytp-music-librefm"
    public let id = ScrobbleTargetID.librefm
    public let displayName = "Libre.fm"
    public let maxBatch = 50
    let http: any HTTPTransport
    let settings: any KeyValueStore
    let secrets: any SecretStore
    let gate: RateLimitGate

    init(http: any HTTPTransport, settings: any KeyValueStore, secrets: any SecretStore, clock: any Clock) {
        self.http = http; self.settings = settings; self.secrets = secrets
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
}
