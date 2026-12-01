import Foundation
import YTPCore

/// Builds the `Cookie` header music.youtube.com would receive from the sign-in web view's jar (spec-server 3.1-3.3):
/// `music.youtube.com` (specificity 2) beats `youtube.com` (1) for the same name, other domains are ignored,
/// order of first appearance. Valid only with `__Secure-3PAPISID` or `SAPISID`.
public enum CookieHeader {
    public static func build(from cookies: [BrowserCookie]) -> String? {
        var picked: [(name: String, value: String, specificity: Int)] = []
        for c in cookies {
            var d = Substring(c.domain.lowercased())
            while d.hasPrefix(".") { d = d.dropFirst() }
            let specificity: Int
            switch d {
            case "music.youtube.com": specificity = 2
            case "youtube.com": specificity = 1
            default: continue
            }
            if let i = picked.firstIndex(where: { $0.name == c.name }) {
                if picked[i].specificity < specificity { picked[i] = (c.name, c.value, specificity) }
            } else {
                picked.append((c.name, c.value, specificity))
            }
        }
        let header = picked.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        return SAPISIDHash.sapisid(fromCookieHeader: header) == nil ? nil : header
    }

    /// A pasted header: strips a leading `Cookie:` / `cookie:` and whitespace.
    public static func normalizePasted(_ raw: String) -> String {
        var s = Substring(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        while s.hasPrefix("Cookie:") { s = s.dropFirst("Cookie:".count) }
        while s.hasPrefix("cookie:") { s = s.dropFirst("cookie:".count) }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
