import Foundation
import Testing
import YTPCore
@testable import YTPYouTube

private func nav(_ pageType: String, _ id: String) -> JSONValue {
    ["browseEndpoint": ["browseId": .string(id),
                        "browseEndpointContextSupportedConfigs": ["browseEndpointContextMusicConfig": ["pageType": .string(pageType)]]]]
}

private func runNav(_ pageType: String) -> JSONValue {
    ["browseEndpoint": ["browseEndpointContextSupportedConfigs": ["browseEndpointContextMusicConfig": ["pageType": .string(pageType)]]]]
}

private func row(_ title: String, _ sub: String, _ nav: JSONValue, _ vid: String?) -> JSONValue {
    var r: [String: JSONValue] = [
        "flexColumns": [
            ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [["text": .string(title)]]]]],
            ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [["text": .string(sub)]]]]],
        ],
        "navigationEndpoint": nav,
    ]
    if let vid { r["playlistItemData"] = ["videoId": .string(vid)] }
    return ["itemSectionRenderer": ["contents": [["musicResponsiveListItemRenderer": .object(r)]]]]
}

@Suite struct ParserTests {
    @Test func searchRowsByKind() {
        let v: JSONValue = ["contents": [
            ["musicCardShelfRenderer": ["title": ["runs": [["text": "Band", "navigationEndpoint": nav("MUSIC_PAGE_TYPE_ARTIST", "UC1")]]],
                                        "subtitle": ["runs": [["text": "Artist • 1M monthly audience"]]]]],
            row("Record", "Album • Band • 1997", nav("MUSIC_PAGE_TYPE_ALBUM", "MPRE1"), nil),
            row("Other", "Artist • 5K subscribers", nav("MUSIC_PAGE_TYPE_ARTIST", "UC2"), nil),
            row("Band", "Artist • 1M monthly audience", nav("MUSIC_PAGE_TYPE_ARTIST", "UC1"), nil),
            row("Fan", "Profile • @fan", nav("MUSIC_PAGE_TYPE_USER_CHANNEL", "UC3"), nil),
            row("Hit", "Song • Band", [:], "v1"),
            row("Hit (Live)", "Video • Band • 1M views", [:], "v2"),
            row("Talk", "Episode • Pod", [:], "v3"),
            row("Mix", "Playlist • Someone", nav("MUSIC_PAGE_TYPE_PLAYLIST", "VLPL1"), nil),
        ]]
        let s = InnerTubeParsers.parseSearch(v)
        #expect(s.top?.kind == .artist)
        #expect(s.top?.browseId == "UC1")
        #expect(s.top?.subtitle == "1M monthly audience")
        #expect(s.artists.map(\.title) == ["Other"])
        #expect(s.artists.first?.subtitle == "5K subscribers")
        #expect(s.albums.first?.browseId == "MPRE1")
        #expect(s.songs.map(\.videoId) == ["v1"])
        #expect(s.videos.first?.videoId == "v2")
        #expect(s.playlists.first?.playlistId == "PL1")
    }

    @Test func parsesPanel() {
        let v: JSONValue = ["contents": [["playlistPanelVideoRenderer": [
            "videoId": "abc",
            "title": ["runs": [["text": "Song"]]],
            "lengthText": ["runs": [["text": "3:10"]]],
            "longBylineText": ["runs": [
                ["text": "Artist", "navigationEndpoint": runNav("MUSIC_PAGE_TYPE_ARTIST")],
                ["text": " • "],
                ["text": "Album", "navigationEndpoint": runNav("MUSIC_PAGE_TYPE_ALBUM")],
                ["text": " • "],
                ["text": "2020"],
            ]],
            "thumbnail": ["thumbnails": [["url": "a"], ["url": "b"]]],
        ]]]]
        let t = InnerTubeParsers.parsePanelItems(v)
        #expect(t.count == 1)
        #expect(t.first?.artist == "Artist")
        #expect(t.first?.album == "Album")
        #expect(t.first?.duration == 190)
        #expect(t.first?.thumbnail == "b")
    }

