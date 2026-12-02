import Foundation
import Testing
import YTPCore
@testable import YTPYouTube

private let signedIn: JSONValue = ["actions": [["openPopupAction": ["popup": ["multiPageMenuRenderer": ["header": [
    "activeAccountHeaderRenderer": ["accountName": ["runs": [["text": "Ann"]]], "channelHandle": ["runs": [["text": "@ann"]]]],
]]]]]]]

private let jar = [
    BrowserCookie(name: "SID", value: "s", domain: ".youtube.com"),
    BrowserCookie(name: "__Secure-3PAPISID", value: "p", domain: ".youtube.com"),
    BrowserCookie(name: "NID", value: "g", domain: ".google.com"),
]

@Suite struct AuthManagerTests {
    func manager(_ env: Env, _ t: RecordingTransport) -> YouTubeAuthManager {
        YouTubeAuthManager(client: env.client(t), settings: env.settings, secrets: env.secrets, clock: env.clock, changes: env.changes)
    }

    @Test func signInVerifiesAndSaves() async throws {
        let env = Env()
        let t = RecordingTransport { _, _ in json(signedIn) }
        let m = manager(env, t)
        env.settings.set(SettingsKey.ytSessionExpired, "5")
        let account = try await m.signIn(cookies: jar)
        #expect(account == "Ann (@ann)")
        let req = try #require(t.requests.first)
        #expect(req.url.path == "/youtubei/v1/account/account_menu")
        #expect(req.headers["cookie"] == "SID=s; __Secure-3PAPISID=p")
        #expect(req.headers["authorization"]?.hasPrefix("SAPISIDHASH ") == true)
        #expect(env.secrets.secret(SecretKey.ytmusicCookie) == "SID=s; __Secure-3PAPISID=p")
        let s = await m.state()
        #expect(s == YouTubeAuthState(authenticated: true, activeNow: true, source: "webview", account: "Ann (@ann)",
                                      syncedAt: 1_700_000_000, syncError: nil, expiredSince: nil,
                                      accountName: "Ann", accountHandle: "@ann", accountPhoto: nil, verifiedAt: 1_700_000_000))
        env.settings.set(SettingsKey.profileActive, "fresh")
        #expect(await m.state().activeNow == false)
    }

    @Test func failedVerifyKeepsPreviousCookie() async throws {
        let env = Env()
        env.secrets.setSecret(SecretKey.ytmusicCookie, "SAPISID=old")
        let t = RecordingTransport { _, _ in json(["actions": []]) }
        let m = manager(env, t)
        await #expect(throws: YTPError.badRequest("This sign-in has expired or was signed out — YouTube treats it as a logged-out visitor.")) {
            try await m.signIn(cookieHeader: "Cookie: SAPISID=new; SID=1")
        }
        #expect(env.secrets.secret(SecretKey.ytmusicCookie) == "SAPISID=old")
        await #expect(throws: YTPError.self) { try await m.signIn(cookieHeader: "SID=1") } // no SAPISID
        await #expect(throws: YTPError.self) { try await m.signIn(cookies: [BrowserCookie(name: "SID", value: "1", domain: ".youtube.com")]) }
        #expect(t.count == 1)

        let failing = RecordingTransport { _, _ in HTTPResponse(status: 400, body: Data("bad".utf8)) }
        let m2 = manager(env, failing)
        do {
            _ = try await m2.signIn(cookieHeader: "SAPISID=new")
            Issue.record("expected throw")
        } catch let e as YTPError {
            #expect(e.message.hasPrefix("YouTube didn't accept this sign-in: "))
        }
    }

    @Test func refreshReplacesOnlyWhenDifferentAndVerified() async throws {
        let env = Env()
        let t = RecordingTransport { _, _ in json(signedIn) }
        let m = manager(env, t)
        _ = try await m.signIn(cookies: jar)
        env.clock.advance(3600)
        #expect(try await m.refresh(cookies: jar) == false) // same header: no verify call
        #expect(t.count == 1)
        #expect(env.settings.int(SettingsKey.ytCookieSyncedAt) == 1_700_003_600)
        var newer = jar
        newer[0].value = "s2"
        #expect(try await m.refresh(cookies: newer) == true)
        #expect(env.secrets.secret(SecretKey.ytmusicCookie) == "SID=s2; __Secure-3PAPISID=p")
        // A refresh that fails records the error and keeps the cookie.
        await #expect(throws: YTPError.self) { try await m.refresh(cookies: []) }
        #expect(env.settings.string(SettingsKey.ytCookieSyncError) != nil)
        #expect(env.secrets.secret(SecretKey.ytmusicCookie) == "SID=s2; __Secure-3PAPISID=p")
    }

    @Test func signOutClearsEverything() async throws {
        let env = Env()
        let t = RecordingTransport { _, _ in json(signedIn) }
        let m = manager(env, t)
        _ = try await m.signIn(cookies: jar)
        env.settings.set(SettingsKey.ytSessionExpired, "9")
        env.settings.set(SettingsKey.ytCookieSyncError, "x")
        await m.signOut()
        #expect(env.secrets.secret(SecretKey.ytmusicCookie) == nil)
        #expect(env.settings.string(SettingsKey.ytCookieAccount) == nil)
        #expect(env.settings.string(SettingsKey.ytCookieSource) == nil)
        #expect(env.settings.string(SettingsKey.ytCookieSyncError) == nil)
        #expect(env.settings.string(SettingsKey.ytSessionExpired) == nil)
        #expect(await m.state() == .signedOut)
        #expect(m.cookieHeader(from: jar) == "SID=s; __Secure-3PAPISID=p")
    }
}
