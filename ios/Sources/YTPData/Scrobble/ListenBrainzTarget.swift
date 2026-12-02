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
    /// `MAX_LISTENS_PER_REQUEST` of the official server.
    public static let batchLimit = 1000
    public static let clientVersion = "1.0"

    public let id: String
    public let displayName: String
    public var maxBatch: Int { Self.batchLimit }
    let http: any HTTPTransport
    let settings: any KeyValueStore
    let secrets: any SecretStore
    let gate: RateLimitGate
    let tokenKey: String
    let usernameKey: String
    /// nil = not configured (custom server without a URL).
    let baseURL: @Sendable () -> String?

    init(id: String, displayName: String, http: any HTTPTransport, settings: any KeyValueStore, secrets: any SecretStore, clock: any Clock,
         tokenKey: String, usernameKey: String, baseURL: @escaping @Sendable () -> String?) {
        self.id = id; self.displayName = displayName; self.http = http; self.settings = settings; self.secrets = secrets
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
}
