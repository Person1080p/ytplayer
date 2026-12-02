import Foundation
import YTPCore

/// Page-level parsers (spec-server 2.4-2.7, 2.1 account menu), ported from `ytmusic.rs`.
public enum PageParsers {
    // MARK: Shelves (home / artist carousels)

    public static func parseShelves(_ v: JSONValue) -> [Shelf] {
        JSONWalk.findAll(v, "musicCarouselShelfRenderer").compactMap { s -> Shelf? in
            let title = JSONWalk.text(s.at("header", "musicCarouselShelfBasicHeaderRenderer", "title"))
            guard let contents = s["contents"]?.arrayValue else { return nil }
            let items: [HomeItem] = contents.compactMap { c in
                if let two = c["musicTwoRowItemRenderer"] { return RowParsers.parseTwoRow(two) }
                if let r = c["musicResponsiveListItemRenderer"], let t = RowParsers.parseResponsive(r) { return RowParsers.homeItem(song: t) }
                return nil
            }
            let rows = s["numItemsPerColumn"]?.stringValue.flatMap { Int($0) } ?? s["numItemsPerColumn"]?.intValue
            let listStyle = !items.isEmpty && items.allSatisfy { $0.track != nil } && contents.contains { $0["musicResponsiveListItemRenderer"] != nil }
            return items.isEmpty ? nil : Shelf(title: title.isEmpty ? "For you" : title, items: items, rows: listStyle ? max(rows ?? 4, 1) : nil)
        }
    }

    // MARK: Lists

    public static func parseResponsiveItems(_ v: JSONValue) -> [Track] {
        JSONWalk.dedupe(JSONWalk.findAll(v, "musicResponsiveListItemRenderer").compactMap(RowParsers.parseResponsive))
    }

    /// Not deduped (the caller dedupes across pages).
    public static func parsePanelItems(_ v: JSONValue) -> [Track] {
        JSONWalk.findAll(v, "playlistPanelVideoRenderer").compactMap(RowParsers.parsePanel)
    }

    public static func trackPage(_ v: JSONValue) -> TrackPage {
        TrackPage(tracks: parseResponsiveItems(v), continuation: listContinuation(v))
    }

    // MARK: Search

    enum Hit {
        case song(Track), video(Track), artist(HomeItem), album(HomeItem), playlist(HomeItem)
    }

    static func classifyRow(_ item: JSONValue) -> Hit? {
        guard let cols = item["flexColumns"]?.arrayValue else { return nil }
        func col(_ i: Int) -> String {
            cols.indices.contains(i) ? JSONWalk.text(cols[i].at("musicResponsiveListItemFlexColumnRenderer", "text")) : ""
        }
        let title = col(0)
        let subtitle = col(1)
        let parts = subtitle.components(separatedBy: " • ")
        let kindWord = parts.first ?? ""
        let rest = parts.dropFirst().joined(separator: " • ")
        let thumbnail = JSONWalk.lastThumbnail(item["thumbnail"])
        let nav = item["navigationEndpoint"]
        if let r = RowParsers.browseRef(nav) {
            func make(_ kind: HomeItem.Kind, _ sub: String, _ playlistId: String?) -> HomeItem {
                HomeItem(kind: kind, title: title, subtitle: sub, thumbnail: thumbnail, playlistId: playlistId, browseId: r.browseId)
            }
            switch JSONWalk.navPageType(nav) {
            case "MUSIC_PAGE_TYPE_ARTIST": return .artist(make(.artist, kindWord == "Artist" ? rest : subtitle, nil))
            case "MUSIC_PAGE_TYPE_ALBUM": return .album(make(.album, subtitle, nil))
            case "MUSIC_PAGE_TYPE_PLAYLIST": return .playlist(make(.playlist, subtitle, RowParsers.stripVL(r.browseId)))
            default: return nil // profiles, podcasts
            }
        }
        guard let track = RowParsers.parseResponsive(item) else { return nil }
        switch kindWord {
        case "Video": return .video(track)
        case "Episode", "Podcast": return nil
        default: return .song(track)
        }
    }

