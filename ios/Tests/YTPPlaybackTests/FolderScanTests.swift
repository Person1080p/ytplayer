import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

@Suite struct FolderScanTests {
    @Test func extensionsAndHidden() {
        #expect(FolderScanRules.isAudio("a.MP3"))
        #expect(FolderScanRules.isPlayable("a.flac"))
        #expect(FolderScanRules.isAudio("a.opus") && !FolderScanRules.isPlayable("a.opus"))
        #expect(!FolderScanRules.isAudio("cover.jpg"))
        #expect(!FolderScanRules.isAudio("mp3"))
        #expect(FolderScanRules.isHidden(".DS_Store"))
        #expect(FolderScanRules.isHidden("$RECYCLE.BIN"))
        #expect(FolderScanRules.isHidden("System Volume Information"))
        #expect(!FolderScanRules.isHidden("Music"))
    }

    @Test func coversAndDiscFolders() {
        #expect(FolderScanRules.isCoverFile("Cover.JPG"))
        #expect(FolderScanRules.isCoverFile("albumart_large.png"))
        #expect(FolderScanRules.isCoverFile("folder.webp"))
        #expect(!FolderScanRules.isCoverFile("back.jpg"))
        #expect(!FolderScanRules.isCoverFile("cover.gif"))
        #expect(FolderScanRules.isDiscFolder("CD1"))
        #expect(FolderScanRules.isDiscFolder("Disc 2"))
        #expect(FolderScanRules.isDiscFolder("disk3"))
        #expect(!FolderScanRules.isDiscFolder("CDs"))
        let covers = ["A/Album": "A/Album/cover.jpg"]
        #expect(FolderScanRules.cover(forFileIn: "A/Album", coversByDir: covers) == "A/Album/cover.jpg")
        #expect(FolderScanRules.cover(forFileIn: "A/Album/CD2", coversByDir: covers) == "A/Album/cover.jpg")
        #expect(FolderScanRules.cover(forFileIn: "A/Other", coversByDir: covers) == nil)
    }

    @Test func incrementalPlan() {
        let index = [
            FolderFileRow(path: "A/x.mp3", id: "local_1", title: "x", artist: "A", size: 10, mtime: 100),
            FolderFileRow(path: "A/y.mp3", id: "local_2", title: "y", artist: "A", size: 10, mtime: 100, cover: "embedded"),
            FolderFileRow(path: "A/z.mp3", id: "local_3", title: "z", artist: "A", size: 10, mtime: 100),
            FolderFileRow(path: "B/gone.mp3", id: "local_4", title: "g", artist: "B", size: 10, mtime: 100),
        ]
        let seen = [
            FolderScanRules.SeenFile(path: "A/x.mp3", size: 10, mtime: 100),
            FolderScanRules.SeenFile(path: "A/y.mp3", size: 10, mtime: 100),
            FolderScanRules.SeenFile(path: "A/z.mp3", size: 11, mtime: 100),
            FolderScanRules.SeenFile(path: "C/new.mp3", size: 5, mtime: 7),
        ]
        let p = FolderScanRules.plan(seen: seen, index: index, coversByDir: ["A": "A/cover.jpg"])
        #expect(p.reread == ["A/z.mp3", "C/new.mp3"])
        #expect(p.removed == ["B/gone.mp3"])
        #expect(p.coverUpdates.map(\.path) == ["A/x.mp3"])
        #expect(p.coverUpdates.first?.cover == "A/cover.jpg")
        #expect(p.unchanged == 2)
    }
}
