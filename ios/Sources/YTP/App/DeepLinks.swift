#if os(iOS)
import Foundation
import YTPCore
import YTPYouTube

/// Pushed destinations (spec-ui 1.3). Each tab owns a stack of these.
enum Route: Hashable {
    case collection(id: String, title: String?)
    case artist(id: String)
    case artistByName(String)
    case browse(id: String, params: String?, title: String?)
    case playlists
    case playlist(id: Int)
    case spotify(id: String)
    case scrobblePlaylist(id: String)
    case stats
    case history
    case whatsNew
    case contentFilters
    case socialHub
    case settings(SettingsPage)
}

/// What a URL asks the app to do. Pure, so it is easy to reason about.
enum DeepLinkAction: Equatable {
    case tab(AppModel.Tab)
    case queue
    case nowPlaying
    case push(AppModel.Tab, Route)
    case search(q: String, tab: String?)
    case library(importOpen: Bool)
    case settings(anchor: String?, lastfm: String?)
    case playVideo(videoId: String, list: String?)
    case lastfmToken(String)
}

enum DeepLink {
    static let settingsAnchors: Set<String> = ["sources", "music-folder", "jellyfin", "spotify", "version"]

    static func parse(_ url: URL) -> DeepLinkAction? {
        if url.scheme?.lowercased() == "ytp" { return parseApp(url) }
        if let link = YouTubeLinks.parse(url.absoluteString) { return action(for: link) }
        return nil
    }

    static func action(for link: YouTubeLink) -> DeepLinkAction {
        switch link {
        case .video(let id, let list): return .playVideo(videoId: id, list: list)
        case .playlist(let id): return .push(.search, .collection(id: id, title: nil))
        case .album(let id): return .push(.search, .collection(id: id, title: nil))
        case .artist(let id): return .push(.search, .artist(id: id))
        }
    }

    private static func parseApp(_ url: URL) -> DeepLinkAction? {
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query: [String: String] = Dictionary((comps?.queryItems ?? []).compactMap { item in
            item.value.map { (item.name, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let host = (comps?.host ?? "").lowercased()
        let parts = (comps?.path ?? "").split(separator: "/").map(String.init)
        let tail = parts.first
        switch host {
        case "", "home": return .tab(.home)
        case "search": return .search(q: query["q"] ?? "", tab: query["tab"])
        case "collection":
            guard let id = tail else { return nil }
            return .push(.home, .collection(id: id, title: query["title"]))
        case "artist":
            if let id = tail { return .push(.home, .artist(id: id)) }
            if let name = query["name"], !name.isEmpty { return .push(.home, .artistByName(name)) }
            return nil
        case "browse":
            guard let id = tail else { return nil }
            return .push(.home, .browse(id: id, params: query["params"], title: query["title"]))
        case "queue": return .queue
        case "nowplaying", "now-playing": return .nowPlaying
        case "playlists":
            if let t = tail, let n = Int(t) { return .push(.playlists, .playlist(id: n)) }
            return .tab(.playlists)
        case "spotify":
            guard let id = tail else { return nil }
            return .push(.playlists, .spotify(id: id))
        case "scrobble-playlist":
            guard let id = tail else { return nil }
            return .push(.playlists, .scrobblePlaylist(id: id))
        case "stats": return .push(.library, .stats)
        case "history": return .push(.library, .history)
        case "whats-new", "whatsnew": return .push(.home, .whatsNew)
        case "content-filters", "filters": return .push(.settings, .contentFilters)
        case "social", "jam": return .push(.home, .socialHub)
        case "library": return .library(importOpen: query["import"] == "1")
        case "settings":
            let anchor = comps?.fragment ?? tail
            return .settings(anchor: anchor.flatMap { settingsAnchors.contains($0) ? $0 : nil }, lastfm: query["lastfm"])
        case "lastfm", "oauth":
            if let t = query["token"] { return .lastfmToken(t) }
            return nil
        default: return nil
        }
    }
}
#endif
