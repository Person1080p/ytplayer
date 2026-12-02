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
                                expiredSince: settings.int(SettingsKey.ytSessionExpired),
                                accountName: settings.string(SettingsKey.ytAccountName),
                                accountHandle: settings.string(SettingsKey.ytAccountHandle),
                                accountPhoto: settings.string(SettingsKey.ytAccountPhoto),
                                verifiedAt: settings.int(SettingsKey.ytVerifiedAt))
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
        let (account, info) = try await verifyInfo(header)
        await save(header, source: source, account: account)
        cache(info)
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
                let (account, info) = try await verifyInfo(header)
                await save(header, source: settings.string(SettingsKey.ytCookieSource) ?? "webview", account: account)
                cache(info)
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
                // The saved cookie may still work: find out, so the page only warns when it really expired.
                _ = await checkSession()
                await publish()
            }
            throw e
        }
    }

    public func signOut() async {
        secrets.setSecret(SecretKey.ytmusicCookie, nil)
        settings.deleteAll(withPrefix: SettingsKey.ytCookiePrefix) // cookie_source, _synced_at, _account, _sync_error
        settings.deleteAll(withPrefix: SettingsKey.ytAccountPrefix) // account_name, _handle, _photo, _info_at
        settings.set(SettingsKey.ytVerifiedAt, nil)
        await client.resetSessionState()
        await publish()
    }

    /// Tries `header` with `account/account_menu` (always the candidate, whichever profile is active).
    /// The saved cookie is never touched here, so the previous one stays on failure.
    func verify(_ header: String) async throws -> String { try await verifyInfo(header).account }

    func verifyInfo(_ header: String) async throws -> (account: String, info: AccountInfo?) {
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
        return (account, PageParsers.accountInfo(v))
    }

    /// Caches name / handle / photo (daily refresh stamp) and the verified time.
    private func cache(_ info: AccountInfo?) {
        settings.set(SettingsKey.ytVerifiedAt, String(clock.unixNow()))
        settings.set(SettingsKey.ytSessionExpired, nil)
        guard let info else { return }
        settings.set(SettingsKey.ytAccountName, info.name)
        settings.set(SettingsKey.ytAccountHandle, info.handle)
        settings.set(SettingsKey.ytAccountPhoto, info.photo)
        settings.set(SettingsKey.ytAccountInfoAt, String(clock.unixNow()))
    }

    public func storedCookieHeader() async -> String? { client.storedCookie() }

    public func refreshAccountInfo(force: Bool) async {
        guard let header = client.storedCookie() else { return }
        let age = settings.int(SettingsKey.ytAccountInfoAt).map { clock.unixNow() - $0 }
        if !force, settings.string(SettingsKey.ytAccountName) != nil, let age, age < 86_400 { return }
        if let (_, info) = try? await verifyInfo(header) {
            cache(info)
            await publish()
        }
    }

    public func checkSession() async -> SessionCheck {
        guard let header = client.storedCookie() else { return .unknown }
        do {
            let v = try await client.post("account/account_menu", body: [:], creds: .cookie(header))
            if let info = PageParsers.accountInfo(v) {
                cache(info)
                await publish()
                return .valid
            }
            if settings.int(SettingsKey.ytSessionExpired) == nil { settings.set(SettingsKey.ytSessionExpired, String(clock.unixNow())) }
            await publish()
            return .expired
        } catch { return .unknown }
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
