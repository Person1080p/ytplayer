import Foundation
import Testing
import YTPCore
@testable import YTPYouTube

@Suite struct AuthAndVersionTests {
    @Test func sapisidHashVector() {
        #expect(SAPISIDHash.authorization(sapisid: "FAKESAPISID", timestamp: 1_700_000_000)
                == "SAPISIDHASH 1700000000_97a906f02d5c2584de0ad180632e8ecfda911172")
    }

    @Test func sapisidPrecedence() {
        #expect(SAPISIDHash.sapisid(fromCookieHeader: "a=1; SAPISID=xyz; __Secure-3PAPISID=abc") == "abc")
        #expect(SAPISIDHash.sapisid(fromCookieHeader: "a=1; SAPISID=xyz") == "xyz")
        #expect(SAPISIDHash.sapisid(fromCookieHeader: "a=1; b=2") == nil)
    }

    @Test func cookieHeaderFromJar() {
        let jar = [
            BrowserCookie(name: "SAPISID", value: "a", domain: ".youtube.com"),
            BrowserCookie(name: "SID", value: "b", domain: ".youtube.com"),
            BrowserCookie(name: "SID", value: "c", domain: "music.youtube.com"),
            BrowserCookie(name: "SAPISID", value: "ignored", domain: ".google.com"),
        ]
        let h = CookieHeader.build(from: jar)
        #expect(h == "SAPISID=a; SID=c")
        #expect(CookieHeader.build(from: [BrowserCookie(name: "x", value: "y", domain: ".example.com")]) == nil)
        #expect(CookieHeader.build(from: [BrowserCookie(name: "SID", value: "y", domain: ".youtube.com")]) == nil)
        // .youtube.com seen after music.youtube.com doesn't override it.
        let h2 = CookieHeader.build(from: [BrowserCookie(name: "SID", value: "m", domain: "music.youtube.com"),
                                           BrowserCookie(name: "SID", value: "y", domain: ".youtube.com"),
                                           BrowserCookie(name: "__Secure-3PAPISID", value: "p", domain: ".youtube.com")])
        #expect(h2 == "SID=m; __Secure-3PAPISID=p")
    }

    @Test func pastedHeader() {
        #expect(CookieHeader.normalizePasted("  Cookie: SAPISID=1; a=b ") == "SAPISID=1; a=b")
        #expect(CookieHeader.normalizePasted("cookie:SAPISID=1") == "SAPISID=1")
    }

    @Test func clientVersion() {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        let d = c.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 12))!
        #expect(InnerTubeClient.clientVersion(for: d) == "1.20261129.01.00")
        let midnight = c.date(from: DateComponents(year: 2026, month: 3, day: 1, hour: 0))!
        #expect(InnerTubeClient.clientVersion(for: midnight) == "1.20260228.01.00")
        #expect(InnerTubeClient.civilFromDays(0) == (1970, 1, 1))
        #expect(InnerTubeClient.civilFromDays(20_397) == (2025, 11, 5))
        #expect(InnerTubeClient.civilFromDays(-1) == (1969, 12, 31))
    }
}
