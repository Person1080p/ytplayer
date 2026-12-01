import Foundation
import YTPCore

/// Row/renderer parsers (spec-server 2.8), ported from `ytmusic.rs`.
public enum RowParsers {
    public struct Byline: Hashable, Sendable {
        public var artists: [String]
        public var album: String?
        public var duration: Int?
    }

    static let fillerWords: Set<String> = ["Song", "Video", "Episode", "Single", "EP", "Album"]

    /// Splits byline runs into artists / album / duration by page type, with positional fallbacks.
    public static func splitByline(_ runs: [JSONValue]) -> Byline {
        var artists: [String] = []
        var album: String?
        var duration: Int?
        var plain: [String] = []
        for r in runs {
            let t = r["text"]?.stringValue ?? ""
            if t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || t == " • " || t == " & " || t == ", " { continue }
            switch JSONWalk.pageType(r) {
            case "MUSIC_PAGE_TYPE_ARTIST", "MUSIC_PAGE_TYPE_USER_CHANNEL":
                artists.append(t)
            case "MUSIC_PAGE_TYPE_ALBUM":
                album = t
            default:
                if let d = JSONWalk.parseDuration(t) {
                    duration = d
                } else if !fillerWords.contains(t), !t.hasSuffix(" views"), !t.hasSuffix(" plays"),
                          !(t.utf8.count == 4 && t.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }) {
                    plain.append(t)
                }
            }
        }
        if artists.isEmpty, let first = plain.first { artists.append(first) }
        return Byline(artists: artists, album: album, duration: duration)
    }

    /// A `musicResponsiveListItemRenderer` → Track.
    public static func parseResponsive(_ item: JSONValue) -> Track? {
        guard let videoId = item.at("playlistItemData", "videoId")?.stringValue
                ?? JSONWalk.firstDeep(item, "watchEndpoint")?["videoId"]?.stringValue,
              let cols = item["flexColumns"]?.arrayValue, let first = cols.first else { return nil }
        let title = JSONWalk.text(first.at("musicResponsiveListItemFlexColumnRenderer", "text"))
        guard !title.isEmpty else { return nil }
        var runs: [JSONValue] = []
        for c in cols.dropFirst() {
            if let rs = c.at("musicResponsiveListItemFlexColumnRenderer", "text", "runs")?.arrayValue { runs.append(contentsOf: rs) }
        }
        let b = splitByline(runs)
        var duration = b.duration
        if duration == nil, let fixed = item["fixedColumns"]?.arrayValue?.first {
            duration = JSONWalk.parseDuration(JSONWalk.text(fixed.at("musicResponsiveListItemFixedColumnRenderer", "text")))
        }
        return Track(videoId: videoId, title: title, artist: b.artists.joined(separator: ", "), album: b.album,
                     duration: duration, thumbnail: JSONWalk.lastThumbnail(item["thumbnail"]))
    }

    /// A `playlistPanelVideoRenderer` (radio / watch playlist) → Track.
    public static func parsePanel(_ item: JSONValue) -> Track? {
        guard let videoId = item["videoId"]?.stringValue else { return nil }
        let b = splitByline(item.at("longBylineText", "runs")?.arrayValue ?? [])
        return Track(videoId: videoId, title: JSONWalk.text(item["title"]), artist: b.artists.joined(separator: ", "),
                     album: b.album, duration: JSONWalk.parseDuration(JSONWalk.text(item["lengthText"])),
                     thumbnail: JSONWalk.lastThumbnail(item["thumbnail"]))
    }

    /// A `musicTwoRowItemRenderer` (carousel card) → HomeItem.
    public static func parseTwoRow(_ item: JSONValue) -> HomeItem? {
        let title = JSONWalk.text(item["title"])
        let subtitle = JSONWalk.text(item["subtitle"])
        let subtitleRuns = item.at("subtitle", "runs")?.arrayValue ?? []
        let thumbnail = JSONWalk.lastThumbnail(item["thumbnailRenderer"])
        let nav = item["navigationEndpoint"]
        if let w = nav?["watchEndpoint"] {
            let videoId = w["videoId"]?.stringValue
            let playlistId = w["playlistId"]?.stringValue
            let track = videoId.map { vid -> Track in
                let b = splitByline(subtitleRuns)
                return Track(videoId: vid, title: title, artist: b.artists.joined(separator: ", "), album: b.album,
                             duration: b.duration, thumbnail: thumbnail)
            }
            return HomeItem(kind: videoId != nil ? .song : .playlist, title: title, subtitle: subtitle, thumbnail: thumbnail,
                            videoId: videoId, playlistId: playlistId, track: track)
        }
        if let w = nav?["watchPlaylistEndpoint"] {
            return HomeItem(kind: .playlist, title: title, subtitle: subtitle, thumbnail: thumbnail,
                            playlistId: w["playlistId"]?.stringValue)
        }
        guard let b = nav?["browseEndpoint"], let browseId = b["browseId"]?.stringValue else { return nil }
        let kind: HomeItem.Kind
        switch JSONWalk.navPageType(nav) ?? "" {
        case "MUSIC_PAGE_TYPE_ALBUM", "MUSIC_PAGE_TYPE_AUDIOBOOK": kind = .album
        case "MUSIC_PAGE_TYPE_ARTIST", "MUSIC_PAGE_TYPE_USER_CHANNEL": kind = .artist
        default: kind = .playlist
        }
        return HomeItem(kind: kind, title: title, subtitle: subtitle, thumbnail: thumbnail,
                        playlistId: kind == .playlist ? stripVL(browseId) : nil, browseId: browseId)
    }

    /// `nav.browseEndpoint` → `{browseId, params?}`.
    public static func browseRef(_ nav: JSONValue?) -> BrowseRef? {
        guard let b = nav?["browseEndpoint"], let id = b["browseId"]?.stringValue else { return nil }
        return BrowseRef(browseId: id, params: b["params"]?.stringValue)
    }

    /// Rust `trim_start_matches("VL")`: strips every leading `VL`.
    static func stripVL(_ id: String) -> String {
        var s = Substring(id)
        while s.hasPrefix("VL") { s = s.dropFirst(2) }
        return String(s)
    }

    static func homeItem(song t: Track) -> HomeItem {
        HomeItem(kind: .song, title: t.title, subtitle: t.artist, thumbnail: t.thumbnail, videoId: t.videoId, track: t)
    }
}