    @Test func splitBylineRules() {
        let runs: [JSONValue] = [["text": "Song"], ["text": " • "], ["text": "Some Artist"], ["text": " • "],
                                 ["text": "1.2M views"], ["text": " • "], ["text": "1999"], ["text": "4:05"]]
        let b = RowParsers.splitByline(runs)
        #expect(b.artists == ["Some Artist"])
        #expect(b.duration == 245)
        #expect(b.album == nil)
        let b2 = RowParsers.splitByline([["text": "A", "navigationEndpoint": runNav("MUSIC_PAGE_TYPE_ARTIST")], ["text": " & "],
                                         ["text": "B", "navigationEndpoint": runNav("MUSIC_PAGE_TYPE_USER_CHANNEL")], ["text": "10K plays"]])
        #expect(b2.artists == ["A", "B"])
    }

    @Test func twoRowKinds() {
        let song = RowParsers.parseTwoRow(["title": ["runs": [["text": "T"]]], "subtitle": ["runs": [["text": "Art"]]],
                                           "navigationEndpoint": ["watchEndpoint": ["videoId": "vvvvvvvvvvv", "playlistId": "RDx"]]])
        #expect(song?.kind == .song)
        #expect(song?.track?.artist == "Art")
        #expect(song?.playlistId == "RDx")
        let mix = RowParsers.parseTwoRow(["title": ["runs": [["text": "M"]]], "navigationEndpoint": ["watchEndpoint": ["playlistId": "RDy"]]])
        #expect(mix?.kind == .playlist)
        let wp = RowParsers.parseTwoRow(["title": ["runs": [["text": "W"]]], "navigationEndpoint": ["watchPlaylistEndpoint": ["playlistId": "PLw"]]])
        #expect(wp?.kind == .playlist && wp?.playlistId == "PLw")
        let album = RowParsers.parseTwoRow(["title": ["runs": [["text": "A"]]], "navigationEndpoint": nav("MUSIC_PAGE_TYPE_AUDIOBOOK", "MPREa")])
        #expect(album?.kind == .album && album?.browseId == "MPREa" && album?.playlistId == nil)
        let artist = RowParsers.parseTwoRow(["title": ["runs": [["text": "R"]]], "navigationEndpoint": nav("MUSIC_PAGE_TYPE_USER_CHANNEL", "UCx")])
        #expect(artist?.kind == .artist)
        let pl = RowParsers.parseTwoRow(["title": ["runs": [["text": "P"]]], "navigationEndpoint": nav("MUSIC_PAGE_TYPE_PLAYLIST", "VLPLz")])
        #expect(pl?.kind == .playlist && pl?.playlistId == "PLz" && pl?.browseId == "VLPLz")
        #expect(RowParsers.parseTwoRow(["title": ["runs": [["text": "x"]]]]) == nil)
    }

    @Test func sortedKeyOrder() {
        // The same renderer under sibling keys "b" and "a": "a" (sorted first) wins, like the Rust BTreeMap walk.
        let v: JSONValue = ["b": ["playlistPanelVideoRenderer": ["videoId": "second"]],
                            "a": ["playlistPanelVideoRenderer": ["videoId": "first"]]]
        #expect(InnerTubeParsers.parsePanelItems(v).map(\.videoId) == ["first", "second"])
        #expect(JSONWalk.firstDeep(v, "videoId")?.stringValue == "first")
        // An object's own key beats a deeper one.
        let w: JSONValue = ["a": ["k": 1], "k": 2]
        #expect(JSONWalk.firstDeep(w, "k")?.intValue == 2)
        // A matched subtree isn't searched again for the same key.
        let x: JSONValue = ["k": ["k": 1]]
        #expect(JSONWalk.findAll(x, "k").count == 1)
    }

