import Foundation
import YTPCore

/// Address handling for the sync server (docs/SYNC.md §1.1, §1.4).
public enum ServerAddress {
    /// Removes every whitespace character (the iOS keyboard can add a space after a `.`); prepends `http://` when there's
    /// no scheme (`https://` for a port-less `*.ts.net` name, which is what `tailscale serve` gives); lowercases scheme and
    /// host; drops a trailing `.` on the host; strips trailing `/` and `/api`, the query, fragment and user info.
    /// Only http(s), ports 1–65535 and host names made of letters, digits, `-`, `_` and `.` (or a bracketed IPv6 literal).
    /// A path prefix is kept (reverse proxy at `/ytp`). nil = not an acceptable address.
    public static func normalize(_ input: String) -> String? {
        var s = String(input.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.map(Character.init))
        guard !s.isEmpty else { return nil }
        if s.range(of: "://") == nil {
            let hostPart = s.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? s
            s = (hostPart.lowercased().hasSuffix(".ts.net") ? "https://" : "http://") + s
        }
        guard var c = URLComponents(string: s), let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = c.host?.lowercased(), !host.isEmpty else { return nil }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, validHost(host) else { return nil }
        if let p = c.port, !(1...65535).contains(p) { return nil }
        c.scheme = scheme
        c.host = host
        c.query = nil; c.fragment = nil; c.user = nil; c.password = nil
        var path = c.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.lowercased().hasSuffix("/api") { path.removeLast(4) }
        while path.hasSuffix("/") { path.removeLast() }
        c.path = path
        return c.string
    }

    private static func validHost(_ h: String) -> Bool {
        if h.hasPrefix("[") { return h.hasSuffix("]") && h.dropFirst().dropLast().allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." } }
        if h.contains(":") { return h.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." } }
        return h.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" || $0 == "." || $0 == "_" }
            && !h.hasPrefix(".") && !h.contains("..")
    }

    public static func host(of address: String) -> String? {
        guard let h = URLComponents(string: address)?.host else { return nil }
        return h.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
    }

    /// The explicit port, else 443 for https and 80 for http.
    public static func port(of address: String) -> Int? {
        guard let c = URLComponents(string: address), let scheme = c.scheme?.lowercased() else { return nil }
        return c.port ?? (scheme == "https" ? 443 : 80)
    }

    /// `host:port` as typed (port only when explicit), for diagnostics.
    public static func label(of address: String) -> String {
        guard let c = URLComponents(string: address), let h = c.host else { return address }
        return h + (c.port.map { ":\($0)" } ?? "")
    }

    public static func isIPv4(_ host: String) -> Bool { ipv4(host) != nil }

    static func ipv4(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var out: [Int] = []
        for p in parts {
            guard !p.isEmpty, p.count <= 3, p.allSatisfy({ $0.isASCII && $0.isNumber }), let v = Int(p), v <= 255 else { return nil }
            out.append(v)
        }
        return out
    }

    public static func isIPLiteral(_ host: String) -> Bool { isIPv4(host) || host.contains(":") }

    /// True when iOS treats the host as on the local network (TN3179): RFC 1918 and link-local IPv4, IPv6 link-local
    /// (fe80::/10) and unique-local (fc00::/7), `.local` (mDNS) and dotless names. Connecting to one needs the user's
    /// Local Network permission. Tailscale (100.64.0.0/10) goes through the VPN interface and isn't local; loopback isn't either.
    public static func isLocalNetwork(_ host: String) -> Bool {
        let h = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if let p = ipv4(h) {
            return p[0] == 10 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168) || (p[0] == 169 && p[1] == 254)
        }
        if h.contains(":") { return h.hasPrefix("fe8") || h.hasPrefix("fe9") || h.hasPrefix("fea") || h.hasPrefix("feb") || h.hasPrefix("fc") || h.hasPrefix("fd") }
        if h == "localhost" { return false }
        return h.hasSuffix(".local") || !h.contains(".")
    }

    /// `isLocalNetwork` for a normalized address.
    public static func needsLocalNetwork(_ address: String) -> Bool { host(of: address).map(isLocalNetwork) ?? false }
}

/// "Secure transport": https, a Tailscale CGNAT address (100.64.0.0/10) or a `.ts.net` name (§1.4).
public enum SyncTransportSecurity {
    public static func isProtected(_ address: String) -> Bool {
        guard let c = URLComponents(string: address), let scheme = c.scheme?.lowercased() else { return false }
        if scheme == "https" { return true }
        guard let host = c.host?.lowercased() else { return false }
        if host.hasSuffix(".ts.net") { return true }
        if ServerAddress.isIPv4(host) {
            let p = host.split(separator: ".").compactMap { Int($0) }
            return p[0] == 100 && (64...127).contains(p[1])
        }
        return false
    }
}

/// Typed access to the `sync.*` settings and the access token (Keychain).
public struct ServerSettings: Sendable {
    public let settings: any KeyValueStore
    public let secrets: any SecretStore
    public init(settings: any KeyValueStore, secrets: any SecretStore) { self.settings = settings; self.secrets = secrets }

