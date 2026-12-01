import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

@Suite struct ByteRangeTests {
    @Test func simpleRanges() {
        #expect(ByteRanges.simpleRange("bytes=0-")! == (0, nil))
        #expect(ByteRanges.simpleRange("bytes=100-199")! == (100, 199))
        #expect(ByteRanges.simpleRange("bytes=-500") == nil)
        #expect(ByteRanges.simpleRange("bytes=0-1,5-9") == nil)
        #expect(ByteRanges.simpleRange("bytes=9-3") == nil)
        #expect(ByteRanges.simpleRange("items=0-1") == nil)
    }

    @Test func rangeStarts() {
        #expect(ByteRanges.rangeStart(nil) == 0)
        #expect(ByteRanges.rangeStart("bytes=0-1") == 0)
        #expect(ByteRanges.rangeStart("bytes=12345-") == 12345)
        #expect(ByteRanges.rangeStart("bytes=-500") == Int64.max)
    }

    @Test func chunkPieces() {
        #expect(ByteRanges.chunks(from: 0, to: 9, size: 4) == [0...3, 4...7, 8...9])
        #expect(ByteRanges.chunks(from: 5, to: 5, size: 4) == [5...5])
        #expect(ByteRanges.chunks(from: 0, to: 7, size: 4) == [0...3, 4...7])
        #expect(ByteRanges.chunks(from: 3, to: 2).isEmpty)
        #expect(ByteRanges.chunks(from: 0, to: 20_000_000).count == 3)
    }

    @Test func contentRanges() {
        #expect(ByteRanges.contentRange("bytes 100-199/4096")! == (100, 199, 4096))
        #expect(ByteRanges.contentRange("bytes */4096") == nil)
        #expect(ByteRanges.contentRange("bytes 0-1/1") == nil)
        #expect(ByteRanges.header(0...8_388_607) == "bytes=0-8388607")
    }

    static func indexedMP4() -> Data {
        var b = Data()
        func boxed(_ kind: String, _ body: [UInt8]) {
            b.append(contentsOf: withUnsafeBytes(of: UInt32(body.count + 8).bigEndian, Array.init))
            b.append(contentsOf: Array(kind.utf8))
            b.append(contentsOf: body)
        }
        func be(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.bigEndian, Array.init) }
        boxed("ftyp", Array("dash\0\0\0\0iso6mp41".utf8))
        boxed("moov", [UInt8](repeating: 0, count: 100))
        var sidx: [UInt8] = [0, 0, 0, 0]
        sidx += be(1) + be(1000) + be(0) + be(0) + [0, 0, 0, 2]
        for (size, dur) in [(UInt32(5000), UInt32(10_000)), (4000, 9_500)] { sidx += be(size) + be(dur) + be(0x9000_0000) }
        boxed("sidx", sidx)
        return b
    }

    @Test func mp4IndexFromSidx() throws {
        let b = Self.indexedMP4()
        let idx = try #require(Mp4Index.parse(b))
        #expect(idx.initLength == 132)
        #expect(idx.indexEnd == 188)
        #expect(idx.segments == [.init(offset: 188, size: 5000, seconds: 10.0), .init(offset: 5188, size: 4000, seconds: 9.5)])
        let pl = idx.playlist(segmentURI: "../abc?via=dash")
        #expect(pl.hasPrefix("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:10\n"))
        #expect(pl.contains("#EXT-X-MAP:URI=\"../abc?via=dash\",BYTERANGE=\"132@0\"\n"))
        #expect(pl.contains("#EXTINF:9.500,\n#EXT-X-BYTERANGE:4000@5188\n../abc?via=dash\n"))
        #expect(pl.hasSuffix("#EXT-X-ENDLIST\n"))
    }

    @Test func mp4IndexNeedsMoovAndWholeSidx() {
        let b = Self.indexedMP4()
        #expect(Mp4Index.parse(b.prefix(b.count - 4)) == nil)
        #expect(Mp4Index.parse(Data([0x1a, 0x45, 0xdf, 0xa3] + Array(" webm".utf8))) == nil)
    }
}

@Suite struct ChunkSchedulerTests {
    let mb: Int64 = 1024 * 1024

