import Foundation
import YTPCore

/// Reachability and auto-detect state machine (docs/SYNC.md §1.2). Probes the configured addresses in order (the primary
/// first, then the other one) with the unauthenticated `GET /api/auth/check` (4 s), then `GET /api/sync/info` (10 s) for
/// the server id and the clock offset. Scheduling policy (when to probe) lives in `SyncService`; this actor owns the
/// state, the backoff schedule and the last probe's per-address diagnostics (`ServerSettings.lastProbe`).
///
/// For a local network address (`ServerAddress.needsLocalNetwork`) each probe also asks `NetworkConditions` to open a
/// short TCP connection to the server. That brings up the iOS Local Network prompt even when URLSession fails first, and
/// tells "iOS denied the local network" apart from "the server is down".
public actor ServerMonitor {
    public struct Probe: Sendable {
        public var state: SyncStatus.Reachability
        public var url: String?
        public var info: SyncInfo?
    }

    /// 15 s, 30 s, 60 s, 120 s, 300 s, then every 300 s.
    public static let backoff: [Double] = [15, 30, 60, 120, 300]
    public static let periodic: Double = 300
    /// The `unreachable` reason when iOS reports the Local Network permission as denied.
    public static let localNetworkDenied = "local network denied"
    public static let cantReach = "Can't reach the server"

    private let settings: ServerSettings
    private let http: any HTTPTransport
    private let clock: any Clock
    private let random: any RandomSource
    private let network: (any NetworkConditions)?
    private var failures = 0

    public private(set) var state: SyncStatus.Reachability
    public private(set) var activeURL: String?
    public private(set) var info: SyncInfo?

    public init(settings: ServerSettings, http: any HTTPTransport, clock: any Clock, random: any RandomSource,
                network: (any NetworkConditions)? = nil) {
        self.settings = settings; self.http = http; self.clock = clock; self.random = random; self.network = network
        state = settings.urls.isEmpty ? .notConfigured : .checking
    }

    public func resetBackoff() { failures = 0 }

    /// A sync step found the server unreachable or unauthorized after a successful probe.
    public func markFailed(_ s: SyncStatus.Reachability) { state = s }

    /// Seconds to wait before the next probe: 300 while reachable, and also when only a server update or a settings
    /// change can help (outdated server, wrong token, two different servers), so an old server isn't hammered; else
    /// the backoff step (advancing it).
    public func nextDelay() -> Double {
        switch state {
        case .reachable: failures = 0; return Self.periodic
        case .outdated, .unauthorized, .wrongServer: return Self.periodic
        default:
            let d = Self.backoff[min(failures, Self.backoff.count - 1)]
            failures += 1
            return d
        }
    }

    /// Opens the Local Network check for every local address without waiting: Save calls this so the iOS prompt
    /// shows up right away, even while a sync run is still busy.
    public func triggerLocalNetworkPrompt() {
        guard let network else { return }
        for url in settings.urls where ServerAddress.needsLocalNetwork(url) {
            guard let host = ServerAddress.host(of: url), let port = ServerAddress.port(of: url) else { continue }
            Task { _ = await network.checkLocalNetwork(host: host, port: port) }
        }
    }

    /// Probes now. Updates `state`, `activeURL`, `info`, the diagnostics, and stores the clock offset.
    @discardableResult
    public func probe() async -> Probe {
        let urls = settings.urls
        guard !urls.isEmpty else {
            saveNotes([])
            return set(.notConfigured, nil, nil)
        }
        state = .checking
        let deviceId = settings.deviceId(random: random)
        let token = settings.token
        var worst: SyncStatus.Reachability?
        var winner: (url: String, info: SyncInfo)?
        var notes: [String] = []
        for url in urls {
            let recorder = RecordingTransport(http)
            let c = SyncClient(http: recorder, deviceId: deviceId, token: token)
            let check = localNetworkCheck(url)
            do {
                let (info, offset, rtt) = try await probeOne(c, url)
                check?.cancel()
                notes.append(note(url, recorder, nil))
                if rtt < 5000 { settings.settings.set(SettingsKey.syncClockOffsetMs, String(offset)) }
                if let w = winner {
                    // The second address answers too: both must be the same server.
                    if w.info.serverId != info.serverId { saveNotes(notes); return set(.wrongServer, w.url, w.info) }
                } else {
                    winner = (url, info)
                    if urls.count == 1 { break }
                }
            } catch is CancellationError {
                check?.cancel()
                return Probe(state: state, url: activeURL, info: self.info)
            } catch {
                var r: SyncStatus.Reachability = (error as? SyncClientError).map(Self.map) ?? .unreachable(Self.cantReach)
                var access: LocalNetworkAccess?
                if let check {
                    if recorder.transportFailed {
                        access = await check.value
                        if access == .denied { r = .unreachable(Self.localNetworkDenied) }
                    } else {
                        check.cancel()
                    }
                }
                notes.append(note(url, recorder, access))
                if winner == nil { worst = worst.map { Self.worse($0, r) } ?? r }
            }
        }
        saveNotes(notes)
        if let w = winner { return set(.reachable, w.url, w.info) }
        return set(worst ?? .unreachable(Self.cantReach), nil, nil)
    }

    private func localNetworkCheck(_ url: String) -> Task<LocalNetworkAccess, Never>? {
        guard let network, ServerAddress.needsLocalNetwork(url), let host = ServerAddress.host(of: url),
              let port = ServerAddress.port(of: url) else { return nil }
        return Task { await network.checkLocalNetwork(host: host, port: port) }
    }

    private func probeOne(_ c: SyncClient, _ base: String) async throws -> (SyncInfo, Int64, Int64) {
        let check = try await c.authCheck(base: base)
        if check.required && !check.authenticated { throw SyncClientError.unauthorized }
        let t0 = Int64(clock.now().timeIntervalSince1970 * 1000)
        let info = try await c.info(base: base)
        let t1 = Int64(clock.now().timeIntervalSince1970 * 1000)
        guard info.protocolVersion == 1 else { throw SyncClientError.outdated }
        return (info, info.serverTimeMs - (t0 + t1) / 2, t1 - t0)
    }

    private func note(_ url: String, _ r: RecordingTransport, _ access: LocalNetworkAccess?) -> String {
        var s = ServerAddress.label(of: url) + ": " + (r.steps.isEmpty ? "no request made" : r.steps.joined(separator: ", "))
        switch access {
        case .denied?: s += "; iOS Local Network: denied"
        case .granted?: s += "; iOS Local Network: allowed"
        default: break
        }
        return s
    }

    private func saveNotes(_ notes: [String]) {
        let text = notes.joined(separator: "\n")
        let key = ServerSettings.lastProbeKey
        if settings.settings.string(key) ?? "" != text { settings.settings.set(key, text.isEmpty ? nil : text) }
    }

    /// The probe's error → state. 401 anywhere = token; a 404 from `/api/sync/info` (thrown as `.outdated`) = the server
    /// predates sync; a transport failure or a non-YTP answer = unreachable.
    static func map(_ e: SyncClientError) -> SyncStatus.Reachability {
        switch e {
        case .unauthorized: return .unauthorized
        case .outdated: return .outdated
        case .unreachable(let r): return .unreachable(r)
        case .notYTP: return .unreachable("The answer wasn't from a YTP server")
        case .cursorExpired: return .unreachable("cursor expired")
        case .http(let s, _, _): return .unreachable("HTTP \(s)")
        }
    }

    private static func rank(_ r: SyncStatus.Reachability) -> Int {
        switch r {
        case .unauthorized: return 4
        case .outdated: return 3
        case .unreachable(let why) where why == localNetworkDenied: return 2
        default: return 1
        }
    }
    private static func worse(_ a: SyncStatus.Reachability, _ b: SyncStatus.Reachability) -> SyncStatus.Reachability { rank(b) > rank(a) ? b : a }

    private func set(_ s: SyncStatus.Reachability, _ url: String?, _ info: SyncInfo?) -> Probe {
        state = s; activeURL = url; self.info = info
        return Probe(state: s, url: url, info: info)
    }
}

/// Wraps the transport for one probe and remembers what each request got: "auth/check HTTP 200", "sync/info HTTP 404",
/// or the transport error's text ("auth/check: The request timed out."). Bodies and headers are never recorded.
final class RecordingTransport: HTTPTransport, @unchecked Sendable {
    private let inner: any HTTPTransport
    private let lock = NSLock()
    private var _steps: [String] = []
    private var _transportFailed = false

    init(_ inner: any HTTPTransport) { self.inner = inner }

    var steps: [String] { lock.withLock { _steps } }
    /// The last request failed below HTTP (timeout, refused, offline, ATS, Local Network denied).
    var transportFailed: Bool { lock.withLock { _transportFailed } }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let path = request.url.path
        let name = path.range(of: "/api/").map { String(path[$0.upperBound...]) } ?? path
        do {
            let r = try await inner.send(request)
            lock.withLock { _steps.append("\(name) HTTP \(r.status)"); _transportFailed = false }
            return r
        } catch {
            let e = YTPError.wrap(error)
            if case .cancelled = e { throw error }
            lock.withLock { _steps.append("\(name): \(e.message)"); _transportFailed = true }
            throw error
        }
    }
}
