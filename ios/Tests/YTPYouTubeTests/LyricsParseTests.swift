import Foundation
import Testing
import YTPCore
@testable import YTPYouTube

@Suite("YouTube Music lyrics parsing")
struct LyricsParseTests {
    @Test func tabBrowseId() throws {
        let next = try fixture("ytm-next-lyrics.json")
        #expect(YouTubeMusicClient.lyricsBrowseId(next) == "MPLYt_abcdef")
        #expect(YouTubeMusicClient.lyricsBrowseId(["contents": ["browseId": "VLxyz"]]) == nil)
    }

    @Test func browsePage() throws {
        let l = YouTubeMusicClient.parseLyricsPage(try fixture("ytm-browse-lyrics.json"))
        #expect(l?.text == "We're no strangers to love\nYou know the rules")
        #expect(l?.source == "Source: LyricFind")
        #expect(YouTubeMusicClient.parseLyricsPage(["contents": [:]]) == nil)
    }
}
