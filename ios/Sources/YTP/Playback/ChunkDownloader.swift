#if os(iOS)
import AVFoundation
import Foundation
import YTPCore
import YTPPlayback

/// One YouTube stream: the `AVAssetResourceLoaderDelegate` for `ytpaudio://<id>.m4a` and the chunked googlevideo
/// downloader behind it (spec-playback 3.3 A). Everything runs on one serial queue (resource-loader callbacks and the
/// URLSession delegate), so the state needs no locks.
///
/// - ≤ 8 MiB ranges, two in flight, never open-ended (googlevideo throttles those to ~2× the bitrate).
/// - Bytes are written into the `.part` file at their offsets; player requests are answered from it, so the cache copy
///   completes as a by-product of playing. It keeps downloading ahead to the end (that is how the copy completes).
/// - 403/410 or an expired URL: re-resolve once and retry the same range; a second rejection fails the loading requests
///   (the item fails → recovery ladder).
/// - Offline (airplane mode, a dead spot): chunk and re-resolve failures caused by the missing network don't count as
///   failures; they are retried with a short backoff, and at once when the path monitor reports the network back
///   (`networkRestored`), so the player only waits and carries on where it was. Bytes already in the part file keep
///   being served throughout; a copy that completed needs no network at all.
/// - Chunk throughput feeds the quality controller.
/// - The player sees YouTube's `moov` with the length fix laid over it (`Mp4HeaderGate`, the 2x length bug): no byte
///   is served until the head (moov + sidx) is in and the fix is decided; the `.part` file itself keeps YouTube's bytes.
final class StreamSession: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
    static let scheme = "ytpaudio"
    static let readPiece = 1 << 20
    /// Progressive chunks served to the loopback HLS reader (backpressured per send).
    static let httpReadPiece = 256 * 1024
    /// Bounded googlevideo range size: small enough that mid-song seeks jump immediately on cellular without waiting
    /// for a multi-megabyte chunk to drain, while still well below YouTube's throttle threshold.
    static let streamChunkSize: Int64 = 1 * 1024 * 1024
    /// Keep slot 1 uncontested until the header + first ~10 s fragment (~160–256 KB) have arrived so a second
    /// parallel download never steals cellular bandwidth from time-to-first-audio.
    static let firstPlayableBytes: Int64 = 256 * 1024

    let queue: DispatchQueue
    let part: CachePartFile
    let videoId: String
    private var resolved: ResolvedAudio
    private let reresolve: @Sendable (InnerTubeClientKind, Bool) async throws -> ResolvedAudio
    private let onSpeed: @Sendable (Double) -> Void
    private var session: URLSession?
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var httpReaders: [UUID: HTTPReader] = [:]
    private var headerWaiters: [@Sendable (Result<Mp4HeaderFix.Result, YTPError>) -> Void] = []
    private var onInvalidate: (@Sendable () -> Void)?
    private var terminalError: YTPError?
    private let createdAt = Date()
    private var tasks: [Int: Chunk] = [:]
    private var invalidated = false
    private var reresolving = false
    private var rejections = 0
    /// The URL's `expire` is believed (off when a fresh URL already looks expired, e.g. a wrong device clock).
    private var trustExpiry = true
    private var errorsInARow = 0
    /// Retries in a row of a missing network (backoff only, never fatal).
    private var offlineRetries = 0
    /// A delayed `schedule` is queued (one at a time, so failing chunks can't multiply the retries).
    private var retryQueued = false
    /// An expired link isn't asked for again before this (it just failed for want of a network).
    private var reresolveNotBefore = Date.distantPast
    private var restoreObserver: NSObjectProtocol?
    private var waiters: [CheckedContinuation<Void, Error>] = []
    private var gate: Mp4HeaderGate
    private let lengthLock = NSLock()
    private var indexedLength: Double?

    final class HTTPReader {
        let range: ClosedRange<Int64>
        var cursor: Int64
        var inFlight = false
        let onChunk: @Sendable (Data, Bool, @escaping @Sendable () -> Void) -> Void
        let onError: @Sendable () -> Void
        init(range: ClosedRange<Int64>,
             onChunk: @escaping @Sendable (Data, Bool, @escaping @Sendable () -> Void) -> Void,
             onError: @escaping @Sendable () -> Void) {
            self.range = range
            self.cursor = range.lowerBound
            self.onChunk = onChunk
            self.onError = onError
        }
        var end: Int64 { range.upperBound + 1 }
    }

    final class Chunk {
        let range: ClosedRange<Int64>
        var cursor: Int64
        var task: URLSessionDataTask?
        var firstByteAt: Date?
        var bytes = 0
        var rejected = false
        var badResponse = false
        init(range: ClosedRange<Int64>) { self.range = range; self.cursor = range.lowerBound }
        var remaining: Range<Int64> { cursor..<(range.upperBound + 1) }
    }

    init(resolved: ResolvedAudio, part: CachePartFile,
         reresolve: @escaping @Sendable (InnerTubeClientKind, Bool) async throws -> ResolvedAudio,
         onSpeed: @escaping @Sendable (Double) -> Void) {
        self.resolved = resolved
        self.part = part
        self.videoId = resolved.videoId
        self.reresolve = reresolve
        self.onSpeed = onSpeed
        self.queue = DispatchQueue(label: "ytp.stream.\(resolved.videoId)")
        // 4 KiB covers ftyp + moov + sidx (~1.1 KiB on normal songs) so the HLS playlist can be served from the very
        // first TCP packet; longer mixes whose sidx exceeds 4 KiB ask for exact box.end automatically.
        self.gate = Mp4HeaderGate(total: part.total, initialRead: 4 * 1024)
        super.init()
        let ops = OperationQueue()
        ops.maxConcurrentOperationCount = 1
        ops.underlyingQueue = queue
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: config, delegate: self, delegateQueue: ops)
        restoreObserver = NotificationCenter.default.addObserver(forName: Self.networkRestoredNotification, object: nil,
                                                                 queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.retryNow() }
        }
    }

    static let networkRestoredNotification = Notification.Name("ytp.stream.networkRestored")

    /// The network is back (engine's path monitor): every stream retries what it was waiting for at once.
    static func networkRestored() {
        NotificationCenter.default.post(name: networkRestoredNotification, object: nil)
    }

    private func retryNow() {
        guard !invalidated, offlineRetries > 0 || errorsInARow > 0 else { return }
        offlineRetries = 0
        errorsInARow = 0
        reresolveNotBefore = .distantPast
        schedule()
    }

    private func scheduleRetry(after delay: Double) {
        guard !retryQueued else { return }
        retryQueued = true
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.retryQueued = false
            self.schedule()
        }
    }

    /// Errors that only say the network is missing right now (they say nothing about the URL or the file).
    static func isOffline(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        switch code {
        case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost, .cannotFindHost,
             .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff, .callIsActive:
            return true
        default:
            return false
        }
    }

    var assetURL: URL { URL(string: "\(Self.scheme)://\(videoId).m4a") ?? URL(fileURLWithPath: "/") }

    /// The real length from the file's `sidx`, once the head has arrived (any thread).
    var realDuration: Double? { lengthLock.withLock { indexedLength } }

    /// The client that produced the URL (recovery step 1 starts after it).
    var client: InnerTubeClientKind { queue.sync { resolved.client } }

    /// MIME type for the loopback HTTP server.
    var mediaMIME: String { queue.sync { resolved.itag == 18 ? "video/mp4" : "audio/mp4" } }

    func makeAsset() -> AVURLAsset {
        let asset = AVURLAsset(url: assetURL)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    /// Starts fetching from byte 0 immediately so the head + first fragment overlap AVPlayerItem setup.
    func startStreaming() {
        queue.async { self.schedule() }
    }

    func setOnInvalidate(_ handler: @escaping @Sendable () -> Void) {
        queue.async {
            if self.invalidated {
                handler()
            } else {
                self.onInvalidate = handler
            }
        }
    }

    /// Calls `completion` once the MP4 header (`moov` + `sidx`) has been examined (or on failure).
    func waitForHeader(_ completion: @escaping @Sendable (Result<Mp4HeaderFix.Result, YTPError>) -> Void) {
        queue.async {
            if self.invalidated {
                completion(.failure(.cancelled))
                return
            }
            if let err = self.terminalError {
                completion(.failure(err))
                return
            }
            self.decideHeader()
            if let result = self.gate.result {
                completion(.success(result))
                return
            }
            self.headerWaiters.append(completion)
            self.schedule()
        }
    }

    /// Registers a loopback HTTP reader for `range`, prioritizing `range.lowerBound` and streaming bytes progressively.
    func addHTTPReader(id: UUID, range: ClosedRange<Int64>,
                       onChunk: @escaping @Sendable (Data, Bool, @escaping @Sendable () -> Void) -> Void,
                       onError: @escaping @Sendable () -> Void) {
        queue.async {
            if self.invalidated || self.terminalError != nil {
                onError()
                return
            }
            self.httpReaders[id] = HTTPReader(range: range, onChunk: onChunk, onError: onError)
            self.serve()
            self.schedule()
        }
    }

    func removeHTTPReader(id: UUID) {
        queue.async {
            self.httpReaders.removeValue(forKey: id)
            self.schedule()
        }
    }

    /// Download-then-play (strategy B): fetch the whole file, return when it's complete.
    /// Cancelling the calling task (a newer load) invalidates the session, which resumes the wait: the continuation is
    /// never left hanging.
    func downloadAll() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                queue.async {
                    if self.part.isComplete { c.resume(); return }
                    if self.invalidated { c.resume(throwing: YTPError.cancelled); return }
                    self.waiters.append(c)
                    self.schedule()
                }
            }
        } onCancel: {
            self.invalidate()
        }
    }

    func invalidate() {
        queue.async {
            guard !self.invalidated else { return }
            self.invalidated = true
            let inv = self.onInvalidate
            self.onInvalidate = nil
            if let o = self.restoreObserver { NotificationCenter.default.removeObserver(o) }
            self.restoreObserver = nil
            for c in self.tasks.values { c.task?.cancel() }
            self.tasks = [:]
            self.session?.invalidateAndCancel()
            self.session = nil
            self.pending = []
            let hw = self.headerWaiters
            self.headerWaiters = []
            for cb in hw { cb(.failure(.cancelled)) }
            let readers = Array(self.httpReaders.values)
            self.httpReaders = [:]
            for r in readers { r.onError() }
            let w = self.waiters
            self.waiters = []
            for c in w { c.resume(throwing: YTPError.cancelled) }
            inv?()
        }
    }

    // MARK: AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard !invalidated else { return false }
        pending.append(loadingRequest)
        serve()
        schedule()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        pending.removeAll { $0 === loadingRequest }
        schedule()
    }

    /// Decides the header fix as soon as the head of the file is in (see `Mp4HeaderFix`).
    private func decideHeader() {
        guard !gate.isDecided else { return }
        let part = self.part
        let decided = gate.update(available: part.available(from: 0)) { n in part.read(at: 0, maxLength: n).map { [UInt8]($0) } }
        guard decided, let result = gate.result else { return }
        lengthLock.withLock { indexedLength = result.duration }
        let headMs = Int(Date().timeIntervalSince(createdAt) * 1000)
        if let idx = result.index {
            PlaybackDiagnostics.shared.record("stream", "\(videoId) head \(headMs) ms · hls \(idx.segments.count) segs")
        }
        if let patch = result.patch {
            Log.info("stream \(videoId): length fix on the moov (\(patch.bytes.count) bytes), real length \(result.duration.map { String(format: "%.3f", $0) } ?? "from fragments") s")
        }
        let hw = headerWaiters
        headerWaiters = []
        for cb in hw { cb(.success(result)) }
    }

    /// Answers every pending request as far as the part file allows.
    private func serve() {
        decideHeader()
        var still: [AVAssetResourceLoadingRequest] = []
        for req in pending {
            if req.isCancelled || req.isFinished { continue }
            if let info = req.contentInformationRequest {
                info.contentType = resolved.itag == 18 ? AVFileType.mp4.rawValue : AVFileType.m4a.rawValue
                info.contentLength = part.total
                info.isByteRangeAccessSupported = true
            }
            guard let data = req.dataRequest else {
                req.finishLoading()
                continue
            }
            // No byte is served before the length fix is decided (the head comes first, see `schedule`).
            guard gate.isDecided else {
                still.append(req)
                continue
            }
            let end = data.requestsAllDataToEndOfResource ? part.total : min(part.total, data.requestedOffset + Int64(data.requestedLength))
            var offset = data.currentOffset
            while offset < end, let bytes = part.read(at: offset, maxLength: Int(min(Int64(Self.readPiece), end - offset))), !bytes.isEmpty {
                data.respond(with: gate.overlay(bytes, at: offset))
                offset += Int64(bytes.count)
            }
            if offset >= end {
                req.finishLoading()
            } else {
                still.append(req)
            }
        }
        pending = still
        pumpHTTPReaders()
    }

    /// Streams available bytes to every loopback HTTP reader (backpressured per send).
    private func pumpHTTPReaders() {
        guard gate.isDecided, !httpReaders.isEmpty else { return }
        for (id, reader) in Array(httpReaders) {
            guard !reader.inFlight else { continue }
            let want = reader.end - reader.cursor
            guard want > 0 else {
                httpReaders.removeValue(forKey: id)
                continue
            }
            guard let raw = part.read(at: reader.cursor, maxLength: Int(min(Int64(Self.httpReadPiece), want))), !raw.isEmpty else {
                continue
            }
            let data = gate.overlay(raw, at: reader.cursor)
            reader.cursor += Int64(raw.count)
            let isLast = reader.cursor >= reader.end
            reader.inFlight = true
            if isLast { httpReaders.removeValue(forKey: id) }
            let queue = self.queue
            reader.onChunk(data, isLast) { [weak self] in
                queue.async { [weak self] in
                    guard let self else { return }
                    if let current = self.httpReaders[id] {
                        current.inFlight = false
                        self.pumpHTTPReaders()
                    }
                }
            }
        }
    }

    /// Starts chunk requests per `ChunkScheduler`.
    private func schedule() {
        guard !invalidated, !reresolving, session != nil else { return }
        // The head first: nothing plays before the length fix is decided.
        let loaderFocus = pending.compactMap { $0.dataRequest?.currentOffset }.min()
        let httpFocus = httpReaders.values.map(\.cursor).min()
        let focus = gate.isDecided ? ([loaderFocus, httpFocus].compactMap { $0 }.min() ?? 0) : 0
        let ids = Array(tasks.keys)
        let remaining = ids.compactMap { tasks[$0]?.remaining }
        for i in ChunkScheduler.toCancel(inFlight: remaining, have: part.ranges, focus: focus) where i < ids.count {
            if let c = tasks.removeValue(forKey: ids[i]) { c.task?.cancel() }
        }
        if part.isComplete {
            finishWaiters(nil)
            return
        }
        if trustExpiry, Date() >= resolved.expiresAt, rejections == 0 {
            if Date() >= reresolveNotBefore { rejectAndReresolve(fromRejection: false) }
            return
        }
        // Keep chunk 0 uncontested until the first playable audio fragment is in so cellular bandwidth isn't split
        // during startup; once the first fragment is ready (or on a mid-song seek), run two 1 MiB chunks in parallel.
        let limit = (focus < Self.firstPlayableBytes && part.available(from: 0) < min(Self.firstPlayableBytes, part.total)) ? 1 : ChunkScheduler.maxInFlight
        while tasks.count < limit,
              let r = ChunkScheduler.next(total: part.total, have: part.ranges, inFlight: tasks.values.map(\.remaining),
                                          focus: focus, prefetchAll: true, chunkSize: Self.streamChunkSize) {
            start(r)
        }
    }

    private func start(_ r: ClosedRange<Int64>) {
        guard let session else { return }
        var req = URLRequest(url: resolved.url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in resolved.headers where k.lowercased() != "cookie" { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue(ByteRanges.header(r), forHTTPHeaderField: "Range")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.dataTask(with: req)
        let chunk = Chunk(range: r)
        chunk.task = task
        tasks[task.taskIdentifier] = chunk
        task.resume()
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let chunk = tasks[dataTask.taskIdentifier], let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        switch http.statusCode {
        case 206:
            if let cr = http.value(forHTTPHeaderField: "Content-Range").flatMap(ByteRanges.contentRange) {
                guard cr.start == chunk.range.lowerBound, cr.total == part.total else {
                    PlaybackDiagnostics.shared.record("stream", "\(videoId) \(resolved.client.rawValue) range mismatch \(cr.start)/\(cr.total) (want \(chunk.range.lowerBound)/\(part.total))")
                    chunk.badResponse = true
                    completionHandler(.cancel)
                    return
                }
            }
            completionHandler(.allow)
        case 200 where chunk.range.lowerBound == 0:
            completionHandler(.allow)
        case 403, 410:
            PlaybackDiagnostics.shared.record("stream", "\(videoId) \(resolved.client.rawValue) HTTP \(http.statusCode) on range \(chunk.range.lowerBound)-\(chunk.range.upperBound)")
            chunk.rejected = true
            completionHandler(.cancel)
        default:
            PlaybackDiagnostics.shared.record("stream", "\(videoId) \(resolved.client.rawValue) HTTP \(http.statusCode) on range \(chunk.range.lowerBound)-\(chunk.range.upperBound)")
            chunk.badResponse = true
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let chunk = tasks[dataTask.taskIdentifier] else { return }
        if chunk.firstByteAt == nil { chunk.firstByteAt = Date() }
        let room = chunk.range.upperBound + 1 - chunk.cursor
        guard room > 0 else { return }
        let slice = Int64(data.count) > room ? data.prefix(Int(room)) : data
        part.write(slice, at: chunk.cursor)
        chunk.cursor += Int64(slice.count)
        chunk.bytes += slice.count
        if part.available(from: 0) >= min(Self.firstPlayableBytes, part.total), tasks.count < ChunkScheduler.maxInFlight {
            schedule()
        }
        serve()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let chunk = tasks.removeValue(forKey: task.taskIdentifier) else { return }
        if chunk.rejected {
            rejectAndReresolve(fromRejection: true)
            return
        }
        if let error {
            if (error as? URLError)?.code == .cancelled && !chunk.badResponse { schedule(); return }
            if Self.isOffline(error) {
                // No network: wait it out (the player buffers meanwhile); the path monitor's nudge retries at once.
                offlineRetries += 1
                if offlineRetries == 1 { Log.warn("stream \(videoId): offline (\(error.localizedDescription)); waiting for the network") }
                scheduleRetry(after: min(Double(offlineRetries), 4))
                return
            }
            errorsInARow += 1
            Log.warn("stream \(videoId): chunk \(chunk.range) failed (\(errorsInARow)): \(error.localizedDescription)")
            if errorsInARow >= 4 {
                failAll(YTPError.wrap(error))
            } else {
                scheduleRetry(after: Double(errorsInARow))
            }
            return
        }
        if chunk.badResponse {
            errorsInARow += 1
            if errorsInARow >= 4 { failAll(.urlRejected("YouTube's audio file isn't reachable right now")) } else { schedule() }
            return
        }
        errorsInARow = 0
        offlineRetries = 0
        // A chunk got through: a later expiry or 403 may re-resolve again (only back-to-back rejections fail).
        rejections = 0
        if let first = chunk.firstByteAt, let kbps = QualityController.chunkSpeed(bytes: chunk.bytes, seconds: Date().timeIntervalSince(first)) {
            onSpeed(kbps)
        }
        serve()
        schedule()
    }

    // MARK: failures

    private func rejectAndReresolve(fromRejection: Bool) {
        rejections += 1
        guard rejections <= 1 else {
            failAll(.urlRejected("YouTube refused the audio link"))
            return
        }
        // A 403/410 on the very first bytes means this client's URLs are blocked (e.g. PO-token wall), not an expired
        // link: advance immediately to the next client instead of burning budget re-asking the same client.
        let switchClient = fromRejection && part.available(from: 0) == 0
        reresolving = true
        for c in tasks.values { c.task?.cancel() }
        tasks = [:]
        let reresolve = self.reresolve
        let client = resolved.client
        let queue = self.queue
        Task { [weak self] in
            let result: Result<ResolvedAudio, Error>
            do { result = .success(try await reresolve(client, switchClient)) } catch { result = .failure(error) }
            queue.async { [weak self] in self?.reresolved(result) }
        }
    }

    private func reresolved(_ result: Result<ResolvedAudio, Error>) {
        guard !invalidated else { return }
        switch result {
        case .success(let fresh):
            if fresh.contentLength.map({ $0 != part.total }) ?? false {
                failAll(.urlRejected("YouTube returned a different file"))
                return
            }
            resolved = fresh
            trustExpiry = fresh.expiresAt > Date()
            reresolving = false
            schedule()
        case .failure(let error):
            let e = YTPError.wrap(error)
            if e.isOffline || Self.isOffline(error) {
                // The link expired while offline: ask again once the network is back (nudge) or after a backoff.
                reresolving = false
                rejections = 0
                offlineRetries += 1
                let delay = min(5 * Double(offlineRetries), 60)
                reresolveNotBefore = Date().addingTimeInterval(delay)
                scheduleRetry(after: delay)
                return
            }
            failAll(e)
        }
    }

    private func failAll(_ error: YTPError) {
        reresolving = false
        terminalError = error
        for c in tasks.values { c.task?.cancel() }
        tasks = [:]
        let reqs = pending
        pending = []
        for r in reqs where !r.isFinished && !r.isCancelled { r.finishLoading(with: error) }
        let hw = headerWaiters
        headerWaiters = []
        for cb in hw { cb(.failure(error)) }
        let readers = Array(httpReaders.values)
        httpReaders = [:]
        for r in readers { r.onError() }
        finishWaiters(error)
    }

    private func finishWaiters(_ error: Error?) {
        let w = waiters
        waiters = []
        for c in w {
            if let error { c.resume(throwing: error) } else { c.resume() }
        }
    }
}
#endif
