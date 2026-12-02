import Foundation
import YTPCore

/// What the YouTube page should say about the saved sign-in (pure, so it is unit tested).
/// A failed web-view refresh is only a quiet note while the saved cookie still verifies; a warning needs the
/// verify call itself to fail.
public enum SessionHealth: Equatable, Sendable {
    /// Verified OK, nothing failed.
    case healthy
    /// Verified OK but the last refresh failed: show "Last refreshed …", error under Details.
    case healthyQuiet
    /// YouTube treats the cookie as signed out: warning + "Sign in again".
    case expired
    /// Couldn't tell (offline / rate limited): no warning.
    case unknown

    public static func decide(check: SessionCheck, refreshError: String?) -> SessionHealth {
        switch check {
        case .valid: return (refreshError ?? "").isEmpty ? .healthy : .healthyQuiet
        case .expired: return .expired
        case .unknown: return .unknown
        }
    }

    /// From stored state alone (no network): expired only when the session flag is set.
    public static func from(_ s: YouTubeAuthState) -> SessionHealth {
        if s.expiredSince != nil { return .expired }
        if let e = s.syncError, !e.isEmpty { return s.verifiedAt != nil ? .healthyQuiet : .unknown }
        return .healthy
    }
}

/// Turns a saved `Cookie` header into the cookies to seed a web view's store with, so the hidden refresher sees a
/// PASTED sign-in too (WebKit's jar only has cookies from an in-app login).
public enum CookieSeed {
    public struct Entry: Equatable, Sendable {
        public var name: String
        public var value: String
        public var domain: String
        public var secure: Bool
        public var httpOnly: Bool
    }

    private static let googleOnly: Set<String> = ["NID", "AEC", "1P_JAR"]
    private static let readableByScript: Set<String> = ["APISID", "SAPISID", "__Secure-1PAPISID", "__Secure-3PAPISID", "SOCS", "CONSENT", "PREF"]

    public static func entries(fromHeader header: String) -> [Entry] {
        var out: [Entry] = []
        for kv in header.split(separator: ";") {
            let t = kv.trimmingCharacters(in: .whitespaces)
            guard let eq = t.firstIndex(of: "="), eq != t.startIndex else { continue }
            let name = String(t[..<eq]), value = String(t[t.index(after: eq)...])
            let httpOnly = !readableByScript.contains(name)
            if googleOnly.contains(name) {
                out.append(Entry(name: name, value: value, domain: ".google.com", secure: true, httpOnly: httpOnly))
            } else {
                out.append(Entry(name: name, value: value, domain: ".youtube.com", secure: true, httpOnly: httpOnly))
            }
        }
        return out
    }

    /// Whether the web view jar needs seeding: it has no SAPISID of its own.
    public static func needsSeeding(jar: [BrowserCookie]) -> Bool { CookieHeader.build(from: jar) == nil }
}
