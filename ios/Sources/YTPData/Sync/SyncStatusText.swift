import Foundation
import YTPCore

/// The Settings → "Server & sync" status copy for each reachability state (docs/SYNC.md §1.2). Kept here, Foundation
/// only, so the mapping is unit tested on Linux.
public enum SyncStatusText {
    public static let localNetworkHint = "Allow Local Network for YTP Music in iOS Settings → Privacy."

    public static func headline(_ r: SyncStatus.Reachability, activeURL: String?, hasToken: Bool) -> String {
        switch r {
        case .notConfigured: return "Not connected. The app works on its own."
        case .checking: return "Checking…"
        case .reachable: return "Connected via \(activeURL.flatMap(ServerAddress.host(of:)) ?? "server")"
        case .unauthorized:
            return hasToken ? "Access token missing or wrong: it doesn't match YTP_ACCESS_TOKEN on the server."
                            : "Access token missing or wrong: this server needs its access token (YTP_ACCESS_TOKEN)."
        case .outdated: return "Server reachable, but it needs the sync update."
        case .blockedByATS: return "iOS refused plain http to this address. Use https or the server's IP address."
        case .wrongServer: return "These two addresses are different servers."
        case .unreachable(let why) where why == ServerMonitor.localNetworkDenied:
            return "iOS is blocking the local network for YTP Music."
        case .unreachable: return "Can't reach the server. Working offline."
        }
    }

    /// The warning line under the status, if any.
    public static func hint(_ r: SyncStatus.Reachability, urls: [String]) -> String? {
        guard case .unreachable(let why) = r else { return nil }
        if why == ServerMonitor.localNetworkDenied { return localNetworkHint }
        guard urls.contains(where: ServerAddress.needsLocalNetwork) else { return nil }
        return localNetworkHint + " Also check the iPhone is on the same Wi-Fi; a VPN (e.g. a Tailscale exit node) can route this address away from it."
    }

    /// Show the "Open Settings" button.
    public static func isLocalNetworkDenied(_ r: SyncStatus.Reachability) -> Bool {
        if case .unreachable(let why) = r { return why == ServerMonitor.localNetworkDenied }
        return false
    }
}