    @Test func helpers() {
        #expect(InnerTubeParsers.parseDuration("3:45") == 225)
        #expect(InnerTubeParsers.parseDuration("1:02:03") == 3723)
        #expect(InnerTubeParsers.parseDuration(" 0:07 ") == 7)
        #expect(InnerTubeParsers.parseDuration("") == nil)
        #expect(InnerTubeParsers.parseDuration("3:4a") == nil)
        #expect(InnerTubeParsers.parseDuration("1 hour") == nil)
        #expect(InnerTubeParsers.upscaleThumb("https://lh3.googleusercontent.com/abc=w60-h60-l90-rj") == "https://lh3.googleusercontent.com/abc=w544-h544-l90-rj")
        #expect(InnerTubeParsers.upscaleThumb("https://yt3.ggpht.com/x=w120-h120") == "https://yt3.ggpht.com/x=w544-h544-l90-rj")
        #expect(InnerTubeParsers.upscaleThumb("https://i.ytimg.com/vi/x/hq.jpg") == "https://i.ytimg.com/vi/x/hq.jpg")
        #expect(InnerTubeParsers.playlistBrowseId("PLabc") == "VLPLabc")
        #expect(InnerTubeParsers.playlistBrowseId("MPREb_x") == "MPREb_x")
        #expect(InnerTubeParsers.playlistBrowseId("VLPLabc") == "VLPLabc")
        #expect(InnerTubeParsers.playlistBrowseId("FEmusic_liked") == "FEmusic_liked")
        #expect(JSONWalk.text(["simpleText": "s"]) == "s")
        #expect(JSONWalk.text(["runs": [["text": "a"], ["text": "b"]]]) == "ab")
        #expect(JSONWalk.dedupe([Track(videoId: "a", title: "1", artist: ""), Track(videoId: "a", title: "2", artist: "")]).map(\.title) == ["1"])
    }

