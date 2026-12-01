import Foundation
import YTPCore

/// Reachability and auto-detect state machine (docs/SYNC.md §1.2). Probes the configured addresses in order with the
/// unauthenticated `GET /api/auth/check` (4 s), then `GET /api/sync/info` (10 s) for the server id and the clock offset.
/// Scheduling policy (when to probe) lives in `SyncService`; this actor owns the state and the backoff schedule.
public actor ServerMonitor {
    public struct Probe: Sendable {
        public var state: SyncStatus.Reachability
        public var url: String?
        public var info: SyncInfo?
    }

    /// 15 s, 30 s, 60 s, 120 s, 300 s, then every 300 s.
    public static let backoff: [Double] = [15, 30, 60, 120, 300]
    public static let periodic: Double = 300

    private let settings: ServerSettings
    private let http: any HTTPTransport
    private let clock: any Clock
    private let random: any RandomSource
    private var failures = 0

    public private(set) var state: SyncStatus.Reachability
    public private(set) var activeURL: String?
    public private(set) var info: SyncInfo?

    public init(settings: ServerSettings, http: any HTTPTransport, clock: any Clock, random: any RandomSource) {
        self.settings = settings; self.http = http; self.clock = clock; self.random = random
        state = settings.urls.isEmpty ? .notConfigured : .checking
    }

    public func resetBackoff() { failures = 0 }

    /// A sync step found the server unreachable or unauthorized after a successful probe.
    public func markFailed(_ s: SyncStatus.Reachability) { state = s }

    /// Seconds to wait before the next probe: 300 while reachable, else the backoff step (advancing it).
    public func nextDelay() -> Double {
        if case .reachable = state { failures = 0; return Self.periodic }
        let d = Self.backoff[min(failures, Self.backoff.count - 1)]
        failures += 1
        return d
    }

    private func client() -> SyncClient {
        SyncClient(http: http, deviceId: settings.deviceId(random: random), token: settings.token)
    }

    /// Probes now. Updates `state`, `activeURL`, `info`, and stores the clock offset.
    @discardableResult
    public func probe() async -> Probe {
        let urls = settings.urls
        guard !urls.isEmpty else { return set(.notConfigured, nil, nil) }
        let usable = urls.filter { !ATSPolicy.blocks($0) }
        guard !usable.isEmpty else { return set(.blockedByATS, nil, nil) }
        state = .checking
        let c = client()
        var worst: SyncStatus.Reachability = .unreachable("Can't reach the server")
        var winner: (url: String, info: SyncInfo)?
        for url in usable {
            do {
                let (info, offset, rtt) = try await probeOne(c, url)
                if rtt < 5000 { settings.settings.set(SettingsKey.syncClockOffsetMs, String(offset)) }
                if let w = winner {
                    // The second address answers too: both must be the same server.
                    if w.info.serverId != info.serverId { return set(.wrongServer, w.url, w.info) }
                } else {
                    winner = (url, info)
                    if usable.count == 1 { break }
                }
            } catch is CancellationError {
                return Probe(state: state, url: activeURL, info: self.info)
            } catch let e as SyncClientError {
                if winner != nil { continue }
                worst = Self.worse(worst, Self.map(e))
            } catch {
                if winner == nil { worst = Self.worse(worst, .unreachable("\(error)")) }
            }
        }
        if let w = winner { return set(.reachable, w.url, w.info) }
        return set(worst, nil, nil)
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
        case .unauthorized: return 3
        case .outdated: return 2
        default: return 1
        }
    }
    private static func worse(_ a: SyncStatus.Reachability, _ b: SyncStatus.Reachability) -> SyncStatus.Reachability { rank(b) > rank(a) ? b : a }

    private func set(_ s: SyncStatus.Reachability, _ url: String?, _ info: SyncInfo?) -> Probe {
        state = s; activeURL = url; self.info = info
        return Probe(state: s, url: url, info: info)
    }
}
