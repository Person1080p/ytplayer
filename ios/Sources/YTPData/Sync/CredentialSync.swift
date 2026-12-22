import Foundation
import YTPCore

/// Credential sync (docs/SYNC.md §6.3): server → phone through E4, phone → server through E5 only for a service the
/// server lacks. Secrets go to the Keychain (`SecretStore`) only: never to SQLite or logs. The 3-way fingerprint rule
/// (`sync.cred.<service>`) stops the two sides overwriting each other.
struct CredentialSync: Sendable {
    let db: SQLiteDatabase
    let kv: any KeyValueStore
    let secrets: any SecretStore
    let client: SyncClient
    let changes: ChangeBroadcaster

    static let services = ["plex", "lastfm", "jellyfin", "listenbrainz", "librefm", "customScrobble"]

    /// The gate of §6.3; nil = allowed.
    static func gate(settings: ServerSettings, info: SyncInfo, base: String) -> SyncStatus.CredentialState? {
        guard settings.useCredentials else { return .off }
        guard info.accessTokenConfigured else { return .noServerToken }
        guard SyncTransportSecurity.isProtected(base) || settings.credentialsOverHTTP else { return .insecureAddress }
        return nil
    }

    func run(base: String) async -> SyncStatus.CredentialState {
        let bundle: CredentialsBundle
        do { bundle = try await client.credentials(base: base) } catch let e as SyncClientError {
            if case .http(_, let code, _) = e, code == "no_access_token" { return .noServerToken }
            return .error(e.summary)
        } catch { return .error("credential sync failed") }

        var toPush: [String: JSONValue] = [:]
        for service in Self.services {
            let fpKey = SettingsKey.syncCredFingerprint(service)
            if service == "lastfm", let block = bundle.block(service), !has(block["sessionKey"]?.stringValue),
               let local = localBlock(service), has(local["sessionKey"]?.stringValue) {
                // The server has Last.fm keys but nobody signed in there, and this phone is signed in: the server
                // "lacks" the service (§6.2), so offer the phone's session (stored, or key_mismatch for other keys).
                // Adopting the server's keys-only block would drop the phone's session.
                toPush[service] = local
            } else if let block = bundle.block(service) {
                let fp = CanonicalJSON.fingerprint(block)
                if fp != kv.string(fpKey) {
                    adopt(service, block)
                    kv.set(fpKey, fp)
                }
            } else if let local = localBlock(service) {
                toPush[service] = local
            }
        }
        if !toPush.isEmpty {
            do {
                let result = try await client.putCredentials(base: base, .object(toPush))
                for (service, block) in toPush where result[service] == "stored" {
                    kv.set(SettingsKey.syncCredFingerprint(service), CanonicalJSON.fingerprint(block))
                }
            } catch let e as SyncClientError { return .error(e.summary) } catch { return .error("credential sync failed") }
        }
        return .ok
    }

    // MARK: Local state

    private func has(_ s: String?) -> Bool { !(s ?? "").isEmpty }

