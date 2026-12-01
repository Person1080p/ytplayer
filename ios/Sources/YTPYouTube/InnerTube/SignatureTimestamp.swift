import Foundation
import YTPCore

/// Reads the `signatureTimestamp` of YouTube Music's live player script (spec-server 2.9):
/// `GET https://music.youtube.com/` → `"jsUrl":"…"` → `GET <jsUrl>` → `(?:signatureTimestamp|sts)\s*:\s*(\d{5})`.
public enum SignatureTimestamp {
    public static func fetch(get: @Sendable (URL) async throws -> HTTPResponse) async throws -> Int {
        guard let home = URL(string: InnerTubeClient.origin + "/") else { throw YTPError.badRequest("bad url") }
        let page = try await get(home)
        guard page.isSuccess else { throw YTPError.http(status: page.status, message: "\(home): HTTP \(page.status)") }
        guard let jsUrl = jsURL(in: page.text), let js = URL(string: InnerTubeClient.origin + jsUrl) else {
            throw YTPError.unavailable("no player script URL on the YouTube Music page")
        }
        let script = try await get(js)
        guard script.isSuccess else { throw YTPError.http(status: script.status, message: "\(js): HTTP \(script.status)") }
        guard let sts = timestamp(in: script.text) else { throw YTPError.unavailable("no signature timestamp in the player script") }
        return sts
    }

    public static func jsURL(in page: String) -> String? {
        firstCapture(#""jsUrl":"([^"]+)""#, page)
    }

    public static func timestamp(in script: String) -> Int? {
        firstCapture(#"(?:signatureTimestamp|sts)\s*:\s*(\d{5})"#, script).flatMap { Int($0) }
    }

    static func firstCapture(_ pattern: String, _ s: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }
}
