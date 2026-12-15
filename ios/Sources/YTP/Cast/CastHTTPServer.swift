#if os(iOS)
import Darwin
import Foundation
import Network
import YTPCore
import YTPPlayback

/// The tiny HTTP server a Cast receiver fetches the phone's own files from (cache copies, music-folder and synced
/// files), and the proxy for links it can't open by itself. LAN peers only, a random port, and only the songs
/// registered for the cast session, each under an unguessable 128-bit token (`CastTokenRegistry`). The request
/// rules (tokens, peers, Range) are `CastHTTPRouter` in YTPPlayback, unit-tested on Linux; this file only moves bytes.
final class CastHTTPServer: @unchecked Sendable {
    let registry = CastTokenRegistry()
    private let queue = DispatchQueue(label: "ytp.cast.http")
    private let lock = NSLock()
    private var listener: NWListener?
    private var boundPort: UInt16?
    private let upstream: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    /// Bytes per write of a file answer.
    private static let fileChunk = 256 * 1024
    /// Upstream range sizes of a proxied answer: a small first piece (quick start), then bounded chunks (googlevideo
    /// throttles open-ended ranges, spec-playback 3.1.4).
    private static let firstUpstreamChunk: Int64 = 512 * 1024
    private static let upstreamChunk: Int64 = 4 * 1024 * 1024

    var port: UInt16? {
        lock.lock()
        defer { lock.unlock() }
        return boundPort
    }

