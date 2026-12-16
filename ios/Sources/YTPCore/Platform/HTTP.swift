import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A plain HTTP request. Own value type (not URLRequest) so fakes are trivial and it is Sendable everywhere.
public struct HTTPRequest: Hashable, Sendable {
    public enum Method: String, Sendable { case get = "GET", post = "POST", put = "PUT", delete = "DELETE", head = "HEAD" }
    public var method: Method
    public var url: URL
    public var headers: [String: String]
    public var body: Data?
    /// Seconds.
    public var timeout: TimeInterval

    public init(method: Method = .get, url: URL, headers: [String: String] = [:], body: Data? = nil, timeout: TimeInterval = 20) {
        self.method = method; self.url = url; self.headers = headers; self.body = body; self.timeout = timeout
    }

    public static func json(_ method: Method = .post, url: URL, body: Data, headers: [String: String] = [:], timeout: TimeInterval = 20) -> HTTPRequest {
        var h = headers
        h["Content-Type"] = h["Content-Type"] ?? "application/json"
        return HTTPRequest(method: method, url: url, headers: h, body: body, timeout: timeout)
    }

    public static func form(url: URL, fields: [(String, String)], headers: [String: String] = [:], timeout: TimeInterval = 20) -> HTTPRequest {
        var h = headers
        h["Content-Type"] = "application/x-www-form-urlencoded"
        let body = fields.map { "\(URLEncoding.formComponent($0.0))=\(URLEncoding.formComponent($0.1))" }.joined(separator: "&")
        return HTTPRequest(method: .post, url: url, headers: h, body: Data(body.utf8), timeout: timeout)
    }
}

public struct HTTPResponse: Hashable, Sendable {
    public var status: Int
    /// Header names lowercased.
    public var headers: [String: String]
    public var body: Data
    public var url: URL?

    public init(status: Int, headers: [String: String] = [:], body: Data = Data(), url: URL? = nil) {
        self.status = status
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        self.body = body
        self.url = url
    }

    public var isSuccess: Bool { (200..<300).contains(status) }
    public var text: String { String(decoding: body, as: UTF8.self) }
    public func header(_ name: String) -> String? { headers[name.lowercased()] }
}

/// All non-streaming HTTP in the Foundation-only targets goes through this (InnerTube, Plex, Jellyfin, Last.fm,
/// Deezer, Spotify). Tests inject fakes. The audio downloader in the app uses URLSession directly.
public protocol HTTPTransport: Sendable {
    /// Returns any status (non-2xx is not an error); throws `YTPError.network` / `.cancelled` on transport failure.
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

/// URLSession-backed transport. Works on Apple platforms and on Linux (FoundationNetworking).
public final class URLSessionTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            self.session = URLSession(configuration: config)
        }
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try Task.checkCancellation()
        var r = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: request.timeout)
        r.httpMethod = request.method.rawValue
        r.httpBody = request.body
        for (k, v) in request.headers { r.setValue(v, forHTTPHeaderField: k) }
        let session = self.session
        final class TaskBox: @unchecked Sendable {
            private let lock = NSLock()
            private var task: URLSessionDataTask?
            private var cancelled = false
            func set(_ t: URLSessionDataTask) {
                let shouldCancel: Bool = lock.withLock {
                    task = t
                    return cancelled
                }
                if shouldCancel { t.cancel() }
            }
            func cancel() {
                let t: URLSessionDataTask? = lock.withLock {
                    cancelled = true
                    return task
                }
                t?.cancel()
            }
        }
        let box = TaskBox()
        do {
            let (data, response): (Data, URLResponse) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    let task = session.dataTask(with: r) { data, response, error in
                        if let error {
                            cont.resume(throwing: error)
                        } else if let response {
                            cont.resume(returning: (data ?? Data(), response))
                        } else {
                            cont.resume(throwing: URLError(.badServerResponse))
                        }
                    }
                    box.set(task)
                    task.resume()
                }
            } onCancel: {
                box.cancel()
            }
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else {
                return HTTPResponse(status: 200, body: data, url: response.url)
            }
            var headers: [String: String] = [:]
            for (k, v) in http.allHeaderFields {
                if let k = k as? String, let v = v as? String { headers[k.lowercased()] = v }
            }
            return HTTPResponse(status: http.statusCode, headers: headers, body: data, url: http.url)
        } catch {
            throw YTPError.wrap(error)
        }
    }
}

public enum URLEncoding {
    /// application/x-www-form-urlencoded component (space as %20, RFC 3986 unreserved kept).
    public static func formComponent(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// Builds `base?k=v&k=v` with form encoding.
    public static func url(_ base: String, query: [(String, String)]) -> URL? {
        guard !query.isEmpty else { return URL(string: base) }
        let q = query.map { "\(formComponent($0.0))=\(formComponent($0.1))" }.joined(separator: "&")
        return URL(string: base + (base.contains("?") ? "&" : "?") + q)
    }
}
