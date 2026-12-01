import Foundation
import Testing
@testable import YTPCore

@Suite struct DigestTests {
    @Test func sha1MatchesSAPISIDHashVector() {
        #expect(Digest.sha1Hex("1700000000 FAKESAPISID https://music.youtube.com") == "97a906f02d5c2584de0ad180632e8ecfda911172")
        #expect(Digest.sha1Hex("abc") == "a9993e364706816aba3e25717850c26c9cd0d89d")
    }

    @Test func md5MatchesLastFmVector() {
        #expect(Digest.md5Hex("api_keyabcartistCheremethodtrack.loveskxyztrackBelieveshh") == "64f04c6aec23b2eea80b7e2ced2aee4c")
        #expect(Digest.md5Hex("") == "d41d8cd98f00b204e9800998ecf8427e")
    }

    @Test func sha256() {
        #expect(Digest.sha256Hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(Digest.sha256Hex("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    @Test func fnv() {
        #expect(Digest.hex16(Digest.fnv1a64("")) == "cbf29ce484222325")
        #expect(Digest.hex16(Digest.fnv1a64("a")) == "af63dc4c8601ec8c")
    }
}

@Suite struct MediaIDTests {
    @Test func predicates() {
        #expect(MediaID.isYouTubeId("dQw4w9WgXcQ"))
        #expect(!MediaID.isYouTubeId("dQw4w9WgXc"))
        #expect(MediaID.isPlexId("plex_12345"))
        #expect(!MediaID.isPlexId("plex_"))
        #expect(MediaID.isJellyfinId("jf_" + String(repeating: "a", count: 32)))
        #expect(MediaID.isSongId("song_0123456789abcdef"))
        #expect(MediaID.isLocalId("local_0123456789abcdef"))
        #expect(MediaID.isDeferredId("local_0123456789abcdef"))
        #expect(MediaID.isSpotifyId("spotify_" + String(repeating: "A", count: 22)))
        #expect(MediaID.libraryItem("plex_7")?.itemId == "7")
    }
}

@Suite struct FormatTests {
    @Test func times() {
        #expect(Format.time(nil as Double?) == "–:––")
        #expect(Format.time(225.9) == "3:45")
        #expect(Format.time(3723) == "1:02:03")
    }
}

@Suite struct ModelTests {
    @Test func queueDecodesServerJSONWithoutNativeFields() throws {
        let json = #"{"items":[{"uid":"abcdef012345","track":{"videoId":"dQw4w9WgXcQ","title":"T","artist":"A"},"auto":false}],"index":0,"autoplay":true,"version":3,"profile":"fresh"}"#
        let q = try JSONDecoder().decode(Queue.self, from: Data(json.utf8))
        #expect(q.items.count == 1)
        #expect(q.profile == .fresh)
        #expect(q.repeatMode == .off)
        #expect(q.remaining == 0)
    }

    @Test func youtubeMatchSelfKind() throws {
        let m = try JSONDecoder().decode(YoutubeMatch.self, from: Data(#"{"kind":"self","missing":false}"#.utf8))
        #expect(m.kind == .selfVideo)
    }

    @Test func jsonValueRoundTripAndSortedKeys() throws {
        let v = try JSONValue.parse(Data(#"{"b":1,"a":[true,null,"x"]}"#.utf8))
        #expect(v.sortedEntries.map(\.key) == ["a", "b"])
        #expect(v.at("a", 2)?.stringValue == "x")
        #expect(try JSONValue.parse(v.encoded()) == v)
    }

    @Test func seededRandomIsDeterministic() {
        let a = SeededRandom(seed: 42), b = SeededRandom(seed: 42)
        #expect(a.queueUID() == b.queueUID())
        #expect(a.queueUID().count == 12)
    }
}

@Suite struct BroadcasterTests {
    @Test func deliversToSubscribers() async {
        let b = ChangeBroadcaster()
        let stream = b.changes()
        b.publish(.liked)
        var it = stream.makeAsyncIterator()
        #expect(await it.next() == .liked)
    }
}
