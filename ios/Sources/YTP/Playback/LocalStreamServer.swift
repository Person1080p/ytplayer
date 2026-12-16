#if os(iOS)
import Foundation
import Network
import YTPCore
import YTPPlayback

/// In-process loopback HTTP server (`127.0.0.1`, ephemeral port) serving YouTube fMP4 streams as local VOD HLS
/// playlists (`#EXT-X-BYTERANGE` into `audio.m4a`) straight from `StreamSession`'s `CachePartFile`.
///
/// Why loopback HLS instead of progressive `AVAssetResourceLoaderDelegate` (`ytpaudio://`):
/// AVFoundation's progressive MP4 reader walks every `moof` box to EOF on fragmented MP4s before reaching
/// `readyToPlay` (downloading 98–100% of the song before playing a note — 5–8 s on cellular). With local VOD HLS
/// built from the file's own `sidx`, AVPlayer knows the exact duration from the first ~1.1 KB and starts playing as
/// soon as the first ~10 s fragment (~160 KB) arrives (~0.3–0.5 s), while `StreamSession` keeps filling the cache copy
/// in the background.
final class LocalStreamServer: @unchecked Sendable {
    static let shared = LocalStreamServer()

    private final class WeakSession {
        weak var value: StreamSession?
        init(_ value: StreamSession) { self.value = value }
    }

    private let queue = DispatchQueue(label: "ytp.localstream.http")
    private let lock = NSLock()
    private var listener: NWListener?
    private var boundPort: UInt16?
    private var startWaiters: [@Sendable (UInt16?) -> Void] = []
    private var starting = false
    private var sessions: [String: WeakSession] = [:]

    /// Registers `session` and returns `http://127.0.0.1:<port>/s/<token>/index.m3u8` (nil if loopback couldn't bind).
    func register(_ session: StreamSession) async -> URL? {
        guard let port = await ensureStarted() else { return nil }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        lock.withLock {
            sessions = sessions.filter { $0.value.value != nil }
            sessions[token] = WeakSession(session)
        }
        session.setOnInvalidate { [weak self] in
            self?.unregister(token)
        }
        return URL(string: "http://127.0.0.1:\(port)/s/\(token)/index.m3u8")
    }

    func unregister(_ token: String) {
        lock.withLock { _ = sessions.removeValue(forKey: token) }
    }

    private func lookup(_ token: String) -> StreamSession? {
        lock.withLock { sessions[token]?.value }
    }

    /// Ensures the loopback listener is active; restarts it transparently if iOS tore it down while suspended.
    func ensureStarted() async -> UInt16? {
        await withCheckedContinuation { (cont: CheckedContinuation<UInt16?, Never>) in
            var immediate: UInt16??
            var shouldStart = false
            lock.withLock {
                if let p = boundPort, listener != nil {
                    immediate = .some(p)
                } else {
                    startWaiters.append { cont.resume(returning: $0) }
                    if !starting {
                        starting = true
                        shouldStart = true
                    }
                }
            }
            if let port = immediate {
                cont.resume(returning: port)
                return
            }
            if shouldStart {
                startListener()
            }
        }
    }