    public static func parseSearch(_ v: JSONValue) -> SearchResults {
        var out = SearchResults()
        if let card = JSONWalk.firstDeep(v, "musicCardShelfRenderer") {
            let run = card.at("title", "runs", 0)
            let nav = run?["navigationEndpoint"]
            let title = JSONWalk.text(card["title"])
            let subtitle = JSONWalk.text(card["subtitle"])
            let thumbnail = JSONWalk.lastThumbnail(card["thumbnail"])
            if let r = RowParsers.browseRef(nav) {
                let kind: HomeItem.Kind?
                switch JSONWalk.navPageType(nav) {
                case "MUSIC_PAGE_TYPE_ARTIST": kind = .artist
                case "MUSIC_PAGE_TYPE_ALBUM": kind = .album
                case "MUSIC_PAGE_TYPE_PLAYLIST": kind = .playlist
                default: kind = nil
                }
                if let kind {
                    var sub = Substring(subtitle)
                    while sub.hasPrefix("Artist • ") { sub = sub.dropFirst("Artist • ".count) }
                    out.top = HomeItem(kind: kind, title: title, subtitle: String(sub), thumbnail: thumbnail,
                                       playlistId: kind == .playlist ? RowParsers.stripVL(r.browseId) : nil, browseId: r.browseId)
                }
            } else if let vid = nav?.at("watchEndpoint", "videoId")?.stringValue {
                let b = RowParsers.splitByline(card.at("subtitle", "runs")?.arrayValue ?? [])
                let t = Track(videoId: vid, title: title, artist: b.artists.joined(separator: ", "), album: b.album,
                              duration: b.duration, thumbnail: thumbnail)
                out.top = HomeItem(kind: .song, title: title, subtitle: subtitle, thumbnail: thumbnail, videoId: vid, track: t)
            }
        }
        for r in JSONWalk.findAll(v, "musicResponsiveListItemRenderer") {
            switch classifyRow(r) {
            case .song(let t): out.songs.append(t)
            case .video(let t): out.videos.append(t)
            case .artist(let a): out.artists.append(a)
            case .album(let a): out.albums.append(a)
            case .playlist(let p): out.playlists.append(p)
            case nil: break
            }
        }
        if let top = out.top, top.kind == .artist {
            for i in out.songs.indices where out.songs[i].artist.isEmpty { out.songs[i].artist = top.title }
        }
        out.songs = JSONWalk.dedupe(out.songs)
        out.videos = JSONWalk.dedupe(out.videos)
        if let topId = out.top?.browseId {
            out.artists.removeAll { $0.browseId == topId }
            out.albums.removeAll { $0.browseId == topId }
        }
        return out
    }

    // MARK: Artist

    public static func parseArtist(_ v: JSONValue, id: String) -> ArtistPage? {
        guard let h = JSONWalk.firstDeep(v["header"], "musicImmersiveHeaderRenderer")
                ?? JSONWalk.firstDeep(v["header"], "musicVisualHeaderRenderer") else { return nil }
        let name = JSONWalk.text(h["title"])
        var stats: String? = JSONWalk.text(h["monthlyListenerCount"])
        if stats?.isEmpty ?? true {
            let subs = JSONWalk.text(h.at("subscriptionButton", "subscribeButtonRenderer", "subscriberCountText"))
            stats = subs.isEmpty ? nil : "\(subs) subscribers"
        }
        let radioNav = h.at("startRadioButton", "buttonRenderer", "navigationEndpoint")
        let radio = radioNav?.at("watchEndpoint", "playlistId")?.stringValue ?? radioNav?.at("watchPlaylistEndpoint", "playlistId")?.stringValue
        var topSongs: [Track] = []
        var songsPlaylistId: String?
        var shelves: [ArtistShelf] = []
        for s in JSONWalk.firstDeep(v["contents"], "sectionListRenderer")?["contents"]?.arrayValue ?? [] {
            if let shelf = s["musicShelfRenderer"] {
                topSongs += JSONWalk.findAll(shelf, "musicResponsiveListItemRenderer").compactMap(RowParsers.parseResponsive)
                let more = RowParsers.browseRef(shelf["bottomEndpoint"]) ?? RowParsers.browseRef(shelf.at("title", "runs", 0, "navigationEndpoint"))
                songsPlaylistId = more.map { RowParsers.stripVL($0.browseId) }
            } else if let c = s["musicCarouselShelfRenderer"] {
                let hh = c.at("header", "musicCarouselShelfBasicHeaderRenderer")
                let title = JSONWalk.text(hh?["title"])
                let items = (c["contents"]?.arrayValue ?? []).compactMap { $0["musicTwoRowItemRenderer"].flatMap(RowParsers.parseTwoRow) }
                if items.isEmpty { continue }
                var more = RowParsers.browseRef(hh?.at("moreContentButton", "buttonRenderer", "navigationEndpoint"))
                    ?? RowParsers.browseRef(hh?.at("title", "runs", 0, "navigationEndpoint"))
                if let m = more, !(m.browseId.hasPrefix("MPAD") || m.browseId.hasPrefix("VL")) { more = nil }
                shelves.append(ArtistShelf(title: title, items: items, more: more))
            }
        }
        let description = JSONWalk.text(h["description"])
        return ArtistPage(id: id, name: name, thumbnail: JSONWalk.lastThumbnail(h["thumbnail"]),
                          description: description.isEmpty ? nil : description, stats: stats, radioPlaylistId: radio,
                          topSongs: JSONWalk.dedupe(topSongs), songsPlaylistId: songsPlaylistId, shelves: shelves)
    }

    // MARK: Headers

    public static func headerInfo(_ v: JSONValue) -> HeaderInfo {
        for key in ["musicResponsiveHeaderRenderer", "musicDetailHeaderRenderer", "musicImmersiveHeaderRenderer"] {
            guard let h = JSONWalk.firstDeep(v, key) else { continue }
            let runs = h.at("straplineTextOne", "runs")?.arrayValue ?? h.at("subtitle", "runs")?.arrayValue
            let artistRun = runs?.first { ["MUSIC_PAGE_TYPE_ARTIST", "MUSIC_PAGE_TYPE_USER_CHANNEL"].contains(JSONWalk.pageType($0) ?? "") } ?? runs?.first
            let title = JSONWalk.text(h["title"])
            return HeaderInfo(title: title.isEmpty ? nil : title, artist: artistRun?["text"]?.stringValue,
                              thumbnail: JSONWalk.lastThumbnail(h["thumbnail"]))
        }
        return HeaderInfo()
    }

