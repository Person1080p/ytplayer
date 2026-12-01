import Foundation
import YTPCore

/// Deezer favourites (spec-server 7.3).
public enum Deezer {
    /// A profile URL or bare id -> user id (trailing query stripped); empty when nothing usable.
    public static func userID(_ input: String) -> String {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("https://www.deezer.com/") { s = String(s.dropFirst("https://www.deezer.com/".count)) }
        if let q = s.firstIndex(where: { $0 == "?" || $0 == "#" }) { s = String(s[..<q]) }
        while s.hasSuffix("/") { s.removeLast() }
        return s.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? s
    }

    public static func favorites(http: any HTTPTransport, userId: String, token: String?) async throws -> [ImportItem] {
        var out: [ImportItem] = []
        var next: URL? = URL(string: "https://api.deezer.com/user/\(URLEncoding.formComponent(userId))/tracks?limit=100")
        var pages = 0
        while var url = next, pages < 1000 {
            pages += 1
            if let t = token, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                var items = c.queryItems ?? []
                items.append(URLQueryItem(name: "access_token", value: t))
                c.queryItems = items
                url = c.url ?? url
            }
            let res = try await http.send(HTTPRequest(method: .get, url: url, timeout: 20))
            guard res.isSuccess else { throw YTPError.http(status: res.status, message: "Deezer answered HTTP \(res.status)") }
            let v = try JSONValue.parse(res.body)
            if let err = v["error"] { throw YTPError.unavailable("deezer: \(err["message"]?.stringValue ?? "unknown error")") }
            for t in v["data"]?.arrayValue ?? [] {
                out.append(ImportItem(providerId: t["id"]?.intValue.map(String.init) ?? "", title: t["title"]?.stringValue ?? "",
                                      artist: t.at("artist", "name")?.stringValue ?? "", album: t.at("album", "title")?.stringValue,
                                      duration: t["duration"]?.intValue))
            }
            next = v["next"]?.stringValue.flatMap { URL(string: $0) }
        }
        return out
    }
}
