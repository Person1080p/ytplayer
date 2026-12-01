import Foundation
import YTPCore

/// Large cache transfers (docs/SYNC.md §7.4). The app's background `URLSession` implements this on device;
/// `HTTPCacheTransfer` is the default and the one tests use.
public protocol CacheTransferring: Sendable {
    /// GETs `request` into a new temporary file and returns its URL. Throws YTPError on failure.
    func download(_ request: HTTPRequest, expectedBytes: Int64) async throws -> URL
    /// PUTs the file as the request body; returns the response (any status).
    func upload(_ request: HTTPRequest, file: URL) async throws -> HTTPResponse
}

/// What iOS says about the app's Local Network permission for one host (TN3179). There's no API to read it; the app
/// learns it by opening a short TCP connection (`NWConnection`), which also brings up the permission prompt.
public enum LocalNetworkAccess: Sendable, Equatable {
    /// The connection got through (or was refused by the host, which also means packets left the phone).
    case granted
    /// The connection is waiting with the path's unsatisfied reason `localNetworkDenied` (or the Bonjour PolicyDenied
    /// error): the user said no, or the prompt is still on screen.
    case denied
    /// No answer in time, or not applicable (not a local address, Linux, tests).
    case unknown
}

/// Wi-Fi / Low Data Mode gate for cache transfers, and the Local Network permission check for the server probe.
public protocol NetworkConditions: Sendable {
    /// Wi-Fi or wired, and not constrained (Low Data Mode).
    var isUnmetered: Bool { get async }
    /// Opens a short TCP connection to `host:port` (a local network address) so iOS shows its Local Network prompt,
    /// and reports what it saw within a few seconds.
    func checkLocalNetwork(host: String, port: Int) async -> LocalNetworkAccess
}

extension NetworkConditions {
    public func checkLocalNetwork(host: String, port: Int) async -> LocalNetworkAccess { .unknown }
}

public struct AlwaysUnmetered: NetworkConditions {
    public init() {}
    public var isUnmetered: Bool { get async { true } }
}

/// Ranged GETs of at most 8 MiB through `HTTPTransport`, appended to a `.part` file. Resumes with `Range` and
/// `If-Range: <Last-Modified>`; a 200 answer to a ranged request restarts the file.
public final class HTTPCacheTransfer: CacheTransferring, @unchecked Sendable {
    private let http: any HTTPTransport
    private let directory: URL
    public static let chunk: Int64 = 8 * 1_048_576

    public init(http: any HTTPTransport, directory: URL? = nil) {
        self.http = http
        self.directory = directory ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ytp-sync-transfer", isDirectory: true)
    }

    public func download(_ request: HTTPRequest, expectedBytes: Int64) async throws -> URL {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let stem = request.url.lastPathComponent.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let part = directory.appendingPathComponent("dl-\(stem)-\(expectedBytes).part")
        let lmFile = part.appendingPathExtension("lm")
        if !fm.fileExists(atPath: part.path) { _ = fm.createFile(atPath: part.path, contents: nil) }
        var lastModified = (try? String(contentsOf: lmFile, encoding: .utf8))
        var offset = Int64((try? fm.attributesOfItem(atPath: part.path)[.size] as? NSNumber)??.int64Value ?? 0)
        if offset > expectedBytes { try? Data().write(to: part); offset = 0 }
        let handle = try FileHandle(forWritingTo: part)
        defer { try? handle.close() }

        var restarts = 0
        while offset < expectedBytes {
            try Task.checkCancellation()
            var r = request
            let end = min(offset + Self.chunk, expectedBytes) - 1
            r.headers["Range"] = "bytes=\(offset)-\(end)"
            if offset > 0, let lm = lastModified { r.headers["If-Range"] = lm }
            let resp = try await http.send(r)
            if let lm = resp.header("last-modified"), lm != lastModified {
                lastModified = lm
                try? lm.write(to: lmFile, atomically: true, encoding: .utf8)
            }
            switch resp.status {
            case 206:
                guard !resp.body.isEmpty else { throw YTPError.network("empty range") }
                if let cr = resp.header("content-range"), let start = Self.rangeStart(cr), start != offset {
                    throw YTPError.network("unexpected range")
                }
                try handle.seek(toOffset: UInt64(offset))
                try handle.write(contentsOf: resp.body)
                offset += Int64(resp.body.count)
            case 200:
                // The server ignored the range (or the file changed): start over with the whole body.
                restarts += 1
                guard restarts <= 2 else { throw YTPError.network("server keeps restarting the download") }
                try handle.truncate(atOffset: 0)
                try handle.seek(toOffset: 0)
                try handle.write(contentsOf: resp.body)
                offset = Int64(resp.body.count)
                if offset >= expectedBytes { break }
            default:
                if resp.status == 416 { try? handle.truncate(atOffset: 0); offset = 0; restarts += 1; if restarts > 2 { throw YTPError.http(status: 416, message: "") }; continue }
                throw YTPError.http(status: resp.status, message: "")
            }
        }
        try? fm.removeItem(at: lmFile)
        return part
    }

    static func rangeStart(_ header: String) -> Int64? {
        // "bytes 0-99/1234"
        guard let space = header.firstIndex(of: " "), let dash = header.firstIndex(of: "-") else { return nil }
        return Int64(header[header.index(after: space)..<dash])
    }

    public func upload(_ request: HTTPRequest, file: URL) async throws -> HTTPResponse {
        var r = request
        r.body = try Data(contentsOf: file, options: .mappedIfSafe)
        return try await http.send(r)
    }
}
