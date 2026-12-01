import Foundation
import YTPCore

/// Address handling for the sync server (docs/SYNC.md §1.1, §1.4).
public enum ServerAddress {
    /// Trim; prepend `http://` when there's no scheme; lowercase scheme and host; strip a trailing `/` and `/api`.
    /// Only http(s). A path prefix is kept (reverse proxy at `/ytp`). nil = not an acceptable address.
    public static func normalize(_ input: String) -> String? {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "http://" + s }
        guard var c = URLComponents(string: s), let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = c.host, !host.isEmpty else { return nil }
        c.scheme = scheme
        c.host = host.lowercased()
        c.query = nil; c.fragment = nil; c.user = nil; c.password = nil
        var path = c.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/api") { path.removeLast(4) }
        while path.hasSuffix("/") { path.removeLast() }
        c.path = path
        return c.string
    }

    public static func host(of address: String) -> String? {
        guard let h = URLComponents(string: address)?.host else { return nil }
        return h.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
    }

    public static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { p in p.count <= 3 && !p.isEmpty && p.allSatisfy(\.isASCII) && p.allSatisfy(\.isNumber) && Int(p)! <= 255 }
    }

    public static func isIPLiteral(_ host: String) -> Bool { isIPv4(host) || host.contains(":") }
}

/// iOS App Transport Security as configured in Info.plist (`NSAllowsLocalNetworking`): plain http only to IP literals,
/// `.local` names and short (dotless) host names.
public enum ATSPolicy {
    public static func allowsPlainHTTP(host: String) -> Bool {
        let h = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        return ServerAddress.isIPLiteral(h) || h.hasSuffix(".local") || !h.contains(".")
    }

    /// True when a request to `address` would be refused by ATS.
    public static func blocks(_ address: String) -> Bool {
        guard let c = URLComponents(string: address), c.scheme?.lowercased() == "http", let host = c.host else { return false }
        return !allowsPlainHTTP(host: host)
    }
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

    /// Normalized addresses, at most two.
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
    public static let capChoicesMB = [500, 1000, 2000, 5000, 10000, 20000]
    public var cacheCapMB: Int {
        let v = settings.int(SettingsKey.syncCacheCapMB) ?? 2000
        return Self.capChoicesMB.contains(v) ? v : 2000
    }
    public var cacheCapBytes: Int64 { Int64(cacheCapMB) * 1_048_576 }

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
                  SettingsKey.syncLastError, SettingsKey.syncClockOffsetMs] { settings.set(k, nil) }
    }
}
