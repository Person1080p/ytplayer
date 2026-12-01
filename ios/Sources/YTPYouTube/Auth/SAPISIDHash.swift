import Foundation
import YTPCore

/// `Authorization: SAPISIDHASH <ts>_<sha1hex("<ts> <SAPISID> https://music.youtube.com")>` (spec-server 2.1).
/// Test vector: ts 1700000000, sid FAKESAPISID → `SAPISIDHASH 1700000000_97a906f02d5c2584de0ad180632e8ecfda911172`.
public enum SAPISIDHash {
    public static let origin = "https://music.youtube.com"

    /// `__Secure-3PAPISID`, else `SAPISID`, from a `name=value; …` cookie header.
    public static func sapisid(fromCookieHeader header: String) -> String? {
        cookieValue(header, "__Secure-3PAPISID") ?? cookieValue(header, "SAPISID")
    }

    public static func authorization(sapisid: String, timestamp: Int, origin: String = origin) -> String {
        "SAPISIDHASH \(timestamp)_\(Digest.sha1Hex("\(timestamp) \(sapisid) \(origin)"))"
    }

    /// The value of cookie `name` in a `name=value; …` header.
    static func cookieValue(_ header: String, _ name: String) -> String? {
        for kv in header.split(separator: ";") {
            let t = kv.trimmingCharacters(in: .whitespaces)
            guard let eq = t.firstIndex(of: "=") else { continue }
            if t[..<eq] == name { return String(t[t.index(after: eq)...]) }
        }
        return nil
    }
}
