import Foundation
import YTPCore

/// A YouTube / YouTube Music link typed, pasted or shared into the app (spec-ui 1.3, web `links.ts`).
public enum YouTubeLink: Hashable, Sendable {
    /// `list` kept only when it isn't a mix (`RD…`).
    case video(videoId: String, list: String?)
    case playlist(id: String)
    /// `MPRE…`.
    case album(browseId: String)
    /// `UC…`.
    case artist(browseId: String)
}

/// Port of web `parseYouTubeLink`: hosts youtu.be / youtube.com / music.youtube.com / youtube-nocookie.com with
/// `www.`/`m.` stripped, optional scheme, any whitespace → not a link; video id `^[\w-]{11}$`, list `^[\w-]{2,128}$`.
public enum YouTubeLinks {
    static let hosts: Set<String> = ["youtu.be", "youtube.com", "music.youtube.com", "youtube-nocookie.com"]

    public static func parse(_ text: String) -> YouTubeLink? {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.contains(where: { $0.isWhitespace }) else { return nil }
        // Lowercase the scheme and host ourselves (both are case-insensitive; the path and query are not, video ids
        // are case-sensitive): the iOS 17 URLComponents returns no host for "HTTPS://WWW.YOUTUBE.COM/…", although
        // Linux/macOS Foundation accept it (LinkTests.table failed only on the iOS simulator).
        // No regex here: on the iOS 17 runtime `range(of:options: [.regularExpression, .caseInsensitive])` did not
        // match "HTTPS://", so the scheme was taken for the host.
        var rest = Substring(s)
        for scheme in ["https://", "http://"] where s.lowercased().hasPrefix(scheme) {
            rest = s.dropFirst(scheme.count)
            break
        }
        let authorityEnd = rest.firstIndex(where: { "/?#".contains($0) }) ?? rest.endIndex
        let withScheme = "https://" + rest[..<authorityEnd].lowercased() + rest[authorityEnd...]
        guard let comps = URLComponents(string: withScheme), var host = comps.host?.lowercased() else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) } else if host.hasPrefix("m.") { host.removeFirst(2) }
        guard hosts.contains(host) else { return nil }

        let parts = comps.path.split(separator: "/").map(String.init)
        func query(_ name: String) -> String? { comps.queryItems?.first { $0.name == name }?.value }
        let v = query("v")
        let list = query("list").flatMap { isListId($0) ? $0 : nil }
        let realList = list.flatMap { $0.hasPrefix("RD") ? nil : $0 }

        var videoId: String?
        if host == "youtu.be" { videoId = parts.first }
        else if parts.first == "watch" { videoId = v }
        else if let p = parts.first, ["shorts", "embed", "live", "v"].contains(p), parts.count > 1 { videoId = parts[1] }
        if let id = videoId, isVideoId(id) { return .video(videoId: id, list: realList) }

        if parts.first == "playlist", let list { return .playlist(id: list) }
        if parts.first == "browse", parts.count > 1 {
            let id = parts[1]
            if id.hasPrefix("MPRE") { return .album(browseId: id) }
            if id.hasPrefix("VL"), isListId(id) { return .playlist(id: String(id.dropFirst(2))) }
            if id.hasPrefix("UC") { return .artist(browseId: id) }
        }
        if parts.first == "channel", parts.count > 1, parts[1].hasPrefix("UC") { return .artist(browseId: parts[1]) }
        if let list { return .playlist(id: list) }
        return nil
    }

    static func isWordByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F || b == 0x2D
    }

    static func isVideoId(_ s: String) -> Bool { s.utf8.count == 11 && s.utf8.allSatisfy(isWordByte) }
    static func isListId(_ s: String) -> Bool { (2...128).contains(s.utf8.count) && s.utf8.allSatisfy(isWordByte) }
}
