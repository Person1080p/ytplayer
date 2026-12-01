import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite struct MatchingTests {
    @Test func normalizes() {
        #expect(Matching.normalize("Blinding Lights (Official Video)") == "blinding lights")
        #expect(Matching.normalize("Song Name feat. Someone") == "song name")
        #expect(Matching.normalize("Hey Jude - Remastered 2015") == "hey jude")
        #expect(Matching.normalize("Radio Song - Radio Edit") == "radio song")
        #expect(Matching.normalize("Artist - Topic") == "artist")
        #expect(Matching.normalize("Simon & Garfunkel") == "simon and garfunkel")
        #expect(Matching.normalize("Beyoncé – Halo [HD]") == "beyoncé halo")
        #expect(Matching.primaryArtist("Daft Punk, Pharrell Williams") == "daft punk")
        #expect(Matching.primaryArtist("Hall & Oates") == "hall")
        #expect(Matching.primaryArtist("Eric Prydz x Deadmau5") == "eric prydz")
        #expect(Matching.primaryArtist("AC/DC") == "ac")
    }

    @Test func nonLatinText() {
        #expect(Matching.normalize("夜に駆ける (Official Video)") == "夜に駆ける")
        #expect(Matching.normalize("Привет, мир!") == "привет мир")
        #expect(Matching.similarity("夜に駆ける", "夜に駆ける") == 1)
    }

    @Test func similarityUsesUTF16Length() {
        // 😀 is one scalar but two UTF-16 units: short=2, long=4 -> 0.7 + 0.25 * 2/4
        #expect(abs(Matching.similarity("😀", "😀😀") - 0.825) < 1e-9)
        #expect(Matching.similarity("", "a") == 0)
        #expect(abs(Matching.similarity("a b", "b c") - 1.0 / 3.0) < 1e-9)
    }

    @Test func scores() {
        #expect(Matching.score(wantTitle: "Get Lucky", wantArtist: "Daft Punk", wantDuration: 248, candTitle: "Get Lucky (feat. Pharrell Williams)", candArtist: "Daft Punk, Pharrell Williams", candDuration: 249) > 0.9)
        #expect(Matching.score(wantTitle: "Get Lucky", wantArtist: "Daft Punk", wantDuration: 248, candTitle: "Lose Yourself", candArtist: "Eminem", candDuration: 320) < 0.3)
    }

    @Test func ranksCloserDurationFirst() {
        let exact = Matching.scoreUnclamped(wantTitle: "A Forest", wantArtist: "The Cure", wantDuration: 355, candTitle: "A Forest", candArtist: "The Cure", candDuration: 355)
        let near = Matching.scoreUnclamped(wantTitle: "A Forest", wantArtist: "The Cure", wantDuration: 355, candTitle: "A Forest", candArtist: "The Cure", candDuration: 361)
        #expect(exact > near && near > 0.95)
    }

    @Test func spotsLiveRecordings() {
        #expect(Matching.looksLive(title: "A Forest (Live)", album: nil))
        #expect(Matching.looksLive(title: "A Forest", album: "Bestival Live 2011"))
        #expect(Matching.looksLive(title: "A Forest", album: "2008.12.13 West Hollywood, CA"))
        #expect(Matching.looksLive(title: "A Forest", album: "The 1985 European Tour"))
        #expect(!Matching.looksLive(title: "A Forest", album: "Seventeen Seconds"))
        #expect(!Matching.looksLive(title: "Alive", album: "Alive & Well"))
    }

    @Test func rankPenalisesLiveAndPrefersAlbum() {
        let want = Matching.Want(title: "A Forest", artist: "The Cure", album: "Seventeen Seconds", duration: 355)
        let studio = Matching.rank(want: want, cand: .init(title: "A Forest", artist: "The Cure", album: "Seventeen Seconds", duration: 355))
        let live = Matching.rank(want: want, cand: .init(title: "A Forest (Live)", artist: "The Cure", album: "Show", duration: 355))
        #expect(studio.order > live.order)
        #expect(studio.score <= 1)
    }

    @Test func idsGolden() {
        #expect(Matching.songId(artist: "Daft Punk", title: "Get Lucky") == "song_2c5f4bf6fcacf1f9")
        #expect(Matching.localId(artist: "Daft Punk", title: "Get Lucky") == "local_31211cc21f2e3bb4")
        #expect(MediaID.isSongId(Matching.songId(artist: "x", title: "y")))
        #expect(MediaID.isLocalId(Matching.localId(artist: "x", title: "y")))
        #expect(Matching.nameKey(artist: "Daft Punk, Pharrell", title: "Get Lucky (Official Video)") == "daft punk|get lucky")
    }

    @Test func fromPath() {
        #expect(Matching.fromPath("Artist/Album (2001)/01 - Title.mp3") == .init(title: "Title", artist: "Artist", album: "Album"))
        #expect(Matching.fromPath("Daft Punk - Get Lucky.flac") == .init(title: "Get Lucky", artist: "Daft Punk", album: nil))
        #expect(Matching.fromPath("50 Cent - In Da Club.mp3").artist == "50 Cent")
        #expect(Matching.fromPath("Band/Record/CD 1/07 Song_Name.m4a") == .init(title: "Song Name", artist: "Band", album: "Record"))
        #expect(Matching.cleanAlbum("2001 - Discovery") == "Discovery")
        #expect(Matching.cleanAlbum("[2004]") == "[2004]")
    }

    @Test func folderCandidatePrefilter() {
        func row(_ t: String) -> FolderFileRow { FolderFileRow(path: t + ".mp3", id: Matching.localId(artist: "A", title: t), title: t, artist: "A", normTitle: Matching.normalize(t), normArtist: "a") }
        let rows = [row("Get Lucky"), row("Get Lucky (Live)"), row("Other"), row("Ab")]
        let c = Matching.folderCandidates(rows, for: .init(title: "Get Lucky", artist: "A"))
        #expect(c.map(\.row.title).contains("Get Lucky"))
        #expect(!c.map(\.row.title).contains("Other"))
        #expect(Matching.folderCandidates(rows, for: .init(title: "", artist: "A")).isEmpty)
    }

    @Test func missingErrorPhrases() {
        #expect(MissingAudioRepository.videoGone("ERROR: [youtube] abc: Video unavailable. This video has been removed by the uploader"))
        #expect(MissingAudioRepository.videoGone("ERROR: [youtube] abc: Private video. Sign in if you've been granted access"))
        #expect(!MissingAudioRepository.videoGone("HTTP Error 429: Too Many Requests"))
        #expect(!MissingAudioRepository.videoGone("timed out"))
        #expect(!MissingAudioRepository.videoGone("ERROR: [youtube] abc: Video unavailable. This content isn't available, try again later."))
        #expect(!MissingAudioRepository.videoGone("ERROR: [youtube] abc: Sign in to confirm you're not a bot."))
    }
}
