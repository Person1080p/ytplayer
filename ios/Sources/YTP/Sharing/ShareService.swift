#if os(iOS)
import Foundation
import UIKit
import YTPCore

/// Builds clean shareable text and links for songs, albums, artists, playlists, and listening rooms,
/// and presents the system `UIActivityViewController` from the topmost active view controller.
enum ShareService {

    // MARK: - URL Builders

    static func trackURL(_ track: Track) -> URL {
        if MediaID.isYouTubeId(track.videoId),
           let url = URL(string: "https://music.youtube.com/watch?v=\(track.videoId)") {
            return url
        }
        let query = "\(track.title) \(track.artist)".trimmingCharacters(in: .whitespacesAndNewlines)
        var comps = URLComponents()
        comps.scheme = "ytp"
        comps.host = "search"
        comps.queryItems = [URLQueryItem(name: "q", value: query)]
        return comps.url ?? URL(string: "ytp://home")!
    }

    static func albumURL(id: String, title: String? = nil) -> URL {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("MPRE") || trimmed.hasPrefix("OLAK") {
            if let url = URL(string: "https://music.youtube.com/browse/\(trimmed)") { return url }
        } else if trimmed.hasPrefix("PL") || trimmed.hasPrefix("VL") {
            let listId = trimmed.hasPrefix("VL") ? String(trimmed.dropFirst(2)) : trimmed
            if let url = URL(string: "https://music.youtube.com/playlist?list=\(listId)") { return url }
        }
        var comps = URLComponents()
        comps.scheme = "ytp"
        comps.host = "collection"
        comps.path = "/\(trimmed)"
        if let title, !title.isEmpty {
            comps.queryItems = [URLQueryItem(name: "title", value: title)]
        }
        return comps.url ?? URL(string: "ytp://home")!
    }

    static func artistURL(id: String?, name: String) -> URL {
        if let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            if id.hasPrefix("UC"), let url = URL(string: "https://music.youtube.com/channel/\(id)") {
                return url
            }
            if let url = URL(string: "ytp://artist/\(id)") { return url }
        }
        var comps = URLComponents()
        comps.scheme = "ytp"
        comps.host = "artist"
        comps.queryItems = [URLQueryItem(name: "name", value: name)]
        return comps.url ?? URL(string: "ytp://home")!
    }

    static func playlistURL(id: Int? = nil, remoteId: String? = nil, shareCode: String? = nil) -> URL {
        if let code = shareCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty,
           let url = URL(string: "ytp://social/playlist/\(code.uppercased())") {
            return url
        }
        if let remoteId = remoteId?.trimmingCharacters(in: .whitespacesAndNewlines), !remoteId.isEmpty {
            let listId = remoteId.hasPrefix("VL") ? String(remoteId.dropFirst(2)) : remoteId
            if let url = URL(string: "https://music.youtube.com/playlist?list=\(listId)") { return url }
        }
        if let id, let url = URL(string: "ytp://playlists/\(id)") {
            return url
        }
        return URL(string: "ytp://playlists")!
    }

    static func roomURL(code: String) -> URL {
        let clean = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return URL(string: "ytp://social/room/\(clean)") ?? URL(string: "ytp://home")!
    }

    // MARK: - Share Item Builders

    static func shareItems(for track: Track) -> [Any] {
        let label = track.artist.isEmpty ? track.title : "\(track.title) — \(track.artist)"
        return [label, trackURL(track)]
    }

    static func shareItems(forAlbum id: String, title: String, artist: String? = nil) -> [Any] {
        let label = if let artist, !artist.isEmpty { "\(title) — \(artist)" } else { title }
        return [label, albumURL(id: id, title: title)]
    }

    static func shareItems(forArtist id: String?, name: String) -> [Any] {
        return ["\(name) on YTP Music", artistURL(id: id, name: name)]
    }

    static func shareItems(forPlaylist name: String, id: Int? = nil, remoteId: String? = nil,
                           shareCode: String? = nil, trackCount: Int? = nil) -> [Any] {
        var text = name
        if let trackCount, trackCount > 0 {
            text += " (\(trackCount) \(trackCount == 1 ? "song" : "songs"))"
        }
        if let shareCode, !shareCode.isEmpty {
            text += " · Code: \(shareCode.uppercased())"
        }
        return [text, playlistURL(id: id, remoteId: remoteId, shareCode: shareCode)]
    }

    static func shareItems(forRoom room: ListeningRoom) -> [Any] {
        let text = "Join my YTP Music Jam \"\(room.name)\" · Code: \(room.code)"
        return [text, roomURL(code: room.code)]
    }

    // MARK: - Presentation

    @MainActor
    static func presentShareSheet(items: [Any], sourceRect: CGRect? = nil) {
        guard !items.isEmpty, let presenter = topViewController() else { return }
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = presenter.view
            if let sourceRect {
                popover.sourceRect = sourceRect
            } else {
                let bounds = presenter.view.bounds
                popover.sourceRect = CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
                popover.permittedArrowDirections = []
            }
        }
        presenter.present(controller, animated: true)
    }

    @MainActor static func share(track: Track) {
        presentShareSheet(items: shareItems(for: track))
    }

    @MainActor static func shareAlbum(id: String, title: String, artist: String? = nil) {
        presentShareSheet(items: shareItems(forAlbum: id, title: title, artist: artist))
    }

    @MainActor static func shareArtist(id: String?, name: String) {
        presentShareSheet(items: shareItems(forArtist: id, name: name))
    }

    @MainActor static func sharePlaylist(name: String, id: Int? = nil, remoteId: String? = nil,
                                         shareCode: String? = nil, trackCount: Int? = nil) {
        presentShareSheet(items: shareItems(forPlaylist: name, id: id, remoteId: remoteId,
                                            shareCode: shareCode, trackCount: trackCount))
    }

    @MainActor static func share(room: ListeningRoom) {
        presentShareSheet(items: shareItems(forRoom: room))
    }

    @MainActor static func share(image: UIImage, caption: String? = nil) {
        var items: [Any] = [image]
        if let caption, !caption.isEmpty { items.append(caption) }
        presentShareSheet(items: items)
    }

    @MainActor
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let keyWindow = activeScene?.windows.first(where: \.isKeyWindow) ?? activeScene?.windows.first
        guard var current = keyWindow?.rootViewController else { return nil }
        while let presented = current.presentedViewController, !presented.isBeingDismissed {
            current = presented
        }
        return current
    }
}
#endif
