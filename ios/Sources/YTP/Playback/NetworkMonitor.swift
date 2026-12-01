#if os(iOS)
import CoreTelephony
import Foundation
import Network
import YTPPlayback

/// `NWPathMonitor` → interface (Wi-Fi / cellular / wired), Low Data Mode and a 3G-class cellular hint for the quality
/// controller's initial estimate (spec-playback 2.3).
final class NetworkMonitor: @unchecked Sendable {
    struct Status: Sendable, Equatable {
        var interface: NetworkInterface
        var constrained: Bool
        var slowCellular: Bool
        var online: Bool
    }

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "ytp.network")
    private let telephony = CTTelephonyNetworkInfo()

    /// Called on the main actor whenever the path changes.
    func start(_ onChange: @escaping @MainActor @Sendable (Status) -> Void) {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let iface: NetworkInterface
            if path.usesInterfaceType(.wifi) { iface = .wifi }
            else if path.usesInterfaceType(.cellular) { iface = .cellular }
            else if path.usesInterfaceType(.wiredEthernet) { iface = .wired }
            else if path.status == .satisfied { iface = .other }
            else { iface = .unknown }
            let status = Status(interface: iface, constrained: path.isConstrained,
                                slowCellular: iface == .cellular && self.isSlowRadio(), online: path.status == .satisfied)
            Task { @MainActor in onChange(status) }
        }
        monitor.start(queue: queue)
    }

    private func isSlowRadio() -> Bool {
        let slow: Set<String> = [CTRadioAccessTechnologyGPRS, CTRadioAccessTechnologyEdge, CTRadioAccessTechnologyCDMA1x,
                                 CTRadioAccessTechnologyWCDMA, CTRadioAccessTechnologyHSDPA, CTRadioAccessTechnologyHSUPA,
                                 CTRadioAccessTechnologyCDMAEVDORev0, CTRadioAccessTechnologyCDMAEVDORevA,
                                 CTRadioAccessTechnologyCDMAEVDORevB, CTRadioAccessTechnologyeHRPD]
        guard let techs = telephony.serviceCurrentRadioAccessTechnology?.values else { return false }
        return techs.contains { slow.contains($0) }
    }
}
#endif