    private func startListener() {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        guard let l = try? NWListener(using: params) else {
            finishStart(port: nil, failedListener: nil)
            return
        }
        lock.withLock { listener = l }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self, let l else { return }
            switch state {
            case .ready:
                self.finishStart(port: l.port?.rawValue, failedListener: nil)
            case .failed(let err):
                Log.warn("local stream server listener failed: \(err)")
                self.finishStart(port: nil, failedListener: l)
            case .cancelled:
                self.finishStart(port: nil, failedListener: l)
            default:
                break
            }
        }
        l.start(queue: queue)
    }

    private func finishStart(port: UInt16?, failedListener: NWListener?) {
        let waiters: [@Sendable (UInt16?) -> Void] = lock.withLock {
            if let failedListener, listener === failedListener {
                listener = nil
                boundPort = nil
            } else if let port {
                boundPort = port
            }
            starting = false
            let w = startWaiters
            startWaiters = []
            return w
        }
        for cb in waiters { cb(port) }
    }

    // MARK: connections

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        receiveHead(c, buffer: Data())
    }

    private func receiveHead(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, done, error in
            guard let self else {
                c.cancel()
                return
            }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = CastHTTPParser.headEnd(in: buf) {
                self.handle(c, head: buf.prefix(end))
            } else if done || error != nil || buf.count > CastHTTPParser.maxHead {
                c.cancel()
            } else {
                self.receiveHead(c, buffer: buf)
            }
        }
    }

    private func handle(_ c: NWConnection, head: Data) {
        guard let req = CastHTTPParser.parse(head) else {
            finish(c, LocalStreamHTTP.errorHead(400))
            return
        }
        switch LocalStreamHTTP.route(req, peer: CastHTTPServer.peerHost(c)) {
        case .error(let status):
            finish(c, LocalStreamHTTP.errorHead(status))
        case .playlist(let token, let headOnly):
            guard let session = lookup(token) else {
                finish(c, LocalStreamHTTP.errorHead(404))
                return
            }
            servePlaylist(c, session: session, headOnly: headOnly)
        case .media(let token, let rangeHeader, let headOnly):
            guard let session = lookup(token) else {
                finish(c, LocalStreamHTTP.errorHead(404))
                return
            }
            serveMedia(c, session: session, rangeHeader: rangeHeader, headOnly: headOnly)
        }
    }

    private func servePlaylist(_ c: NWConnection, session: StreamSession, headOnly: Bool) {
        session.waitForHeader { [weak self] result in
            guard let self else {
                c.cancel()
                return
            }
            switch result {
            case .success(let header):
                if let index = header.index {
                    let body = Data(index.playlist(segmentURI: "audio.m4a").utf8)
                    var payload = LocalStreamHTTP.playlistHead(length: body.count)
                    if !headOnly { payload.append(body) }
                    self.finish(c, payload)
                } else {
                    self.finish(c, LocalStreamHTTP.redirectHead(location: "audio.m4a"))
                }
            case .failure(let err):
                let status: Int
                switch err {
                case .urlRejected, .rateLimited: status = 403
                default: status = 502
                }
                self.finish(c, LocalStreamHTTP.errorHead(status))
            }
        }
    }

    private func serveMedia(_ c: NWConnection, session: StreamSession, rangeHeader: String?, headOnly: Bool) {
        let total = session.part.total
        let range = CastByteRange.resolve(rangeHeader, total: total)
        let head = LocalStreamHTTP.mediaHead(mime: session.mediaMIME, range: range, total: total)
        guard !headOnly, head.status != 416, total > 0 else {
            finish(c, head.data)
            return
        }
        let span: ClosedRange<Int64>
        switch range {
        case .partial(let r): span = r
        default: span = 0...(total - 1)
        }
        let readerID = UUID()
        // Detect client disconnect (AVPlayer cancels a segment fetch during scrubbing) immediately.
        c.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, done, error in
            if done || error != nil {
                session.removeHTTPReader(id: readerID)
                c.cancel()
            }
        }
        c.stateUpdateHandler = { state in
            if case .cancelled = state { session.removeHTTPReader(id: readerID) }
            if case .failed = state { session.removeHTTPReader(id: readerID) }
        }
        c.send(content: head.data, completion: .contentProcessed { error in
            guard error == nil else {
                c.cancel()
                return
            }
            session.addHTTPReader(
                id: readerID,
                range: span,
                onChunk: { data, isLast, done in
                    c.send(content: data, isComplete: isLast, completion: .contentProcessed { sendErr in
                        if sendErr != nil || isLast {
                            session.removeHTTPReader(id: readerID)
                            c.cancel()
                        } else {
                            done()
                        }
                    })
                },
                onError: {
                    c.cancel()
                }
            )
        })
    }

    private func finish(_ c: NWConnection, _ data: Data) {
        c.send(content: data, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
    }
}
#endif
