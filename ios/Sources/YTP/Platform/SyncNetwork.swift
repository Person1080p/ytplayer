#if os(iOS)
import Foundation
import Network
import YTPData

/// `NWPathMonitor` for server sync: tells the cache sync whether the current network is unmetered (Wi-Fi or wired, not
/// Low Data Mode, not a hotspot) and nudges `SyncService` when the network changes (docs/SYNC.md 1.2, 7.3).
final class SyncNetwork: NetworkConditions, @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "ytp.sync.network")
    private let lock = NSLock()
    private var unmetered = false
    private var signature = ""

    var isUnmetered: Bool { get async { lock.withLock { unmetered } } }

    /// `onChange` fires when the path becomes satisfied or its interfaces change (not on the first update).
    func start(onChange: @escaping @Sendable () -> Void) {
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
}
#endif
