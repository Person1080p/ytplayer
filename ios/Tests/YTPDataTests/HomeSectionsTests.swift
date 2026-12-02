import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite struct HomeSectionsTests {
    private func song(_ id: String) -> HomeItem { HomeItem(kind: .song, title: "Song \(id)", videoId: id) }
    private func shelf(_ title: String, _ ids: [String] = ["a"], rows: Int? = nil) -> Shelf {
        Shelf(title: title, items: ids.map(song), rows: rows)
    }

    @Test func fixedOrderWhateverArrivesFirst() {
        var a = HomeSections()
        a.setFolder(shelf("From your music folder"))
        a.setFeed([shelf("Song mixes", rows: 4), shelf("Quick picks")])
        a.setPersonal([shelf("Because you played X")])

        var b = HomeSections()
        b.setPersonal([shelf("Because you played X")])
        b.setFeed([shelf("Song mixes", rows: 4), shelf("Quick picks")])
        b.setFolder(shelf("From your music folder"))

        let expected = ["personal:Because you played X", "folder", "feed:Song mixes", "feed:Quick picks"]
        #expect(a.all.map(\.id) == expected)
        #expect(b.all.map(\.id) == expected)
        #expect(a == b)
    }

    @Test func idsAreUniqueAcrossSources() {
        var s = HomeSections()
        s.setPersonal([shelf("Mixed for you"), shelf("Mixed for you")])
        s.setFolder(shelf("Mixed for you"))
        s.setFeed([shelf("Mixed for you"), shelf("Mixed for you")])
        let ids = s.all.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(ids == ["personal:Mixed for you", "personal:Mixed for you#2", "folder", "feed:Mixed for you", "feed:Mixed for you#2"])
    }

    @Test func appendsNeverReorderOrRename() {
        var s = HomeSections()
        s.setPersonal([shelf("Because you played X")])
        s.setFeed([shelf("Quick picks"), shelf("Albums for you")])
        let before = s.all.map(\.id)
        s.appendFeed([shelf("Quick picks"), shelf("Live")]) // a page repeating a title gets a new, unique id
        let after = s.all.map(\.id)
        #expect(Array(after.prefix(before.count)) == before)
        #expect(after.suffix(2) == ["feed:Quick picks#2", "feed:Live"])
        s.appendFeed([Shelf(title: "Empty", items: [HomeItem(kind: .song, title: "  ")])])
        #expect(s.all.map(\.id) == after) // nothing drawable: nothing appended
    }

    @Test func refreshWithTheSameShelvesKeepsIds() {
        var s = HomeSections()
        s.setPersonal([shelf("Because you played X")])
        s.setFolder(shelf("From your music folder", ["f1"]))
        s.setFeed([shelf("Quick picks"), shelf("Song mixes")])
        let ids = s.all.map(\.id)
        s.setFeed([shelf("Quick picks", ["b"]), shelf("Song mixes", ["c"])])
        s.setFolder(shelf("From your music folder", ["f2"]))
        s.setPersonal([shelf("Because you played X", ["z"])])
        #expect(s.all.map(\.id) == ids)
        #expect(s.folder?.shelf.items.first?.videoId == "f2")
    }

    @Test func emptyShelvesAreDropped() {
        var s = HomeSections()
        s.setFolder(Shelf(title: "From your music folder", items: []))
        s.setFeed([Shelf(title: "A", items: [HomeItem(kind: .song, title: "")]), shelf("B")])
        #expect(s.folder == nil)
        #expect(s.all.map(\.id) == ["feed:B"])
    }

    @Test func feedFolderShelfIsNotDrawnTwice() {
        var s = HomeSections()
        s.setFolder(shelf(HomeSections.folderTitle, ["f1"]))
        s.setFeed([shelf("Recently played"), shelf(HomeSections.folderTitle, ["f2"])])
        #expect(s.all.map(\.id) == ["folder", "feed:Recently played"])
    }

    @Test func itemIdsAreStableAndUnique() {
        let items = [
            song("v1"), song("v2"), song("v1"),
            HomeItem(kind: .album, title: "Album", browseId: "MPREb1"),
            HomeItem(kind: .playlist, title: "Mix", playlistId: "RD1", browseId: "VLRD1"),
            HomeItem(kind: .artist, title: "Someone"),
        ]
        #expect(items.stableIDs == ["song:v1", "song:v2", "song:v1#2", "album:MPREb1", "playlist:RD1", "artist:t:Someone"])
        #expect(items.stableIDs == items.stableIDs)
    }

    @Test func pagingTriggersOnlyNearTheEnd() {
        let screen = 800.0, content = 5000.0
        #expect(HomePaging.triggerDistance == 0.6)
        func near(_ offset: Double, insets: Double = 0, content: Double = content, container: Double = screen) -> Bool {
            HomePaging.isNearBottom(offset: offset, container: container, content: content, insets: insets)
        }
        #expect(near(0) == false)                                   // top of a long feed
        #expect(near(content - screen) == true)                     // fully scrolled down
        #expect(near(content - screen - 0.7 * screen) == false)     // 0.7 screens left
        #expect(near(content - screen - 0.5 * screen) == true)      // 0.5 screens left
        #expect(near(0, content: 300) == true)                      // content shorter than the screen
        #expect(near(0, content: 300, container: 0) == false)       // no geometry yet
        // Top inset: at the top the offset is -insets.top, which changes nothing about the bottom.
        #expect(near(-59, content: 300) == true)
        #expect(near(-59) == false)
    }

    @Test func pagingAccountsForTheBottomInset() {
        // Tab bar + mini-player clearance (here 150 pt) cover the bottom of the scroll view: fully scrolled down, the
        // offset is content + insets - container, and the visible bottom is exactly the end of the content.
        let screen = 800.0, content = 5000.0, insets = 150.0
        let maxOffset = content + insets - screen
        #expect(HomePaging.isNearBottom(offset: maxOffset, container: screen, content: content, insets: insets))
        // 0.65 screens of content still hidden below the clearance: not yet (it would be if the inset were ignored).
        let offset = maxOffset - 0.65 * screen
        #expect(HomePaging.isNearBottom(offset: offset, container: screen, content: content, insets: insets) == false)
        #expect(HomePaging.isNearBottom(offset: offset, container: screen, content: content, insets: 0))
        #expect(HomePaging.isNearBottom(offset: maxOffset - 0.5 * screen, container: screen, content: content, insets: insets))
    }

    @Test func pagingStateGuards() {
        func can(token: Bool = true, loading: Bool = false, more: Bool = false, failed: Bool = false) -> Bool {
            HomePaging.canLoadMore(hasContinuation: token, loading: loading, loadingMore: more, moreFailed: failed)
        }
        #expect(can())
        #expect(can(token: false) == false)   // end of feed
        #expect(can(loading: true) == false)  // first page / refresh in flight
        #expect(can(more: true) == false)     // a page is in flight (single flight)
        #expect(can(failed: true) == false)   // waits for the retry row
    }

    @Test func nextTokenEndsOnEmptyOrRepeatedPages() {
        #expect(HomePaging.next(after: "v|a", shelves: 3, continuation: "v|b") == "v|b")
        #expect(HomePaging.next(after: "v|a", shelves: 3, continuation: nil) == nil)
        #expect(HomePaging.next(after: "v|a", shelves: 0, continuation: "v|b") == nil)   // empty page ends the feed
        #expect(HomePaging.next(after: "v|a", shelves: 3, continuation: "v|a") == nil)   // same token: no loop
        #expect(HomePaging.next(after: "v|a", shelves: 3, continuation: "") == nil)
    }

    @Test func footerEndsOnlyWhenTheFeedIsReallyDone() {
        func f(loaded: Bool = true, loading: Bool = false, more: Bool = false, failedMore: Bool = false,
               token: Bool = false, feed: Bool = true, failed: Bool = false) -> HomeFooter {
            HomeFooter.state(loadedOnce: loaded, loading: loading, loadingMore: more, moreFailed: failedMore,
                             hasContinuation: token, hasFeed: feed, failed: failed)
        }
        #expect(f() == .end)
        #expect(f(token: true) == .none)          // more pages to come
        #expect(f(loaded: false) == .none)
        #expect(f(loading: true) == .none)        // refreshing: not "caught up" yet
        #expect(f(more: true) == .loadingMore)
        #expect(f(failedMore: true) == .retry)    // failure shows the retry row, never the end
        #expect(f(feed: false) == .none)
        #expect(f(failed: true) == .none)
        // Once loading flips to false the state resolves: never stuck on a spinner-only state.
        #expect(f(loading: true) == .none && f(loading: false) == .end)
    }
}
