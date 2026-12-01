#if os(iOS)
import Foundation
import Network
import YTPCore
import YTPData

/// `NWPathMonitor` for server sync: tells the cache sync whether the current network is unmetered (Wi-Fi or wired, not
/// Low Data Mode, not a hotspot) and nudges `SyncService` when the network changes (docs/SYNC.md 1.2, 7.3).
///
/// It also runs the Local Network permission check (TN3179): a short TCP `NWConnection` to the server. Connecting to a
/// local address is what makes iOS show its Local Network prompt (and list the app under Settings → Privacy → Local
/// Network). When access is denied, the connection waits with the path's unsatisfied reason `.localNetworkDenied` (or the
/// Bonjour `kDNSServiceErr_PolicyDenied` error for a `.local` name). iOS retries such a connection by itself once the user
/// allows access, so the connection is kept for a while and a late success triggers a new probe.
final class SyncNetwork: NetworkConditions, @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "ytp.sync.network")
    private let lock = NSLock()
    private var unmetered = false
    private var signature = ""
    private var onChange: (@Sendable () -> Void)?

    /// How long a check waits for an answer, and how long a waiting connection is kept for a late "allowed".
    private static let answerTimeout: Double = 3
    private static let lingerTimeout: Double = 120
    /// `kDNSServiceErr_PolicyDenied`.
    private static let policyDenied: Int32 = -65570

    var isUnmetered: Bool { get async { lock.withLock { unmetered } } }

    /// `onChange` fires when the path becomes satisfied or its interfaces change (not on the first update), and when a
    /// Local Network check that iOS held back gets through after the user allowed access.
    func start(onChange: @escaping @Sendable () -> Void) {
        lock.withLock { self.onChange = onChange }
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let ok = path.status == .satisfied && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
                && !path.isConstrained && !path.isExpensive
            let sig = "\(path.status)|" + path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            let changed: Bool = self.lock.withLock {
                self.unmetered = ok
                let was = self.signature
                self.signature = sig
                return !was.isEmpty && was != sig && path.status == .satisfied
            }
            if changed { onChange() }
        }
        monitor.start(queue: queue)
    }

    func checkLocalNetwork(host: String, port: Int) async -> LocalNetworkAccess {
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: max(1, min(port, 65535)))) else { return .unknown }
        let params = NWParameters.tcp
        params.prohibitedInterfaceTypes = [.cellular]
        let connection = NWConnection(host: NWEndpoint.Host(host), port: p, using: params)
        let probe = LocalNetworkProbe(connection: connection, queue: queue) { [weak self] in
            Log.info("local network access granted for \(host); probing the server again")
            self?.lock.withLock { self?.onChange }?()
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in probe.start(cont, answer: Self.answerTimeout, linger: Self.lingerTimeout, policyDenied: Self.policyDenied) }
        } onCancel: {
            probe.cancel()
        }
    }
}

/// One `NWConnection` used only to learn the Local Network state; it never sends data.
private final class LocalNetworkProbe: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let lateGrant: @Sendable () -> Void
    private var cont: CheckedContinuation<LocalNetworkAccess, Never>?
    /// What the check returned to its caller (nil = still waiting).
    private var delivered: LocalNetworkAccess?
    private var finished = false

    init(connection: NWConnection, queue: DispatchQueue, lateGrant: @escaping @Sendable () -> Void) {
        self.connection = connection; self.queue = queue; self.lateGrant = lateGrant
    }

    func start(_ cont: CheckedContinuation<LocalNetworkAccess, Never>, answer: Double, linger: Double, policyDenied: Int32) {
        queue.async { [self] in
            self.cont = cont
            if finished { resolve(.unknown); return }
            // Strong captures keep the probe (and its connection) alive until `finish()`, which breaks the cycle.
            connection.stateUpdateHandler = { state in self.handle(state, policyDenied: policyDenied) }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + answer) { self.resolve(.unknown) }
            queue.asyncAfter(deadline: .now() + linger) { self.finish() }
        }
    }

    func cancel() { queue.async { [self] in resolve(.unknown); finish() } }

    // Runs on `queue`.
    private func handle(_ state: NWConnection.State, policyDenied: Int32) {
        switch state {
        case .ready:
            // Answered "denied"/"unknown" earlier and now through: the user just allowed access (or the host came up).
            let late = delivered != nil && delivered != .granted
            resolve(.granted)
            if late { lateGrant() }
            finish()
        case .waiting(let error), .failed(let error):
            if denied(error, policyDenied: policyDenied) {
                resolve(.denied)          // keep the connection: iOS retries it if the user allows access
            } else if case .posix(let code) = error, code == .ECONNREFUSED {
                resolve(.granted)         // the host answered with a reset: packets left the phone
                finish()
            } else if case .failed = state {
                resolve(.unknown)
                finish()
            }
        case .cancelled:
            resolve(.unknown)
        default:
            break
        }
    }

    private func denied(_ error: NWError, policyDenied: Int32) -> Bool {
        if case .localNetworkDenied? = connection.currentPath?.unsatisfiedReason { return true }
        if case .dns(let code) = error, code == policyDenied { return true }
        return false
    }

    private func resolve(_ a: LocalNetworkAccess) {
        guard let c = cont else { return }
        cont = nil
        delivered = a
        c.resume(returning: a)
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}
#endif
