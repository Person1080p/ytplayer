import Foundation
import Testing
import YTPCore
@testable import YTPYouTube

private let menu: JSONValue = ["actions": [["openPopupAction": ["popup": ["multiPageMenuRenderer": ["header": [
    "activeAccountHeaderRenderer": [
        "accountName": ["runs": [["text": "Test User"]]],
        "channelHandle": ["runs": [["text": "@testuser"]]],
        "accountPhoto": ["thumbnails": [["url": "https://example.test/a=s32"], ["url": "https://example.test/a=s88"]]],
    ],
]]]]]]]

private let jar = [
    BrowserCookie(name: "SID", value: "s", domain: ".youtube.com"),
    BrowserCookie(name: "__Secure-3PAPISID", value: "p", domain: ".youtube.com"),
]

@Suite struct AccountInfoTests {
    @Test func parsesAccountMenu() {
        let i = PageParsers.accountInfo(menu)
        #expect(i == AccountInfo(name: "Test User", handle: "@testuser", photo: "https://example.test/a=s88"))
        #expect(PageParsers.accountInfo(["actions": []]) == nil)
    }

    @Test func signInCachesInfoAndRefreshesDaily() async throws {
        let env = Env()
        let t = RecordingTransport { _, _ in json(menu) }
        let m = YouTubeAuthManager(client: env.client(t), settings: env.settings, secrets: env.secrets, clock: env.clock, changes: env.changes)
        _ = try await m.signIn(cookies: jar)
        #expect(env.settings.string(SettingsKey.ytAccountName) == "Test User")
        #expect(env.settings.string(SettingsKey.ytAccountPhoto) == "https://example.test/a=s88")
        await m.refreshAccountInfo(force: false)
        #expect(t.count == 1) // fresh: no call
        env.clock.advance(90_000)
        await m.refreshAccountInfo(force: false)
        #expect(t.count == 2)
        env.settings.set(SettingsKey.ytAccountName, nil)
        await m.refreshAccountInfo(force: false) // missing: refetch
        #expect(t.count == 3)
        #expect(env.settings.string(SettingsKey.ytAccountName) == "Test User")
    }

    @Test func failedRefreshWithWorkingCookieIsQuiet() async throws {
        let env = Env()
        let t = RecordingTransport { _, _ in json(menu) }
        let m = YouTubeAuthManager(client: env.client(t), settings: env.settings, secrets: env.secrets, clock: env.clock, changes: env.changes)
        _ = try await m.signIn(cookies: jar)
        await #expect(throws: YTPError.self) { try await m.refresh(cookies: []) }
        let s = await m.state()
        #expect(s.syncError != nil)
        #expect(s.expiredSince == nil)
        #expect(SessionHealth.from(s) == .healthyQuiet)
    }

    @Test func expiredSessionWarns() async throws {
        let env = Env()
        let ok = RecordingTransport { _, _ in json(menu) }
        let m = YouTubeAuthManager(client: env.client(ok), settings: env.settings, secrets: env.secrets, clock: env.clock, changes: env.changes)
        _ = try await m.signIn(cookies: jar)
        let out = RecordingTransport { _, _ in json(["actions": []]) }
        let m2 = YouTubeAuthManager(client: env.client(out), settings: env.settings, secrets: env.secrets, clock: env.clock, changes: env.changes)
        #expect(await m2.checkSession() == .expired)
        #expect(SessionHealth.from(await m2.state()) == .expired)
    }

    @Test func healthDecision() {
        #expect(SessionHealth.decide(check: .valid, refreshError: "x") == .healthyQuiet)
        #expect(SessionHealth.decide(check: .valid, refreshError: nil) == .healthy)
        #expect(SessionHealth.decide(check: .expired, refreshError: nil) == .expired)
        #expect(SessionHealth.decide(check: .unknown, refreshError: "x") == .unknown)
    }

    @Test func seedsPastedCookies() {
        let e = CookieSeed.entries(fromHeader: "SID=a; __Secure-3PAPISID=b; NID=c; __Secure-3PSIDTS=d")
        #expect(e.map(\.name) == ["SID", "__Secure-3PAPISID", "NID", "__Secure-3PSIDTS"])
        #expect(e.first { $0.name == "NID" }?.domain == ".google.com")
        #expect(e.first { $0.name == "SID" }?.domain == ".youtube.com")
        #expect(e.first { $0.name == "SID" }?.httpOnly == true)
        #expect(e.first { $0.name == "__Secure-3PAPISID" }?.httpOnly == false)
        #expect(e.allSatisfy { $0.secure })
        #expect(CookieSeed.needsSeeding(jar: []))
        #expect(!CookieSeed.needsSeeding(jar: jar))
    }
}
