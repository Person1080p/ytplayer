#if os(iOS)
import Foundation
import YTPCore
import YTPData

/// Large cache transfers on a background `URLSession` (docs/SYNC.md 7.4): Wi-Fi only, never cellular, expensive or
/// constrained. A download that finishes while the app isn't running is moved to `audio-cache/.sync-inbox/` and adopted
/// by `SyncService.start()`.
final class BackgroundCacheTransfer: NSObject, CacheTransferring, URLSessionDownloadDelegate, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = BackgroundCacheTransfer()
    static let identifier = "com.ytp.sync.cache"

    private let lock = NSLock()
    private var inbox: URL?
    private var downloads: [Int: CheckedContinuation<URL, Error>] = [:]
    private var uploads: [Int: CheckedContinuation<HTTPResponse, Error>] = [:]
    private var uploadBodies: [Int: Data] = [:]
    private var downloaded: [Int: URL] = [:]
    private var completionHandler: (() -> Void)?

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        c.allowsCellularAccess = false
        c.allowsExpensiveNetworkAccess = false
        c.allowsConstrainedNetworkAccess = false
        c.sessionSendsLaunchEvents = true
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    func configure(inbox: URL) {
        lock.withLock { self.inbox = inbox }
        _ = session   // re-attach to tasks that finished while the app wasn't running
    }

    /// `AppDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    func handleEvents(completion: @escaping () -> Void) {
        lock.withLock { completionHandler = completion }
        _ = session
    }

    private func urlRequest(_ r: HTTPRequest) -> URLRequest {
        var u = URLRequest(url: r.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: r.timeout)
        u.httpMethod = r.method.rawValue
        for (k, v) in r.headers { u.setValue(v, forHTTPHeaderField: k) }
        return u
    }

    // MARK: CacheTransferring

    func download(_ request: HTTPRequest, expectedBytes: Int64) async throws -> URL {
        let id = request.url.lastPathComponent
        var r = urlRequest(request)
        r.timeoutInterval = 3600
        let task = session.downloadTask(with: r)
        task.taskDescription = "dl|\(id)|\(expectedBytes)|[\(id)].mp3"
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.withLock { downloads[task.taskIdentifier] = cont }
                task.resume()
            }
        } onCancel: { task.cancel() }
    }

    func upload(_ request: HTTPRequest, file: URL) async throws -> HTTPResponse {
        let id = request.url.lastPathComponent
        let task = session.uploadTask(with: urlRequest(request), fromFile: file)
        task.taskDescription = "ul|\(id)"
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.withLock { uploads[task.taskIdentifier] = cont }
                task.resume()
            }
        } onCancel: { task.cancel() }
    }

    // MARK: Delegates

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let id = downloadTask.taskIdentifier
        // The system deletes `location` when this returns: move it now.
        let (hasWaiter, inbox) = lock.withLock { (downloads[id] != nil, self.inbox) }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        guard (200..<300).contains(status) else { return }
        let fm = FileManager.default
        if hasWaiter {
            let dest = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ytp-dl-\(UUID().uuidString).part")
            try? fm.moveItem(at: location, to: dest)
            lock.withLock { downloaded[id] = dest }
        } else if let inbox, let parts = downloadTask.taskDescription?.split(separator: "|", maxSplits: 3).map(String.init), parts.count == 4, parts[0] == "dl" {
            try? fm.createDirectory(at: inbox, withIntermediateDirectories: true)
            let dest = inbox.appendingPathComponent("\(parts[1]).\(parts[2]).\(parts[3])")
            try? fm.removeItem(at: dest)
            try? fm.moveItem(at: location, to: dest)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock { uploadBodies[dataTask.taskIdentifier, default: Data()].append(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let id = task.taskIdentifier
        let http = task.response as? HTTPURLResponse
        let (dl, ul, file, body) = lock.withLock { (downloads.removeValue(forKey: id), uploads.removeValue(forKey: id), downloaded.removeValue(forKey: id), uploadBodies.removeValue(forKey: id)) }
        if let dl {
            if let error { dl.resume(throwing: YTPError.wrap(error)) }
            else if let http, !(200..<300).contains(http.statusCode) { dl.resume(throwing: YTPError.http(status: http.statusCode, message: "")) }
            else if let file { dl.resume(returning: file) }
            else { dl.resume(throwing: YTPError.network("download vanished")) }
        }
        if let ul {
            if let error { ul.resume(throwing: YTPError.wrap(error)) }
            else {
                var h: [String: String] = [:]
                for (k, v) in http?.allHeaderFields ?? [:] { if let k = k as? String, let v = v as? String { h[k.lowercased()] = v } }
                ul.resume(returning: HTTPResponse(status: http?.statusCode ?? 0, headers: h, body: body ?? Data()))
            }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let handler = lock.withLock { () -> (() -> Void)? in let h = completionHandler; completionHandler = nil; return h }
        if let handler { DispatchQueue.main.async { handler() } }
    }
}
#endif
