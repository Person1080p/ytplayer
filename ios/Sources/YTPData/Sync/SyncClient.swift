import Foundation
import YTPCore

public enum SyncClientError: Error, Equatable, Sendable {
    case unreachable(String)
    case unauthorized
    case outdated
    case cursorExpired
    case http(status: Int, code: String?, message: String)
    /// The answer wasn't the ytp API.
    case notYTP

    public var summary: String {
        switch self {
        case .unreachable(let r): return r
        case .unauthorized: return "unauthorized"
        case .outdated: return "server too old"
        case .cursorExpired: return "cursor expired"
        case .http(let s, let code, let m): return "HTTP \(s)" + (code.map { " \($0)" } ?? "") + (m.isEmpty ? "" : ": \(m)")
        case .notYTP: return "not a YTP server"
        }
    }
}

public struct AuthCheck: Sendable, Equatable {
    public var required: Bool
    public var authenticated: Bool
}

/// Endpoints E0–E8 over `HTTPTransport` (docs/SYNC.md §3.1). `Authorization: Bearer` + `X-YTP-Device` on every call.
/// Secrets in request or response bodies are never logged.
public struct SyncClient: Sendable {
    public let http: any HTTPTransport
    public let deviceId: String
    public let token: String?

    public init(http: any HTTPTransport, deviceId: String, token: String?) {
        self.http = http; self.deviceId = deviceId; self.token = token
    }

    func headers(_ extra: [String: String] = [:]) -> [String: String] {
        var h = ["X-YTP-Device": deviceId, "Accept": "application/json"]
        if let token { h["Authorization"] = "Bearer \(token)" }
        for (k, v) in extra { h[k] = v }
        return h
    }

    func url(_ base: String, _ path: String, query: [(String, String)] = []) throws -> URL {
        guard let u = URLEncoding.url(base + "/api" + path, query: query) else { throw SyncClientError.unreachable("bad address") }
        return u
    }

    func send(_ r: HTTPRequest) async throws -> HTTPResponse {
        do { return try await http.send(r) } catch {
            let e = YTPError.wrap(error)
            if case .cancelled = e { throw CancellationError() }
            throw SyncClientError.unreachable(e.message)
        }
    }

    func check(_ r: HTTPResponse) throws {
        if r.isSuccess { return }
        if r.status == 401 { throw SyncClientError.unauthorized }
        if r.status == 410 { throw SyncClientError.cursorExpired }
        let obj = try? JSONValue.parse(r.body)
        throw SyncClientError.http(status: r.status, code: obj?["code"]?.stringValue, message: obj?["error"]?.stringValue ?? "")
    }

    func decode<T: Decodable>(_ type: T.Type, _ r: HTTPResponse) throws -> T {
        do { return try JSONDecoder().decode(type, from: r.body) } catch { throw SyncClientError.notYTP }
    }

    // E0
    public func authCheck(base: String, timeout: TimeInterval = 4) async throws -> AuthCheck {
        let r = try await send(HTTPRequest(url: try url(base, "/auth/check"), headers: headers(), timeout: timeout))
        if r.status == 401 { throw SyncClientError.unauthorized }
        guard r.status == 200, (r.header("content-type") ?? "").lowercased().contains("json"),
              let v = try? JSONValue.parse(r.body), let req = v["required"]?.boolValue else { throw SyncClientError.notYTP }
        return AuthCheck(required: req, authenticated: v["authenticated"]?.boolValue ?? !req)
    }

    // E1. A 404 means a server from before sync (its `/api` fallback answers 404 without checking the token).
    public func info(base: String) async throws -> SyncInfo {
        let r = try await send(HTTPRequest(url: try url(base, "/sync/info"), headers: headers(), timeout: 10))
        if r.status == 404 { throw SyncClientError.outdated }
        try check(r)
        return try decode(SyncInfo.self, r)
    }

    // E2
    public func changes(base: String, since: Int, limit: Int = 500) async throws -> ChangesPage {
        let r = try await send(HTTPRequest(url: try url(base, "/sync/changes", query: [("since", String(since)), ("limit", String(limit))]),
                                           headers: headers(), timeout: 30))
        try check(r)
        return try decode(ChangesPage.self, r)
    }

    // E3
    public func push(base: String, _ request: PushRequest) async throws -> PushResponse {
        let body = try JSONEncoder().encode(request)
        let r = try await send(HTTPRequest.json(.post, url: try url(base, "/sync/push"), body: body, headers: headers(), timeout: 60))
        try check(r)
        return try decode(PushResponse.self, r)
    }

    // E4
    public func credentials(base: String) async throws -> CredentialsBundle {
        let r = try await send(HTTPRequest(url: try url(base, "/sync/credentials"), headers: headers(), timeout: 15))
        try check(r)
        guard let v = try? JSONValue.parse(r.body) else { throw SyncClientError.notYTP }
        return CredentialsBundle(json: v)
    }

    // E5: returns the per-service status strings.
    public func putCredentials(base: String, _ bundle: JSONValue) async throws -> [String: String] {
        let r = try await send(HTTPRequest.json(.put, url: try url(base, "/sync/credentials"), body: bundle.encoded(), headers: headers(), timeout: 15))
        try check(r)
        var out: [String: String] = [:]
        for (k, v) in (try? JSONValue.parse(r.body))?.objectValue ?? [:] { if let s = v.stringValue { out[k] = s } }
        return out
    }

    // E6
    public func cacheListing(base: String) async throws -> CacheListing {
        let r = try await send(HTTPRequest(url: try url(base, "/sync/cache"), headers: headers(), timeout: 30))
        try check(r)
        return try decode(CacheListing.self, r)
    }

    // E7 (the transfer layer sends it)
    public func cacheDownloadRequest(base: String, videoId: String) throws -> HTTPRequest {
        HTTPRequest(url: try url(base, "/sync/cache/\(videoId)"), headers: headers(), timeout: 60)
    }

    // E8
    public func cacheUploadRequest(base: String, videoId: String, sha256: String, track: Track?) throws -> HTTPRequest {
        var extra = ["Content-Type": "audio/mp4", "X-YTP-SHA256": sha256]
        if let track, let data = try? JSONEncoder().encode(track), data.count <= 8192 {
            extra["X-YTP-Track"] = data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        return HTTPRequest(method: .put, url: try url(base, "/sync/cache/\(videoId)"), headers: headers(extra), timeout: 600)
    }
}
