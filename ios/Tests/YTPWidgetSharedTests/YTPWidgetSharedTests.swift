import Foundation
import Testing
@testable import YTPWidgetShared

@Suite("YTPWidgetShared")
struct YTPWidgetSharedTests {
    @Test func appGroupDerivationForMainAppAndExtension() {
        #expect(WidgetSharedStore.mainAppBundleIdentifier(from: "com.ytp.music", isExtension: false) == "com.ytp.music")
        #expect(WidgetSharedStore.mainAppBundleIdentifier(from: "com.ytp.music.YTPWidgets", isExtension: true) == "com.ytp.music")
        #expect(WidgetSharedStore.mainAppBundleIdentifier(from: "com.krava.custom.YTPWidgets", isExtension: true) == "com.krava.custom")
        #expect(
            WidgetSharedStore.candidateAppGroupIDs(bundleID: "com.krava.custom.YTPWidgets", isExtension: true)
            == ["group.com.krava.custom", "group.com.ytp.music"]
        )
        #expect(
            WidgetSharedStore.candidateAppGroupIDs(bundleID: "com.ytp.music", isExtension: false)
            == ["group.com.ytp.music"]
        )
    }

    @Test func widgetSharedStoreRoundTrip() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ytp-widget-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let state = WidgetNowPlayingState(
            title: "Oblivion",
            artist: "Grimes",
            album: "Visions",
            videoId: "JtH68PJIQLE",
            isPlaying: true,
            hasQueue: true,
            queueIndex: 1,
            queueCount: 12,
            sourceLabel: "Local",
            durationSeconds: 251,
            updatedAt: 1_765_000_000,
            artworkVersion: 3,
            hasArtwork: true
        )
        #expect(WidgetSharedStore.saveState(state, to: dir))
        #expect(WidgetSharedStore.loadState(from: dir) == state)

        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02])
        #expect(WidgetSharedStore.saveArtworkData(fakeJPEG, to: dir))
        #expect(WidgetSharedStore.loadArtworkData(from: dir) == fakeJPEG)

        #expect(WidgetSharedStore.saveArtworkData(nil, to: dir))
        #expect(WidgetSharedStore.loadArtworkData(from: dir) == nil)
    }

    @Test func voiceSearchParserSongByArtist() {
        let q1 = VoiceSearchParser.parse("Oblivion by Grimes")
        #expect(q1.titleHint == "Oblivion")
        #expect(q1.artistHint == "Grimes")
        #expect(q1.searchQuery == "Oblivion Grimes")
        #expect(!q1.artistOnly)

        let q2 = VoiceSearchParser.parse("Play Oblivion by Grimes on YTP Music")
        #expect(q2.titleHint == "Oblivion")
        #expect(q2.artistHint == "Grimes")
        #expect(q2.searchQuery == "Oblivion Grimes")
        #expect(!q2.artistOnly)

        // Title containing "By" should split on the last " by ".
        let q3 = VoiceSearchParser.parse("Stand By Me by Ben E. King")
        #expect(q3.titleHint == "Stand By Me")
        #expect(q3.artistHint == "Ben E. King")
        #expect(!q3.artistOnly)
    }

    @Test func voiceSearchParserArtistOnlyAndDashFormats() {
        let artistOnly = VoiceSearchParser.parse("Play songs by Daft Punk in YTP Music")
        #expect(artistOnly.artistOnly)
        #expect(artistOnly.artistHint == "Daft Punk")
        #expect(artistOnly.titleHint == nil)
        #expect(artistOnly.searchQuery == "Daft Punk")

        let dash = VoiceSearchParser.parse("Grimes - Oblivion")
        #expect(dash.titleHint == "Oblivion")
        #expect(dash.artistHint == "Grimes")
        #expect(!dash.artistOnly)

        let explicit = VoiceSearchParser.parse("Oblivion", explicitArtist: "Grimes")
        #expect(explicit.titleHint == "Oblivion")
        #expect(explicit.artistHint == "Grimes")
        #expect(explicit.searchQuery == "Oblivion Grimes")
    }

    @Test func voiceSearchRankingPrefersExactSongAndArtist() {
        let parsed = VoiceSearchParser.parse("Oblivion by Grimes")
        let candidates = [
            VoiceSearchCandidate(id: "other1", title: "Oblivion", artist: "M83"),
            VoiceSearchCandidate(id: "other2", title: "Genesis", artist: "Grimes"),
            VoiceSearchCandidate(id: "match", title: "Oblivion (Official Video)", artist: "Grimes"),
            VoiceSearchCandidate(id: "cover", title: "Oblivion Acoustic Cover", artist: "Random Cover Band"),
        ]
        let ranked = VoiceSearchParser.rankCandidates(candidates, for: parsed)
        #expect(ranked.first?.id == "match")
    }

    @Test func voiceSearchRankingTieBreaksToLibraryTrack() {
        let parsed = VoiceSearchParser.parse("Oblivion by Grimes")
        let candidates = [
            VoiceSearchCandidate(id: "yt", title: "Oblivion", artist: "Grimes", inLibrary: false),
            VoiceSearchCandidate(id: "lib", title: "Oblivion", artist: "Grimes", inLibrary: true),
        ]
        let ranked = VoiceSearchParser.rankCandidates(candidates, for: parsed)
        #expect(ranked.first?.id == "lib")
    }
}