    /// What the last probe saw, per address ("192.168.0.243:8090: auth/check HTTP 200, sync/info HTTP 404"). Not synced.
    public static let lastProbeKey = "sync.last_probe"
    public var lastProbe: String? { settings.string(Self.lastProbeKey).flatMap { $0.isEmpty ? nil : $0 } }

    /// Normalized addresses, at most two: the primary first, then the other (Tailscale) address.
    public var urls: [String] {
        get {
            guard let raw = settings.string(SettingsKey.syncServerURLs), let data = raw.data(using: .utf8),
                  let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
            var out: [String] = []
            for s in list { if let n = ServerAddress.normalize(s), !out.contains(n) { out.append(n) } }
            return Array(out.prefix(2))
        }
        nonmutating set {
            let list = newValue.compactMap(ServerAddress.normalize).prefix(2)
            if list.isEmpty { settings.set(SettingsKey.syncServerURLs, nil); return }
            settings.set(SettingsKey.syncServerURLs, String(decoding: (try? JSONEncoder().encode(Array(list))) ?? Data("[]".utf8), as: UTF8.self))
        }
    }

    public var token: String? {
        get { secrets.secret(SecretKey.syncServerToken).flatMap { $0.isEmpty ? nil : $0 } }
        nonmutating set {
            let t = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            secrets.setSecret(SecretKey.syncServerToken, (t?.isEmpty ?? true) ? nil : t)
        }
    }

    public var enabled: Bool { settings.bool(SettingsKey.syncEnabled) ?? true }
    public var useCredentials: Bool { settings.bool(SettingsKey.syncCredentials) ?? true }
    public var credentialsOverHTTP: Bool { settings.bool(SettingsKey.syncCredentialsHTTP) ?? false }
    public var cacheDownload: Bool { settings.bool(SettingsKey.syncCacheDownload) ?? false }
    public var cacheUpload: Bool { settings.bool(SettingsKey.syncCacheUpload) ?? false }
    /// `0` = No limit (download every song the server has cached, down to the free-space floor). Stored as `0` in
    /// `sync.cache_cap_mb`; an existing value is kept as it is.
    public static let unlimitedCapMB = 0
    public static let capChoicesMB = [500, 1000, 2000, 5000, 10000, 20000, unlimitedCapMB]
    public var cacheCapMB: Int {
        let v = settings.int(SettingsKey.syncCacheCapMB) ?? 2000
        return Self.capChoicesMB.contains(v) ? v : 2000
    }
    public var cacheUnlimited: Bool { cacheCapMB == Self.unlimitedCapMB }
    /// nil = No limit.
    public var cacheCapBytes: Int64? { cacheUnlimited ? nil : Int64(cacheCapMB) * 1_048_576 }
    /// Downloads stop while the phone has less than this free (also with No limit) and resume on a later sync.
    public static let freeSpaceFloorBytes: Int64 = 2 * 1_073_741_824

    /// Generated once: 32 lowercase hex chars.
    public func deviceId(random: any RandomSource) -> String {
        if let id = settings.string(SettingsKey.syncDeviceId), !id.isEmpty { return id }
        let id = random.string(length: 32, alphabet: "0123456789abcdef")
        settings.set(SettingsKey.syncDeviceId, id)
        return id
    }

    /// Clears addresses, token, server id and cursor; local data stays.
    public func forget() {
        settings.set(SettingsKey.syncServerURLs, nil)
        secrets.setSecret(SecretKey.syncServerToken, nil)
        for k in [SettingsKey.syncServerId, SettingsKey.syncCursor, SettingsKey.syncFirstDone, SettingsKey.syncLastSyncAt,
                  SettingsKey.syncLastError, SettingsKey.syncClockOffsetMs, ServerSettings.lastProbeKey] { settings.set(k, nil) }
    }
}