    @Test func firstChunkLearnsTheTotal() {
        #expect(ChunkScheduler.next(total: nil, have: [], inFlight: [], focus: 0, prefetchAll: true) == 0...(8 * mb - 1))
        #expect(ChunkScheduler.next(total: nil, have: [], inFlight: [0..<10], focus: 0, prefetchAll: true) == nil)
    }

    @Test func neverOpenEndedAndSkipsWhatIsThere() {
        let total = 20 * mb
        #expect(ChunkScheduler.next(total: total, have: [], inFlight: [], focus: 0, prefetchAll: true) == 0...(8 * mb - 1))
        #expect(ChunkScheduler.next(total: total, have: [0..<(8 * mb)], inFlight: [], focus: 0, prefetchAll: true) == (8 * mb)...(16 * mb - 1))
        // Second slot: after what is in flight.
        #expect(ChunkScheduler.next(total: total, have: [], inFlight: [0..<(8 * mb)], focus: 0, prefetchAll: true) == (8 * mb)...(16 * mb - 1))
        // Two in flight: no third.
        #expect(ChunkScheduler.next(total: total, have: [], inFlight: [0..<1, 1..<2], focus: 0, prefetchAll: true) == nil)
        // Stops short of bytes already there.
        #expect(ChunkScheduler.next(total: total, have: [(4 * mb)..<total], inFlight: [], focus: 0, prefetchAll: true) == 0...(4 * mb - 1))
        // The tail.
        #expect(ChunkScheduler.next(total: total, have: [0..<(16 * mb)], inFlight: [], focus: 0, prefetchAll: true) == (16 * mb)...(total - 1))
    }

    @Test func seekFocusThenFillsEarlierGaps() {
        let total = 30 * mb
        #expect(ChunkScheduler.next(total: total, have: [0..<mb], inFlight: [], focus: 20 * mb, prefetchAll: true) == (20 * mb)...(28 * mb - 1))
        #expect(ChunkScheduler.next(total: total, have: [0..<mb, (20 * mb)..<total], inFlight: [], focus: 25 * mb, prefetchAll: true) == mb...(9 * mb - 1))
        #expect(ChunkScheduler.next(total: total, have: [0..<mb, (20 * mb)..<total], inFlight: [], focus: 25 * mb, prefetchAll: false) == nil)
        #expect(ChunkScheduler.next(total: total, have: [0..<total], inFlight: [], focus: 0, prefetchAll: true) == nil)
    }

    @Test func cancelFarthestOnlyWhenBusyAndNotServing() {
        let a: Range<Int64> = 0..<100, b: Range<Int64> = 100..<200
        #expect(ChunkScheduler.toCancel(inFlight: [a, b], have: [], focus: 150).isEmpty)
        #expect(ChunkScheduler.toCancel(inFlight: [a], have: [], focus: 5000).isEmpty)
        #expect(ChunkScheduler.toCancel(inFlight: [a, b], have: [], focus: 5000) == [0])
        #expect(ChunkScheduler.toCancel(inFlight: [a, b], have: [4000..<6000], focus: 5000).isEmpty)
    }
}