    /// Starts listening on a random port (no-op when running). Returns the port, nil when it couldn't listen.
    func start() async -> UInt16? {
        if let p = port { return p }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params, on: .any) else { return nil }
        lock.withLock { listener = l }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        let port: UInt16? = await withCheckedContinuation { (cont: CheckedContinuation<UInt16?, Never>) in
            let once = OnceFlag()
            l.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.take() { cont.resume(returning: l.port?.rawValue) }
                case .failed, .cancelled:
                    if once.take() { cont.resume(returning: nil) }
                default: break
                }
            }
            l.start(queue: queue)
        }
        lock.withLock { boundPort = port }
        if port == nil { stop() }
        Log.info("cast: server \(port.map { "listening on port \($0)" } ?? "couldn't listen")")
        return port
    }

    func stop() {
        lock.lock()
        let l = listener
        listener = nil
        boundPort = nil
        lock.unlock()
        l?.cancel()
        registry.removeAll()
    }

    /// `http://<phone LAN address>:<port><path>`, for the receiver.
    func url(forPath path: String) -> URL? {
        guard let port, let host = Self.lanAddress() else { return nil }
        let h = host.contains(":") ? "[\(host)]" : host
        return URL(string: "http://\(h):\(port)\(path)")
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
            finish(c, CastHTTPRouter.errorHead(400))
            return
        }
        let decision = CastHTTPRouter.decide(req, peer: Self.peerHost(c), registry: registry) { url in
            (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        }
        switch decision {
        case .error(let status):
            if status == 403 { Log.warn("cast: refused a request from \(Self.peerHost(c)) (not on the local network)") }
            finish(c, CastHTTPRouter.errorHead(status))
        case .file(let url, let mime, let range, let total, let headOnly):
            let h = CastHTTPRouter.fileHead(mime: mime, range: range, total: total)
            let head = CastHTTPRouter.head(status: h.status, headers: h.headers)
            guard !headOnly, h.status != 416 else {
                finish(c, head)
                return
            }
            let span: ClosedRange<Int64>
            switch range {
            case .partial(let r): span = r
            default: span = 0...(max(total, 1) - 1)
            }
            guard total > 0, let fh = try? FileHandle(forReadingFrom: url) else {
                finish(c, head)
                return
            }
            do {
                try fh.seek(toOffset: UInt64(span.lowerBound))
            } catch {
                try? fh.close()
                finish(c, CastHTTPRouter.errorHead(404))
                return
            }
            c.send(content: head, completion: .contentProcessed { [weak self] error in
                guard error == nil, let self else {
                    try? fh.close()
                    c.cancel()
                    return
                }
                self.sendFile(c, fh, remaining: span.upperBound - span.lowerBound + 1)
            })
        case .proxy(let url, let headers, let mime, let range, let headOnly):
            let session = upstream
            Task { await Self.proxy(c, session: session, url: url, headers: headers, mime: mime, range: range, headOnly: headOnly) }
        }
    }

    /// Writes the file in chunks, each after the previous one was taken by the connection (no unbounded buffering).
    private func sendFile(_ c: NWConnection, _ fh: FileHandle, remaining: Int64) {
        guard remaining > 0 else {
            try? fh.close()
            c.send(content: nil, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
            return
        }
        let n = Int(min(Int64(Self.fileChunk), remaining))
        guard let data = try? fh.read(upToCount: n), !data.isEmpty else {
            try? fh.close()
            c.cancel()
            return
        }
        c.send(content: data, completion: .contentProcessed { [weak self] error in
            guard error == nil, let self else {
                try? fh.close()
                c.cancel()
                return
            }
            self.sendFile(c, fh, remaining: remaining - Int64(data.count))
        })
    }

    private func finish(_ c: NWConnection, _ data: Data) {
        c.send(content: data, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
    }

    // MARK: proxy

    private static func proxy(_ c: NWConnection, session: URLSession, url: URL, headers: [String: String], mime: String,
                              range: String?, headOnly: Bool) async {
        let asked = range.flatMap(ByteRanges.simpleRange)
        let start = asked?.start ?? 0
        do {
            let firstEnd = asked?.end.map { min($0, start + firstUpstreamChunk - 1) } ?? (start + firstUpstreamChunk - 1)
            let (bytes, response) = try await session.bytes(for: request(url, headers: headers, range: start...firstEnd))
            guard let http = response as? HTTPURLResponse else { throw YTPError.network("No response") }
            if http.statusCode == 206, let cr = http.value(forHTTPHeaderField: "Content-Range").flatMap(ByteRanges.contentRange) {
                let end = min(asked?.end ?? (cr.total - 1), cr.total - 1)
                var h: [(String, String)] = [("Content-Type", mime), ("Accept-Ranges", "bytes"), ("Content-Length", String(end - start + 1))]
                if range != nil { h.append(("Content-Range", "bytes \(start)-\(end)/\(cr.total)")) }
                try await send(c, CastHTTPRouter.head(status: range != nil ? 206 : 200, headers: h + CastHTTPRouter.commonHeaders))
                if headOnly {
                    bytes.task.cancel()
                    return finishAsync(c)
                }
                try await pipe(bytes, to: c)
                var pos = cr.end + 1
                while pos <= end {
                    let upTo = min(pos + upstreamChunk - 1, end)
                    let (more, r2) = try await session.bytes(for: request(url, headers: headers, range: pos...upTo))
                    guard (r2 as? HTTPURLResponse)?.statusCode == 206 else { throw YTPError.network("upstream range refused") }
                    try await pipe(more, to: c)
                    pos = upTo + 1
                }
                return finishAsync(c)
            }
            guard http.statusCode == 200 else {
                Log.warn("cast: proxied link answered \(http.statusCode)")
                bytes.task.cancel()
                return finishAsync(c, CastHTTPRouter.errorHead(502))
            }
            // The upstream ignored the range (a transcode stream): relayed as a whole.
            var h: [(String, String)] = [("Content-Type", mime)]
            if http.expectedContentLength > 0 { h.append(("Content-Length", String(http.expectedContentLength))) }
            try await send(c, CastHTTPRouter.head(status: 200, headers: h + CastHTTPRouter.commonHeaders))
            if headOnly {
                bytes.task.cancel()
                return finishAsync(c)
            }
            try await pipe(bytes, to: c)
            finishAsync(c)
        } catch {
            Log.warn("cast: proxy stopped: \(YTPError.wrap(error).message)")
            c.cancel()
        }
    }

    private static func request(_ url: URL, headers: [String: String], range: ClosedRange<Int64>) -> URLRequest {
        var r = URLRequest(url: url)
        for (k, v) in headers where k.lowercased() != "cookie" && k.lowercased() != "range" { r.setValue(v, forHTTPHeaderField: k) }
        r.setValue(ByteRanges.header(range), forHTTPHeaderField: "Range")
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return r
    }

    private static func pipe(_ bytes: URLSession.AsyncBytes, to c: NWConnection) async throws {
        var buf = Data()
        buf.reserveCapacity(64 * 1024)
        for try await b in bytes {
            buf.append(b)
            if buf.count >= 64 * 1024 {
                try await send(c, buf)
                buf.removeAll(keepingCapacity: true)
            }
        }
        if !buf.isEmpty { try await send(c, buf) }
    }

    private static func send(_ c: NWConnection, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            c.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    private static func finishAsync(_ c: NWConnection, _ data: Data? = nil) {
        c.send(content: data, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
    }

    // MARK: addresses

    static func peerHost(_ c: NWConnection) -> String {
        guard case .hostPort(let host, _) = c.endpoint else { return "" }
        switch host {
        case .ipv4(let a): return "\(a)"
        case .ipv6(let a): return "\(a)"
        case .name(let n, _): return n
        @unknown default: return ""
        }
    }

    /// The phone's Wi-Fi (or wired) IPv4 address on the local network, else a private IPv6 one.
    static func lanAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var v4: [(String, String)] = [], v6: [(String, String)] = []
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            let flags = Int32(cur.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let sa = cur.pointee.ifa_addr else { continue }
            let family = Int32(sa.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let name = String(cString: cur.pointee.ifa_name)
            let addr = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard CastPeerPolicy.isLAN(addr), !addr.hasPrefix("127.") else { continue }
            if family == AF_INET { v4.append((name, addr)) } else if !addr.lowercased().hasPrefix("fe80") { v6.append((name, addr)) }
        }
        // Wi-Fi first (en0), then other interfaces (a wired adapter, the personal hotspot bridge).
        let pick = { (list: [(String, String)]) in (list.first { $0.0 == "en0" } ?? list.first)?.1 }
        return pick(v4) ?? pick(v6)
    }
}

/// A flag that is taken once (continuations resumed from callbacks that can fire more than once).
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if taken { return false }
        taken = true
        return true
    }
}
#endif