    /// The phone's sign-in in the wire shape, or nil when it has none.
    func localBlock(_ service: String) -> JSONValue? {
        switch service {
        case "plex":
            let url = kv.string(SettingsKey.plexURL), tok = secrets.secret(SecretKey.plexToken), acct = secrets.secret(SecretKey.plexAccountToken)
            guard (has(url) && has(tok)) || has(acct) else { return nil }
            var o: [String: JSONValue] = [:]
            if has(url) && has(tok) { o["url"] = .string(url!); o["token"] = .string(tok!) }
            if has(acct) { o["accountToken"] = .string(acct!) }
            return .object(o)
        case "lastfm":
            let k = secrets.secret(SecretKey.lastfmApiKey), s = secrets.secret(SecretKey.lastfmApiSecret), sk = secrets.secret(SecretKey.lastfmSessionKey)
            guard (has(k) && has(s)) || has(sk) else { return nil }
            var o: [String: JSONValue] = [:]
            if has(k) && has(s) { o["apiKey"] = .string(k!); o["apiSecret"] = .string(s!) }
            if has(sk) {
                o["sessionKey"] = .string(sk!)
                if let u = kv.string(SettingsKey.lastfmUsername), !u.isEmpty { o["username"] = .string(u) }
            }
            return .object(o)
        case "jellyfin":
            let url = kv.string(SettingsKey.jellyfinURL), tok = secrets.secret(SecretKey.jellyfinToken)
            guard has(url), has(tok) else { return nil }
            var o: [String: JSONValue] = ["url": .string(url!), "token": .string(tok!)]
            for (key, setting) in [("userId", SettingsKey.jellyfinUserId), ("user", SettingsKey.jellyfinUser),
                                   ("serverName", SettingsKey.jellyfinServerName), ("deviceId", SettingsKey.jellyfinDeviceId)] {
                if let v = kv.string(setting), !v.isEmpty { o[key] = .string(v) }
            }
            return .object(o)
        case "listenbrainz":
            let tok = secrets.secret(SecretKey.listenbrainzToken)
            guard has(tok) else { return nil }
            var o: [String: JSONValue] = ["token": .string(tok!)]
            if let u = kv.string(SettingsKey.listenbrainzUsername), !u.isEmpty { o["username"] = .string(u) }
            return .object(o)
        case "librefm":
            let sk = secrets.secret(SecretKey.librefmSessionKey)
            guard has(sk) else { return nil }
            var o: [String: JSONValue] = ["sessionKey": .string(sk!)]
            if let u = kv.string(SettingsKey.librefmUsername), !u.isEmpty { o["username"] = .string(u) }
            return .object(o)
        case "customScrobble":
            let url = kv.string(SettingsKey.customScrobbleURL), tok = secrets.secret(SecretKey.customScrobbleToken)
            guard has(url), has(tok) else { return nil }
            var o: [String: JSONValue] = ["url": .string(url!), "token": .string(tok!)]
            if let u = kv.string(SettingsKey.customScrobbleUsername), !u.isEmpty { o["username"] = .string(u) }
            return .object(o)
        default:
            return nil
        }
    }

    // MARK: Adopt

    private func str(_ b: JSONValue, _ k: String) -> String? {
        guard let s = b[k]?.stringValue, !s.isEmpty else { return nil }
        return s
    }

    func adopt(_ service: String, _ b: JSONValue) {
        switch service {
        case "plex":
            let old = kv.string(SettingsKey.plexURL)
            if let url = str(b, "url") {
                kv.set(SettingsKey.plexURL, url)
                if old != url { _ = try? db.execute("DELETE FROM plex_matches") }
            }
            secrets.setSecret(SecretKey.plexToken, str(b, "token"))
            secrets.setSecret(SecretKey.plexAccountToken, str(b, "accountToken"))
            changes.publish(.plex)
        case "lastfm":
            let oldKey = secrets.secret(SecretKey.lastfmApiKey)
            if let k = str(b, "apiKey"), let s = str(b, "apiSecret") {
                secrets.setSecret(SecretKey.lastfmApiKey, k)
                secrets.setSecret(SecretKey.lastfmApiSecret, s)
            }
            if let sk = str(b, "sessionKey") {
                secrets.setSecret(SecretKey.lastfmSessionKey, sk)
                kv.set(SettingsKey.lastfmUsername, str(b, "username"))
            } else if let nk = str(b, "apiKey"), oldKey != nk {
                // A session key only works with the API key it was issued for.
                secrets.setSecret(SecretKey.lastfmSessionKey, nil)
            }
            changes.publish(.lastfm)
        case "jellyfin":
            if let url = str(b, "url") { kv.set(SettingsKey.jellyfinURL, url) }
            secrets.setSecret(SecretKey.jellyfinToken, str(b, "token"))
            for (key, setting) in [("userId", SettingsKey.jellyfinUserId), ("user", SettingsKey.jellyfinUser),
                                   ("serverName", SettingsKey.jellyfinServerName), ("deviceId", SettingsKey.jellyfinDeviceId)] {
                if let v = str(b, key) { kv.set(setting, v) }
            }
            changes.publish(.jellyfin)
        case "listenbrainz":
            if let tok = str(b, "token") {
                secrets.setSecret(SecretKey.listenbrainzToken, tok)
                kv.set(SettingsKey.listenbrainzUsername, str(b, "username"))
            }
            changes.publish(.lastfm)
        case "librefm":
            if let sk = str(b, "sessionKey") {
                secrets.setSecret(SecretKey.librefmSessionKey, sk)
                kv.set(SettingsKey.librefmUsername, str(b, "username"))
            }
            changes.publish(.lastfm)
        case "customScrobble":
            if let url = str(b, "url") { kv.set(SettingsKey.customScrobbleURL, url) }
            if let tok = str(b, "token") { secrets.setSecret(SecretKey.customScrobbleToken, tok) }
            kv.set(SettingsKey.customScrobbleUsername, str(b, "username"))
            changes.publish(.lastfm)
        default:
            break
        }
    }
}