@Suite struct QualityTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func levelsFromBudget() {
        #expect(AudioLevel.forBudget(nil) == .high)
        #expect(AudioLevel.forBudget(128) == .high)
        #expect(AudioLevel.forBudget(127) == .medium)
        #expect(AudioLevel.forBudget(64) == .medium)
        #expect(AudioLevel.forBudget(63) == .low)
    }

    @Test func manualBudgets() {
        #expect(QualityController(pref: .normal).budget(now: now) == 96)
        #expect(QualityController(pref: .low).budget(now: now) == 48)
        #expect(QualityController(pref: .high).budget(now: now) == nil)
        #expect(QualityController(pref: .high, estimateKbps: 50).budget(now: now) == nil)
    }

    @Test func computeBudgetTable() {
        func b(_ est: Double?) -> Int? { QualityController(pref: .auto, estimateKbps: est).budget(now: now) }
        #expect(b(90) == 48)
        #expect(b(200) == 96)
        #expect(b(300) == 128)
        #expect(b(800) == 320)
        #expect(b(1300) == nil)
        #expect(b(nil) == nil)
        #expect(b(10) == 48)
    }

    @Test func emaDropsFastRisesSlowly() {
        var q = QualityController(pref: .auto, estimateKbps: 1000)
        q.reportSpeed(500, now: now)
        #expect(q.estimateKbps == 700)
        var r = QualityController(pref: .auto, estimateKbps: 500)
        r.reportSpeed(1000, now: now)
        #expect(r.estimateKbps == 650)
        r.reportSpeed(-1, now: now)
        r.reportSpeed(.nan, now: now)
        #expect(r.estimateKbps == 650)
        var e = QualityController()
        e.reportSpeed(400, now: now)
        #expect(e.estimateKbps == 400)
        #expect(e.netKbps == 400)
    }

    @Test func stallCapsAndReportsWhenLower() {
        var q = QualityController(pref: .auto)
        let lower = q.reportStall(streamKbps: 130, now: now)
        #expect(abs((q.estimateKbps ?? 0) - 91) < 0.001)
        #expect(lower)   // 91 / 2 → 48 < 130
        var manual = QualityController(pref: .high)
        let manualLower = manual.reportStall(streamKbps: 130, now: now)
        #expect(!manualLower)
        var fast = QualityController(pref: .auto, estimateKbps: 50)
        let fastLower = fast.reportStall(streamKbps: nil, now: now)
        #expect(fastLower)
        #expect(fast.estimateKbps == 50)
    }

    @Test func savedEstimateExpiresAfter30Minutes() {
        let q = QualityController(pref: .auto, estimateKbps: 300, estimatedAt: now, interface: .wifi)
        let json = q.encodedEstimate()
        #expect(json != nil)
        let fresh = QualityController.restore(pref: .auto, saved: json, now: now.addingTimeInterval(29 * 60), interface: .wifi)
        #expect(fresh.estimateKbps == 300)
        let stale = QualityController.restore(pref: .auto, saved: json, now: now.addingTimeInterval(31 * 60), interface: .wifi, initial: 100)
        #expect(stale.estimateKbps == 100)
        let none = QualityController.restore(pref: .auto, saved: "garbage", now: now, interface: .wifi)
        #expect(none.estimateKbps == nil)
    }

    @Test func interfaceChangeResetsTheEstimate() {
        var q = QualityController(pref: .auto, estimateKbps: 200, estimatedAt: now, interface: .wifi)
        #expect(q.budget(now: now) == 96)
        q.interfaceChanged(to: .cellular)
        #expect(q.budget(now: now) == nil)
        #expect(q.netKbps == nil)
        q.reportSpeed(1000, now: now)
        #expect(q.estimateKbps == 1000)   // the Wi-Fi figure was dropped, not blended
        q.interfaceChanged(to: .wifi)
        #expect(q.budget(now: now) == nil)
    }

    @Test func chunkSpeedSamples() {
        #expect(QualityController.chunkSpeed(bytes: 299_999, seconds: 1) == nil)
        #expect(QualityController.chunkSpeed(bytes: 1_000_000, seconds: 0.2) == nil)
        #expect(QualityController.chunkSpeed(bytes: 1_000_000, seconds: 1) == 8000)
        #expect(QualityController.initialEstimate(constrained: true, slowCellular: true) == 100)
        #expect(QualityController.initialEstimate(constrained: false, slowCellular: true) == 250)
        #expect(QualityController.initialEstimate(constrained: false, slowCellular: false) == nil)
    }

    @Test func crossfadeCurveIsEqualPower() {
        let mid = CrossfadeCurve.gains(progress: 0.5)
        #expect(abs(mid.incoming * mid.incoming + mid.outgoing * mid.outgoing - 1) < 1e-9)
        #expect(CrossfadeCurve.gains(progress: 0).incoming == 0)
        #expect(abs(CrossfadeCurve.gains(progress: 1).outgoing) < 1e-9)
        #expect(CrossfadeCurve.progress(start: nil, now: now, seconds: 6) == 0)
        #expect(CrossfadeCurve.progress(start: now, now: now.addingTimeInterval(3), seconds: 6) == 0.5)
    }
}
