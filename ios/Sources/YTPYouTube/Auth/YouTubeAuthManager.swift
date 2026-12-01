import Foundation
import YTPCore

/// `YouTubeAuthService`: cookie header from the WebKit jar, `account/account_menu` verification, Keychain save,
/// sign-out, refresh (spec-server 1.5 `/ytmusic/cookie`, 3).
public final class YouTubeAuthManager: YouTubeAuthService, Sendable {
    let client: InnerTubeClient
    let settings: any KeyValueStore
    let secrets: any SecretStore
    let clock: any Clock
    let changes: ChangeBroadcaster

    public init(client: InnerTubeClient, settings: any KeyValueStore, secrets: any SecretStore, clock: any Clock,
                changes: ChangeBroadcaster) {
        self.client = client
        self.settings = settings
        self.secrets = secrets
        self.clock = clock
        self.changes = changes
    }

    /// Settings-backed state (also used by the client when the session tri-state changes).
    static func readState(settings: any KeyValueStore, secrets: any SecretStore) -> YouTubeAuthState {
        let cookie = secrets.secret(SecretKey.ytmusicCookie) ?? ""
        let authenticated = SAPISIDHash.sapisid(fromCookieHeader: cookie) != nil
        let main = settings.string(SettingsKey.profileActive) != ListenerProfile.fresh.rawValue
        return YouTubeAuthState(authenticated: authenticated, activeNow: authenticated && main,
                                source: settings.string(SettingsKey.ytCookieSource),
                                account: settings.string(SettingsKey.ytCookieAccount),
                                syncedAt: settings.int(SettingsKey.ytCookieSyncedAt),
                                syncError: settings.string(SettingsKey.ytCookieSyncError),
                                expiredSince: settings.int(SettingsKey.ytSessionExpired))
    }

    public func state() async -> YouTubeAuthState { Self.readState(settings: settings, secrets: secrets) }

    public func cookieHeader(from cookies: [BrowserCookie]) -> String? { CookieHeader.build(from: cookies) }

    public func signIn(cookies: [BrowserCookie]) async throws -> String {
        guard let header = CookieHeader.build(from: cookies) else {
            throw YTPError.badRequest("Cookie must contain SAPISID / __Secure-3PAPISID (sign in to YouTube Music first)")
        }
        return try await signIn(header: header, source: "webview")
    }

    public func signIn(cookieHeader: String) async throws -> String {
        let header = CookieHeader.normalizePasted(cookieHeader)
        guard header.contains("SAPISID") else {
            throw YTPError.badRequest("Cookie must contain SAPISID / __Secure-3PAPISID (copy it from a logged-in music.youtube.com request)")
        }
        return try await signIn(header: header, source: "manual")
    }

    private func signIn(header: String, source: String) async throws -> String {
        let account = try await verify(header)
        await save(header, source: source, account: account)
        settings.set(SettingsKey.ytCookieSyncError, nil)
        await publish()
        return account
    }

    public func refresh(cookies: [BrowserCookie]) async throws -> Bool {
        do {
            guard let header = CookieHeader.build(from: cookies) else {
                throw YTPError.badRequest("The sign-in page has no YouTube sign-in any more. Sign in again in Settings.")
            }
            var replaced = false
            if header != client.storedCookie() {
                let account = try await verify(header)
                await save(header, source: settings.string(SettingsKey.ytCookieSource) ?? "webview", account: account)
                replaced = true
            } else {
                settings.set(SettingsKey.ytCookieSyncedAt, String(clock.unixNow()))
            }
            settings.set(SettingsKey.ytCookieSyncError, nil)
            await publish()
            return replaced
        } catch {
            let e = YTPError.wrap(error)
            if e != .cancelled {
                settings.set(SettingsKey.ytCookieSyncError, e.message)
                await publish()
            }
            throw e
        }
    }

    public func signOut() async {
        secrets.setSecret(SecretKey.ytmusicCookie, nil)
        settings.deleteAll(withPrefix: SettingsKey.ytCookiePrefix) // cookie_source, _synced_at, _account, _sync_error
        await client.resetSessionState()
        await publish()
    }

    /// Tries `header` with `account/account_menu` (always the candidate, whichever profile is active).
    /// The saved cookie is never touched here, so the previous one stays on failure.
    func verify(_ header: String) async throws -> String {
        let v: JSONValue
        do {
            v = try await client.post("account/account_menu", body: [:], creds: .cookie(header))
        } catch {
            let e = YTPError.wrap(error)
            if e == .cancelled { throw e }
            throw YTPError.badRequest("YouTube didn't accept this sign-in: \(e.message)")
        }
        guard let account = PageParsers.accountLabel(v) else {
            throw YTPError.badRequest("This sign-in has expired or was signed out — YouTube treats it as a logged-out visitor.")
        }
        return account
    }

    private func save(_ header: String, source: String, account: String) async {
        await client.resetSessionState()
        secrets.setSecret(SecretKey.ytmusicCookie, header)
        settings.set(SettingsKey.ytCookieSource, source)
        settings.set(SettingsKey.ytCookieSyncedAt, String(clock.unixNow()))
        settings.set(SettingsKey.ytCookieAccount, account)
    }

    private func publish() async {
        changes.publish(.youtubeAuth(await state()))
    }
}
