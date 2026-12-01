import Foundation
import Testing
import YTPCore
@testable import YTPYouTube

@Suite struct InnerTubeClientTests {
    @Test func anonymousHeadersAndContext() async throws {
        let env = Env()
        let t = RecordingTransport { _, _ in json(["ok": true]) }
        _ = try await env.client(t).post("browse", body: ["browseId": "FEmusic_home", "context": ["junk": 1]])
        let r = try #require(t.requests.first)
        #expect(r.url.absoluteString == "https://music.youtube.com/youtubei/v1/browse?alt=json&prettyPrint=false")
        #expect(r.method == .post)
        #expect(r.headers == [
            "user-agent": InnerTubeClient.userAgent, "accept": "*/*", "origin": "https://music.youtube.com",
            "x-origin": "https://music.youtube.com", "referer": "https://music.youtube.com/", "x-goog-authuser": "0",
            "content-type": "application/json",
        ])
        let b = bodyJSON(r)
        #expect(b["browseId"] == "FEmusic_home")
        #expect(b["context"] == ["client": ["clientName": "WEB_REMIX", "clientVersion": "1.20231113.01.00", "hl": "en", "gl": "US"], "user": [:]])
    }

    @Test func cookieCredsAddSapisidHash() async throws {
        let env = Env()
        env.secrets.setSecret(SecretKey.ytmusicCookie, "SID=1; SAPISID=FAKESAPISID")
        let t = RecordingTransport { _, _ in json([:]) }
        _ = try await env.client(t).post("next", body: [:])
        let h = try #require(t.requests.first).headers
        #expect(h["cookie"] == "SID=1; SAPISID=FAKESAPISID")
        #expect(h["authorization"] == "SAPISIDHASH 1700000000_97a906f02d5c2584de0ad180632e8ecfda911172")
        #expect(h["x-goog-visitor-id"] == nil)
    }

    @Test func continuationVisitorKept() async throws {
        let env = Env()
        let t = RecordingTransport { _, _ in json([:]) }
        _ = try await env.client(t).post("browse", body: ["continuation": "tok", "context": ["client": ["visitorData": "V1"]]])
        let r = try #require(t.requests.first)
        #expect(r.headers["x-goog-visitor-id"] == "V1")
        #expect(bodyJSON(r).at("context", "client", "visitorData") == "V1")
    }

    @Test func freshProfileVisitorCaptureThenReuse() async throws {
        let env = Env()
        env.secrets.setSecret(SecretKey.ytmusicCookie, "SAPISID=x") // never used in fresh
        env.settings.set(SettingsKey.profileActive, "fresh")
        let t = RecordingTransport { _, _ in json(["responseContext": ["visitorData": "FRESHV"]]) }
        let c = env.client(t)
        _ = try await c.post("browse", body: [:])
        #expect(t.requests[0].headers["cookie"] == nil)
        #expect(t.requests[0].headers["x-goog-visitor-id"] == nil)
        #expect(env.settings.string(SettingsKey.profileFreshVisitor) == "FRESHV")
        _ = try await c.post("browse", body: ["context": ["client": ["visitorData": "OTHER"]]])
        #expect(t.requests[1].headers["x-goog-visitor-id"] == "FRESHV")
        #expect(bodyJSON(t.requests[1]).at("context", "client", "visitorData") == "FRESHV")
        #expect(c.signedInNow() == false)
    }

    @Test func rateLimitTripsCooldownAndScreensDontRetry() async throws {
        let env = Env()
        let t = RecordingTransport { _, _ in HTTPResponse(status: 429) }
        let c = env.client(t)
        await #expect(throws: YTPError.self) { try await c.post("search", body: [:]) }
        #expect(t.count == 1) // a screen never retries a refusal
        #expect(await c.governor.cooldownRemaining() == 60)
        // While cooling down, the next screen request doesn't reach YouTube at all.
        do {
            _ = try await c.post("browse", body: [:])
            Issue.record("expected throw")
        } catch let e as YTPError {
            guard case .rateLimited = e else { Issue.record("wrong error \(e)"); return }
        }
        #expect(t.count == 1)

        // 403 "Sorry" is a refusal too.
        let env2 = Env()
        let t2 = RecordingTransport { _, _ in HTTPResponse(status: 403, body: Data("<html>Sorry...</html>".utf8)) }
        let c2 = env2.client(t2)
        await #expect(throws: YTPError.self) { try await c2.post("search", body: [:]) }
        #expect(await c2.governor.isCoolingDown())
    }

    @Test func plain403IsFatal() async throws {
        let env = Env()
        let t = RecordingTransport { _, _ in HTTPResponse(status: 403, body: Data("forbidden".utf8)) }
        do {
            _ = try await env.client(t).post("search", body: [:])
            Issue.record("expected throw")
        } catch let e as YTPError {
            guard case .http(403, let m) = e else { Issue.record("wrong error \(e)"); return }
            #expect(m.hasPrefix("youtube music search failed: 403"))
        }
        #expect(t.count == 1)
    }

    @Test func backgroundRetriesAndCooldownWaits() async throws {
        // Background 5xx: retried after 1, 3, 9 s (each attempt spaced by the governor's background gap).
        let env = Env()
        let t = RecordingTransport { _, _ in HTTPResponse(status: 503) }
        let c = env.client(t)
        await RequestContext.$priority.withValue(.background) {
            await #expect(throws: YTPError.self) { try await c.post("browse", body: [:]) }
        }
        #expect(t.count == 4)
        #expect(env.clock.sleeps.filter { [1, 3, 9].contains($0) } == [1, 3, 9])

        // Background refused: waits out two cooldowns (60 s, 300 s), then gives up.
        let env3 = Env()
        let t3 = RecordingTransport { _, _ in HTTPResponse(status: 429) }
        let c3 = env3.client(t3)
        let start = env3.clock.now()
        await RequestContext.$priority.withValue(.background) {
            await #expect(throws: YTPError.self) { try await c3.post("browse", body: [:]) }
        }
        #expect(t3.count == 3)
        #expect(env3.clock.now().timeIntervalSince(start) >= 360)
        #expect(await c3.governor.currentStrikes == 3)
    }

    @Test func backgroundPacingGap() async throws {
        let env = Env()
        env.settings.set(SettingsKey.importPace, "very_slow")
        let t = RecordingTransport { _, _ in json([:]) }
        let c = env.client(t)
        try await RequestContext.$priority.withValue(.background) {
            _ = try await c.post("browse", body: ["browseId": "a"])
            _ = try await c.post("browse", body: ["browseId": "b"])
        }
        #expect(env.clock.sleeps.count == 1)
        let gap = env.clock.sleeps[0]
        #expect(gap >= 12 && gap <= 18) // very slow pace 12 s (> the governor's 8 s) + up to 50 % jitter
    }

    @Test func identicalConcurrentRequestsShareOneCall() async throws {
        let env = Env()
        let t = RecordingTransport { _, _ in json(["ok": true]) }
        let c = env.client(t)
        async let a = c.post("browse", body: ["browseId": "MPREb_x"])
        async let b = c.post("browse", body: ["browseId": "MPREb_x"])
        async let d = c.post("browse", body: ["browseId": "MPREb_y"])
        let (x, y, _) = try await (a, b, d)
        #expect(x == y)
        #expect(t.count == 2)
    }

    @Test func sessionExpiryTracking() async throws {
        let env = Env()
        env.secrets.setSecret(SecretKey.ytmusicCookie, "SAPISID=a")
        let loggedIn = LockedBox("0")
        let t = RecordingTransport { _, _ in
            json(["responseContext": ["serviceTrackingParams": [["params": [["key": "logged_in", "value": .string(loggedIn.value)]]]]]])
        }
        let c = env.client(t)
        let stream = env.changes.changes()
        _ = try await c.post("browse", body: [:])
        #expect(env.settings.string(SettingsKey.ytSessionExpired) == "1700000000")
        var it = stream.makeAsyncIterator()
        let change = await it.next()
        if case .youtubeAuth(let s)? = change { #expect(s.expiredSince == 1_700_000_000) } else { Issue.record("no auth change") }
        env.clock.advance(100)
        _ = try await c.post("browse", body: [:])
        #expect(env.settings.string(SettingsKey.ytSessionExpired) == "1700000000") // unchanged while still out
        loggedIn.value = "1"
        _ = try await c.post("browse", body: [:])
        #expect(env.settings.string(SettingsKey.ytSessionExpired) == nil)
        // Anonymous calls never touch it.
        env.secrets.setSecret(SecretKey.ytmusicCookie, nil)
        loggedIn.value = "0"
        _ = try await c.post("browse", body: [:])
        #expect(env.settings.string(SettingsKey.ytSessionExpired) == nil)
    }

    @Test func signatureTimestamp() async throws {
        let env = Env()
        let t = RecordingTransport { r, _ in
            if r.url.absoluteString == "https://music.youtube.com/" {
                return HTTPResponse(status: 200, body: Data(#"<script>ytcfg.set({"jsUrl":"/s/player/abc/base.js"})</script>"#.utf8))
            }
            return HTTPResponse(status: 200, body: Data("var x={signatureTimestamp:20412,y:1}".utf8))
        }
        let c = env.client(t)
        #expect(await c.signatureTimestamp() == 20412)
        #expect(await c.signatureTimestamp() == 20412)
        #expect(t.count == 2) // cached
        #expect(t.requests[1].url.absoluteString == "https://music.youtube.com/s/player/abc/base.js")
        #expect(SignatureTimestamp.timestamp(in: "sts:12345") == 12345)
    }
}

final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.withLock { v } }
        set { lock.withLock { v = newValue } }
    }
}