    @Test func continuations() {
        // Suggestions shelf token (section list) must not be taken as the playlist's next page.
        let v: JSONValue = ["contents": [
            "sectionListRenderer": ["continuations": [["nextContinuationData": ["continuation": "SUGGESTIONS"]]],
                                    "contents": [["musicPlaylistShelfRenderer": ["contents": [],
                                        "continuations": [["nextContinuationData": ["continuation": "LIST"]]]]]]],
        ]]
        #expect(InnerTubeParsers.listContinuation(v) == "LIST")
        #expect(InnerTubeParsers.feedContinuation(v) == "SUGGESTIONS")
        let item: JSONValue = ["x": ["continuationItemRenderer": ["continuationEndpoint": ["continuationCommand": ["token": "ITEM"]]]]]
        #expect(InnerTubeParsers.listContinuation(item) == "ITEM")
        let none: JSONValue = ["sectionListRenderer": ["continuations": [["nextContinuationData": ["continuation": "S"]]]]]
        #expect(InnerTubeParsers.listContinuation(none) == nil)
        #expect(InnerTubeParsers.findContinuation(["a": ["nextRadioContinuationData": ["continuation": "R"]]]) == "R")
        #expect(InnerTubeParsers.findContinuation(["a": ["continuationCommand": ["token": "C"]]]) == "C")
        #expect(PageParsers.feedContinuation(["sectionListContinuation": ["continuations": [["nextContinuationData": ["continuation": "P2"]]]],
                                              "sectionListRenderer": ["continuations": [["nextContinuationData": ["continuation": "P1"]]]]]) == "P2")
        #expect(PageParsers.homeContinuation(["sectionListRenderer": ["continuations": [["nextContinuationData": ["continuation": "T"]]]]], visitor: nil) == "|T")
    }

    @Test func accountAndSession() {
        let v: JSONValue = ["actions": [["x": ["activeAccountHeaderRenderer": ["accountName": ["runs": [["text": "Ann"]]],
                                                                                "channelHandle": ["runs": [["text": "@ann"]]]]]]]]
        #expect(PageParsers.accountLabel(v) == "Ann (@ann)")
        #expect(PageParsers.accountLabel(["activeAccountHeaderRenderer": [:]]) == "your Google account")
        #expect(PageParsers.accountLabel(["x": 1]) == nil)
        let ctx: JSONValue = ["responseContext": ["serviceTrackingParams": [["params": [["key": "e", "value": "1"]]],
                                                                            ["params": [["key": "logged_in", "value": "0"]]]]]]
        #expect(PageParsers.loggedIn(ctx) == false)
        #expect(PageParsers.loggedIn(["responseContext": [:]]) == nil)
    }

    // MARK: Recorded fixtures (anonymous live responses, 2026-11-30, trimmed)

    @Test func fixtureSearchSongs() throws {
        let t = InnerTubeParsers.parseResponsiveItems(try fixture("search_songs.json"))
        #expect(t.count >= 10)
        #expect(t.allSatisfy { MediaID.isYouTubeId($0.videoId) && !$0.title.isEmpty && !$0.artist.isEmpty })
        #expect(t.contains { $0.artist.contains("Daft Punk") })
        #expect(t.filter { ($0.duration ?? 0) > 60 }.count >= t.count / 2)
        #expect(Set(t.map(\.videoId)).count == t.count)
    }

    @Test func fixtureSearchAll() throws {
        let s = InnerTubeParsers.parseSearch(try fixture("search_all.json"))
        #expect(s.top?.kind == .artist)
        #expect(s.top?.title == "Daft Punk")
        #expect(s.top?.browseId?.hasPrefix("UC") == true)
        #expect(!s.songs.isEmpty)
        #expect(!s.albums.isEmpty || !s.videos.isEmpty)
        #expect(!s.artists.contains { $0.browseId == s.top?.browseId })
        let artists = InnerTubeParsers.parseSearch(try fixture("search_artists.json"))
        #expect(([artists.top].compactMap { $0 } + artists.artists).contains { $0.kind == .artist && $0.title == "Daft Punk" })
        let albums = InnerTubeParsers.parseSearch(try fixture("search_albums.json"))
        #expect(albums.albums.contains { $0.browseId?.hasPrefix("MPRE") == true } || albums.top?.kind == .album)
    }

    @Test func fixtureHome() throws {
        let v = try fixture("home.json")
        let shelves = InnerTubeParsers.parseShelves(v)
        #expect(!shelves.isEmpty)
        #expect(shelves.allSatisfy { !$0.items.isEmpty && !$0.title.isEmpty })
        #expect(PageParsers.homeContinuation(v, visitor: "VIS")?.hasPrefix("VIS|") == true)
        let more = InnerTubeParsers.parseShelves(try fixture("home_more.json"))
        #expect(!more.isEmpty)
    }

    @Test func homeSongMixesIsAListShelf() throws {
        let shelves = InnerTubeParsers.parseShelves(try fixture("home.json"))
        let mixes = try #require(shelves.first { $0.title == "Song mixes" })
        #expect(mixes.items.count == 20 && mixes.rows == 4)
        #expect(mixes.items.allSatisfy { $0.kind == .song && !$0.title.isEmpty && $0.track?.videoId.count == 11 && $0.videoId == $0.track?.videoId })
        #expect(shelves.first { $0.title == "This year in music" }?.rows == nil)
    }

    /// Real anonymous page-3 continuation (browse with `continuation`, `continuationContents.sectionListContinuation`), captured live.
    @Test func fixtureHomeContinuationLive() throws {
        let v = try fixture("home_continuation_live.json")
        let shelves = PageParsers.parseShelves(v)
        #expect(shelves.count >= 2)
        #expect(shelves.allSatisfy { !$0.items.isEmpty && !$0.title.isEmpty })
        #expect(PageParsers.feedContinuation(v)?.isEmpty == false)
        #expect(PageParsers.homeContinuation(v, visitor: "VIS")?.hasPrefix("VIS|") == true)
    }

    @Test func fixtureRadio() throws {
        let v = try fixture("next_radio.json")
        let t = InnerTubeParsers.parsePanelItems(v)
        #expect(t.count >= 20)
        #expect(t.first?.videoId == "FGBhQbmPwH8")
        #expect(t.allSatisfy { !$0.title.isEmpty && MediaID.isYouTubeId($0.videoId) })
        #expect(t.filter { !$0.artist.isEmpty && $0.duration != nil }.count >= t.count - 2)
        #expect(InnerTubeParsers.findContinuation(v) != nil)
    }

    @Test func fixtureArtist() throws {
        let v = try fixture("artist.json")
        let a = try #require(InnerTubeParsers.parseArtist(v, id: "UCx"))
        #expect(a.name == "Daft Punk")
        #expect(!a.topSongs.isEmpty)
        #expect(!a.shelves.isEmpty)
        #expect(a.thumbnail != nil)
        #expect(a.shelves.contains { $0.more?.browseId.hasPrefix("MPAD") == true })
        #expect(a.shelves.allSatisfy { $0.more == nil || $0.more!.browseId.hasPrefix("MPAD") || $0.more!.browseId.hasPrefix("VL") })
        #expect(InnerTubeParsers.parseArtist(try fixture("album.json"), id: "x") == nil)
    }

    @Test func fixtureGridAlbumPlaylist() throws {
        let grid = try fixture("grid.json")
        let items = JSONWalk.findAll(grid, "musicTwoRowItemRenderer").compactMap(RowParsers.parseTwoRow)
        #expect(items.count >= 5)
        #expect(items.allSatisfy { $0.kind == .album })

        let album = try fixture("album.json")
        let h = InnerTubeParsers.headerInfo(album)
        #expect(h.title?.isEmpty == false)
        #expect(h.artist == "Daft Punk")
        #expect(h.thumbnail != nil)
        #expect(InnerTubeParsers.parseResponsiveItems(album).count >= 10)

        let pl = try fixture("playlist.json")
        #expect(InnerTubeParsers.parseResponsiveItems(pl).count == 100)
        #expect(InnerTubeParsers.listContinuation(pl) == nil) // only the suggestions token is on this page
        #expect(InnerTubeParsers.headerInfo(pl).title?.isEmpty == false)

        let paged = try fixture("playlist_paged.json")
        #expect(InnerTubeParsers.parseResponsiveItems(paged).count == 100)
        #expect(InnerTubeParsers.listContinuation(paged) != nil)
        let more = try fixture("playlist_paged_more.json")
        #expect(InnerTubeParsers.parseResponsiveItems(more).count == 100)
        #expect(Set(InnerTubeParsers.parseResponsiveItems(paged).map(\.videoId))
            .isDisjoint(with: InnerTubeParsers.parseResponsiveItems(more).map(\.videoId)))
    }

    @Test func fixturePlayerMetadata() throws {
        let t = try #require(PageParsers.songInfo(try fixture("player_remix.json"), videoId: "FGBhQbmPwH8"))
        #expect(t.title == "One More Time")
        #expect(t.artist == "Daft Punk")
        #expect((t.duration ?? 0) > 200)
    }
}

@Suite struct JSONValueQuirkTests {
    /// Guards the Linux JSONDecoder quirk where 0/1 could decode as Bool (itags, counts).
    @Test func numbersStayNumbers() throws {
        let v = try JSONValue.parse(Data(#"{"a":0,"b":1,"c":true,"d":"1"}"#.utf8))
        #expect(v["a"]?.intValue == 0)
        #expect(v["b"]?.intValue == 1)
        #expect(v["c"]?.boolValue == true)
        #expect(v["d"]?.intValue == 1)
    }
}