    // MARK: Continuations

    /// Radio / watch playlist next page.
    public static func findContinuation(_ v: JSONValue) -> String? {
        if let s = JSONWalk.firstDeep(v, "nextContinuationData")?["continuation"]?.stringValue { return s }
        if let s = JSONWalk.firstDeep(v, "nextRadioContinuationData")?["continuation"]?.stringValue { return s }
        return JSONWalk.firstDeep(v, "continuationCommand")?["token"]?.stringValue
    }

    /// A playlist's / album's track list next page (never the suggestions shelf's token).
    public static func listContinuation(_ v: JSONValue) -> String? {
        if let c = JSONWalk.firstDeep(v, "continuationItemRenderer"),
           let t = c.at("continuationEndpoint", "continuationCommand", "token")?.stringValue { return t }
        for k in ["musicPlaylistShelfRenderer", "musicPlaylistShelfContinuation", "musicShelfRenderer", "musicShelfContinuation"] {
            if let s = JSONWalk.firstDeep(v, k), let t = s.at("continuations", 0, "nextContinuationData", "continuation")?.stringValue { return t }
        }
        return nil
    }

    /// The home feed's own next page (on `sectionListRenderer` on page 1, `sectionListContinuation` later).
    public static func feedContinuation(_ v: JSONValue) -> String? {
        let list = JSONWalk.firstDeep(v, "sectionListContinuation") ?? JSONWalk.firstDeep(v, "sectionListRenderer")
        return list?.at("continuations", 0, "nextContinuationData", "continuation")?.stringValue
    }

    /// Opaque `"<visitor>|<token>"`.
    public static func homeContinuation(_ v: JSONValue, visitor: String?) -> String? {
        feedContinuation(v).map { "\(visitor ?? "")|\($0)" }
    }

    // MARK: Account / session

    /// `account/account_menu` → "Name (@handle)" / name / handle / "your Google account"; nil = signed out.
    public static func accountLabel(_ v: JSONValue) -> String? {
        guard let h = JSONWalk.firstDeep(v, "activeAccountHeaderRenderer") else { return nil }
        let name = JSONWalk.text(h["accountName"])
        let handle = JSONWalk.text(h["channelHandle"])
        switch (name.isEmpty, handle.isEmpty) {
        case (false, false): return "\(name) (\(handle))"
        case (false, true): return name
        case (true, false): return handle
        case (true, true): return "your Google account"
        }
    }

    /// `account/account_menu` header (ytmusicapi `get_account_info`): `accountName.runs[0].text`,
    /// `channelHandle.runs[0].text`, `accountPhoto.thumbnails[0].url`. nil = signed out.
    public static func accountInfo(_ v: JSONValue) -> AccountInfo? {
        guard let h = JSONWalk.firstDeep(v, "activeAccountHeaderRenderer") else { return nil }
        let thumbs = h.at("accountPhoto", "thumbnails")?.arrayValue ?? []
        let photo = thumbs.last?["url"]?.stringValue
        let name = JSONWalk.text(h["accountName"])
        let handle = JSONWalk.text(h["channelHandle"])
        return AccountInfo(name: name.isEmpty ? nil : name, handle: handle.isEmpty ? nil : handle, photo: photo)
    }

    /// `responseContext.serviceTrackingParams[*].params[*]` `logged_in`: "1" = signed in. nil when absent.
    public static func loggedIn(_ v: JSONValue) -> Bool? {
        guard let services = v.at("responseContext", "serviceTrackingParams")?.arrayValue else { return nil }
        for s in services {
            for p in s["params"]?.arrayValue ?? [] where p["key"]?.stringValue == "logged_in" {
                guard let value = p["value"]?.stringValue else { return nil }
                return value == "1"
            }
        }
        return nil
    }

    /// `/player` metadata (spec-server 2.9 song info).
    public static func songInfo(_ v: JSONValue, videoId: String) -> Track? {
        guard let d = v["videoDetails"], let title = d["title"]?.stringValue else { return nil }
        var author = d["author"]?.stringValue ?? ""
        while author.hasSuffix(" - Topic") { author.removeLast(" - Topic".count) }
        return Track(videoId: videoId, title: title, artist: author, album: nil,
                     duration: d["lengthSeconds"]?.stringValue.flatMap { Int($0) },
                     thumbnail: JSONWalk.lastThumbnail(d["thumbnail"]))
    }
}

public struct AccountInfo: Equatable, Sendable {
    public var name: String?
    public var handle: String?
    public var photo: String?
    public init(name: String?, handle: String?, photo: String?) { self.name = name; self.handle = handle; self.photo = photo }
}
