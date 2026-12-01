import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

/// The 2x length bug (ROUND2 item 1). Fixtures are the header + index (no audio) of real itag-140 files, recorded by
/// `Mp4DurationLiveTests` (YTP_LIVE=1): a 3:33 song and a 68-minute mix.
@Suite struct Mp4HeaderFixTests {
    static func fixture(_ name: String) throws -> [UInt8] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures").appendingPathComponent(name)
        return [UInt8](try Data(contentsOf: url))
    }
    static let songTotal: Int64 = 3_449_447    // dQw4w9WgXcQ itag 140, 213.089 s in the player response
    static let mixTotal: Int64 = 65_921_298    // uzX6Mu-sCfA itag 140, 4073.221 s
    static func song() throws -> [UInt8] { try fixture("dQw4w9WgXcQ.itag140.head.bin") }
    static func mix() throws -> [UInt8] { try fixture("uzX6Mu-sCfA.itag140.head.bin") }

    static func patched(_ head: [UInt8], total: Int64) throws -> (Mp4HeaderFix.Result, [UInt8]) {
        guard case .done(let r) = Mp4HeaderFix.examine(head, total: total) else { throw CancellationError() }
        let out = r.patch.map { [UInt8]($0.apply(to: Data(head), at: 0)) } ?? head
        return (r, out)
    }

    // MARK: what YouTube sends

    @Test func youtubesHeaderClaimsTheLengthTwice() throws {
        let info = try #require(Mp4Inspector.inspect(Data(try Self.song())))
        #expect(info.tree == "ftyp moov(mvhd mvex(trex) trak(tkhd mdia(mdhd hdlr minf(dinf(dref) stbl(stsd stts stsc stco stsz) smhd))) udta(meta)) sidx")
        #expect(info.fragmented)
        #expect(info.moovSamples == 0)
        // The moov holds no samples yet claims the whole length, and there is no mehd: AVFoundation adds the fragments
        // after it, 2x.
        #expect(abs((info.movieDuration ?? 0) - 213.0895) < 0.001)
        #expect(info.trackDuration == info.movieDuration && info.mediaDuration == info.movieDuration)
        #expect(info.fragmentDuration == nil)
        #expect(abs((info.indexDuration ?? 0) - 213.0895) < 0.001)
    }

    @Test func indexOfTheRealFiles() throws {
        let song = try #require(Mp4Index.parse(Data(try Self.song())))
        #expect(song.initLength == 723 && song.indexEnd == 1019)
        #expect(song.segments.count == 22)
        #expect(song.timescale == 44_100 && song.durationUnits == 9_397_248)
        #expect(abs(song.duration - 213.089) < 0.001)
        #expect(song.mediaEnd == Self.songTotal)
        let mix = try #require(Mp4Index.parse(Data(try Self.mix())))
        #expect(mix.segments.count == 408)
        #expect(abs(mix.duration - 4073.221) < 0.001)
        #expect(mix.mediaEnd == Self.mixTotal)
    }

    // MARK: the fix

    @Test func fixZeroesTheMoovAndAddsMehdSameSize() throws {
        let head = try Self.song()
        let (r, fixed) = try Self.patched(head, total: Self.songTotal)
        let patch = try #require(r.patch)
        #expect(patch.offset == 24 && patch.bytes.count == 699)    // exactly the moov
        #expect(fixed.count == head.count)
        #expect(Array(fixed[723...]) == Array(head[723...]))        // the sidx and everything after: untouched
        let info = try #require(Mp4Inspector.inspect(Data(fixed)))
        #expect(info.tree == "ftyp moov(mvhd mvex(mehd trex) trak(tkhd mdia(mdhd hdlr minf(dinf(dref) stbl(stsd stts stsc stco stsz) smhd))) free) sidx")
        #expect(info.movieDuration == 0 && info.trackDuration == 0 && info.mediaDuration == 0)
        #expect(abs((info.fragmentDuration ?? 0) - 213.0895) < 0.0001)
        #expect(abs((r.duration ?? 0) - 213.0895) < 0.0001)
        // mehd in movie units = the sidx sum exactly (both 44.1 kHz here).
        let mehd = try #require(Mp4Box.parse(fixed).first { $0.kind == "moov" }?.find("mvex/mehd"))
        #expect(Mp4Bytes.u32(fixed, mehd.bodyOffset + 4) == 9_397_248)
        #expect(Mp4Index.parse(Data(fixed)) == Mp4Index.parse(Data(head)))
    }

    @Test func fixIsIdempotent() throws {
        let (r, fixed) = try Self.patched(try Self.song(), total: Self.songTotal)
        let (again, same) = try Self.patched(fixed, total: Self.songTotal)
        #expect(again.patch == nil)
        #expect(same == fixed)
        #expect(again.duration == r.duration)
    }

    @Test func hourMix() throws {
        let (r, fixed) = try Self.patched(try Self.mix(), total: Self.mixTotal)
        #expect(r.patch != nil)
        let info = try #require(Mp4Inspector.inspect(Data(fixed)))
        #expect(info.movieDuration == 0)
        #expect(abs((info.fragmentDuration ?? 0) - 4073.221) < 0.001)
        #expect(r.index?.segments.count == 408)
    }

    @Test func waitsForTheWholeHead() throws {
        let head = try Self.song()
        #expect(Mp4HeaderFix.examine(Array(head.prefix(4)), total: Self.songTotal) == .needMore(65_536))
        #expect(Mp4HeaderFix.examine(Array(head.prefix(600)), total: Self.songTotal) == .needMore(723))     // moov end
        #expect(Mp4HeaderFix.examine(Array(head.prefix(723)), total: Self.songTotal) == .needMore(723 + 65_536))
        #expect(Mp4HeaderFix.examine(Array(head.prefix(900)), total: Self.songTotal) == .needMore(1019))    // sidx end
    }

    @Test func leavesOtherFilesAlone() throws {
        // MP3 (the server's cache copies), WebM, garbage.
        let mp3: [UInt8] = Array("ID3".utf8) + [3, 0, 0, 0, 0, 0, 10] + [UInt8](repeating: 0, count: 100)
        #expect(Mp4HeaderFix.examine(mp3, total: 1000) == .done(.init()))
        #expect(Mp4HeaderFix.examine([0x1a, 0x45, 0xdf, 0xa3] + Array(" webm".utf8), total: 1000) == .done(.init()))
        // A plain MP4 (no mvex): its moov durations are real.
        let moov = Mp4Bytes.box("moov", Self.mvhd(duration: 441_000))
        let plain = Mp4Bytes.box("ftyp", Array("M4A \0\0\0\0".utf8)) + moov + Mp4Bytes.box("mdat", [1, 2, 3])
        #expect(Mp4HeaderFix.examine(plain, total: Int64(plain.count)) == .done(.init()))
    }

    @Test func noRoomForMehdStillZeroesTheDurations() throws {
        // The real moov without its udta: no room for a mehd.
        let head = try Self.song()
        let boxes = Mp4Box.parse(head)
        let moov = try #require(boxes.first { $0.kind == "moov" })
        let body = moov.children.filter { $0.kind != "udta" }.flatMap { head[$0.offset..<$0.end] }
        let sidx = try #require(boxes.first { $0.kind == "sidx" })
        let file = Array(head[0..<24]) + Mp4Bytes.box("moov", Array(body)) + Array(head[sidx.offset..<sidx.end])
        let (r, fixed) = try Self.patched(file, total: Int64(file.count) + 3_448_428)
        #expect(fixed.count == file.count)
        let info = try #require(Mp4Inspector.inspect(Data(fixed)))
        #expect(info.movieDuration == 0 && info.trackDuration == 0 && info.mediaDuration == 0)
        #expect(info.fragmentDuration == nil)
        #expect(abs((r.duration ?? 0) - 213.0895) < 0.001)
    }

    @Test func fragmentedWithoutIndexOnlyZeroes() throws {
        let head = try Self.song()
        let moov = try #require(Mp4Box.parse(head).first { $0.kind == "moov" })
        let file = Array(head[0..<moov.end]) + Mp4Bytes.box("moof", [UInt8](repeating: 0, count: 16)) + Mp4Bytes.box("mdat", [0])
        let (r, fixed) = try Self.patched(file, total: Int64(file.count))
        #expect(r.patch != nil && r.duration == nil)
        #expect(Mp4Inspector.inspect(Data(fixed))?.movieDuration == 0)
    }

    @Test func patchOverlaysAnySlice() throws {
        let patch = Mp4HeaderFix.Patch(offset: 10, bytes: [1, 2, 3, 4])
        let zeros = Data(repeating: 0, count: 20)
        #expect([UInt8](patch.apply(to: zeros, at: 0)) == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 0, 0, 0, 0, 0, 0])
        #expect([UInt8](patch.apply(to: Data(repeating: 0, count: 3), at: 11)) == [2, 3, 4])
        #expect([UInt8](patch.apply(to: Data(repeating: 9, count: 3), at: 8)) == [9, 9, 1])
        #expect([UInt8](patch.apply(to: Data(repeating: 9, count: 3), at: 14)) == [9, 9, 9])
        // A Data slice whose indices don't start at 0.
        let slice = Data([7, 7, 7, 7, 7, 7]).dropFirst(2)
        #expect([UInt8](patch.apply(to: slice, at: 12)) == [3, 4, 7, 7])
    }

    // MARK: the stream's gate and the file repair

    @Test func gateHoldsUntilTheHeadIsIn() throws {
        let head = try Self.song()
        let file = head + [UInt8](repeating: 0xAB, count: 70_000)
        var gate = Mp4HeaderGate(total: Self.songTotal)
        let read: (Int) -> [UInt8]? = { Array(file.prefix($0)) }
        let d1 = gate.update(available: 1019, read: read)
        #expect(!d1)      // the first read is 64 KiB, like the server's
        #expect(gate.waitingFor == 65_536)
        let d2 = gate.update(available: 65_536, read: read)
        #expect(d2)
        let r = try #require(gate.result)
        #expect(abs((r.duration ?? 0) - 213.0895) < 0.001)
        let fixed = gate.overlay(Data(file[0..<2000]), at: 0)
        #expect(Mp4Inspector.inspect(fixed)?.movieDuration == 0)
        #expect(gate.overlay(Data(file[5000..<6000]), at: 5000) == Data(file[5000..<6000]))
    }

    @Test func gateFollowsALongIndex() throws {
        // An index past the first 64 KiB (a long mix with short fragments).
        let head = try Self.song()
        let moov = try #require(Mp4Box.parse(head).first { $0.kind == "moov" })
        var sidx: [UInt8] = [0, 0, 0, 0] + Mp4Bytes.be32(1) + Mp4Bytes.be32(44_100) + Mp4Bytes.be32(0) + Mp4Bytes.be32(0) + [0, 0]
        let refs = 7000
        sidx += Mp4Bytes.be16(UInt16(refs))
        for _ in 0..<refs { sidx += Mp4Bytes.be32(1000) + Mp4Bytes.be32(44_100) + Mp4Bytes.be32(0x9000_0000) }
        let file = Array(head[0..<moov.end]) + Mp4Bytes.box("sidx", sidx)
        let total = Int64(file.count) + Int64(refs) * 1000
        var gate = Mp4HeaderGate(total: total)
        let read: (Int) -> [UInt8]? = { Array(file.prefix($0)) }
        let d3 = gate.update(available: 65_536, read: read)
        #expect(!d3)
        #expect(gate.waitingFor == Int64(file.count))
        let d4 = gate.update(available: Int64(file.count), read: read)
        #expect(d4)
        #expect(gate.result?.duration == 7000)
        #expect(gate.result?.index?.mediaEnd == total)
    }

    @Test func repairsAFileInPlaceOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ytp-mp4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let head = try Self.song()
        let url = dir.appendingPathComponent("Rick Astley - Never Gonna Give You Up [dQw4w9WgXcQ].m4a")
        let original = Data(head + [UInt8](repeating: 0x5A, count: 200_000))
        try original.write(to: url)
        let first = try #require(Mp4FileRepair.repair(url))
        #expect(first.patch != nil)
        let after = try Data(contentsOf: url)
        #expect(after.count == original.count)
        #expect(after == first.patch?.apply(to: original, at: 0))
        #expect(Mp4Inspector.inspect(after)?.movieDuration == 0)
        let second = try #require(Mp4FileRepair.repair(url))
        #expect(second.patch == nil && second.duration == first.duration)
        #expect(try Data(contentsOf: url) == after)
        // Not MP4: untouched.
        let mp3 = dir.appendingPathComponent("x [abcdefghijk].mp3")
        let mp3Bytes = Data(Array("ID3".utf8) + [UInt8](repeating: 1, count: 500))
        try mp3Bytes.write(to: mp3)
        #expect(Mp4FileRepair.repair(mp3)?.patch == nil)
        #expect(try Data(contentsOf: mp3) == mp3Bytes)
    }

    // MARK: the HLS playlist (spec 3.3 C) from the real index

    @Test func playlistFromTheRealIndex() throws {
        let idx = try #require(Mp4Index.parse(Data(try Self.song())))
        let pl = idx.playlist(segmentURI: "ytpaudio://dQw4w9WgXcQ.m4a")
        let lines = pl.split(separator: "\n").map(String.init)
        #expect(lines.contains("#EXT-X-MAP:URI=\"ytpaudio://dQw4w9WgXcQ.m4a\",BYTERANGE=\"723@0\""))
        let maxSeg = idx.segments.map(\.seconds).max() ?? 0
        #expect(lines.contains("#EXT-X-TARGETDURATION:\(Int(maxSeg.rounded(.up)))"))
        let extinf = lines.filter { $0.hasPrefix("#EXTINF:") }.compactMap { Double($0.dropFirst(8).dropLast()) }
        #expect(extinf.count == 22)
        #expect(abs(extinf.reduce(0, +) - 213.089) < 0.03)
        var next: Int64 = 1019
        for l in lines where l.hasPrefix("#EXT-X-BYTERANGE:") {
            let parts = l.dropFirst(17).split(separator: "@").compactMap { Int64($0) }
            #expect(parts.count == 2 && parts[1] == next)
            next = parts[1] + parts[0]
        }
        #expect(next == Self.songTotal)
        #expect(lines.last == "#EXT-X-ENDLIST")
    }

    static func mvhd(duration: UInt32) -> [UInt8] {
        var body: [UInt8] = [0, 0, 0, 0] + Mp4Bytes.be32(0) + Mp4Bytes.be32(0) + Mp4Bytes.be32(44_100) + Mp4Bytes.be32(duration)
        body += [UInt8](repeating: 0, count: 80)
        return Mp4Bytes.box("mvhd", body)
    }
}
