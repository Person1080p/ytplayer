import Foundation

/// The fix for YouTube's audio files showing twice their length in AVFoundation (ROUND2 item 1).
///
/// YouTube's DASH audio (itag 140/141, and what any resolver hands out for it) is a fragmented MP4:
/// `ftyp moov(mvhd mvex(trex) trak(…empty sample tables…)) sidx (moof mdat)×N`. Its `moov` claims the WHOLE length in
/// `mvhd`/`tkhd`/`mdhd` although it holds no samples, and there is no `mehd`. For a fragmented movie that duration means
/// "the part in the moov", and the fragments are added after it: AVFoundation (and Safari, which plays through it)
/// reports moov + fragments = 2x, the second half silent.
///
/// The fix rewrites the `moov` the way a fragmented file should say it: `mvhd`/`tkhd`/`mdhd` durations 0 (no samples
/// in the moov) and `mvex/mehd` = the real length, the sum of the `sidx` subsegments. The new `moov` has exactly the
/// old size (the `udta` metadata box makes room for the `mehd`, a `free` box pads), so every byte after it keeps its
/// offset: the `sidx`, the fragments, the `.part` ranges and the cache file stay byte-for-byte YouTube's. That is what
/// lets the same patch apply to a stream still downloading, a partial file and a finished cache copy alike.
/// When there is no room for a `mehd`, only the durations are zeroed (the length is then the sum of the fragments).
public enum Mp4HeaderFix {
    /// First read of a file's head (the server's `fetch_index` reads 64 KiB too).
    public static let firstRead: Int64 = 64 * 1024
    /// A header (moov + sidx) bigger than this isn't YouTube's; leave the file alone.
    public static let maxHead: Int64 = 4 * 1024 * 1024 + 64 * 1024

    /// Replacement bytes for `offset ..< offset + bytes.count` (always the `moov`, same length as the original).
    public struct Patch: Hashable, Sendable {
        public var offset: Int64
        public var bytes: [UInt8]
        public var end: Int64 { offset + Int64(bytes.count) }

        public init(offset: Int64, bytes: [UInt8]) { self.offset = offset; self.bytes = bytes }

        /// `data` holds file bytes starting at `at`: the same bytes with the patch laid over them.
        public func apply(to data: Data, at: Int64) -> Data {
            let lo = max(at, offset), hi = min(at + Int64(data.count), end)
            guard lo < hi else { return data }
            var out = data
            let dst = out.startIndex + Int(lo - at)
            out.replaceSubrange(dst..<(dst + Int(hi - lo)), with: bytes[Int(lo - offset)..<Int(hi - offset)])
            return out
        }
    }

    public struct Result: Hashable, Sendable {
        /// Nil: nothing to change (not MP4, not fragmented, already right).
        public var patch: Patch?
        /// The real length in seconds (the `sidx` sum), when the file has an index.
        public var duration: Double?
        /// The fragment index, when the file has one.
        public var index: Mp4Index?

        public init(patch: Patch? = nil, duration: Double? = nil, index: Mp4Index? = nil) {
            self.patch = patch; self.duration = duration; self.index = index
        }
    }

    public enum Outcome: Hashable, Sendable {
        /// Call again with at least this many bytes from the start of the file.
        case needMore(Int64)
        case done(Result)
    }

    /// Examines the first bytes of a file of `total` bytes (`prefix` = bytes `0 ..< prefix.count`).
    public static func examine(_ prefix: [UInt8], total: Int64) -> Outcome {
        let n = prefix.count
        let untouched = Outcome.done(Result())
        func more(_ want: Int) -> Outcome {
            let w = Int64(want)
            guard w > Int64(n), w <= maxHead, Int64(n) < total else { return untouched }
            return .needMore(min(w, total))
        }
        guard n >= 8 else { return more(Int(firstRead)) }
        let boxes = Mp4Box.parse(prefix)
        guard let first = boxes.first, first.kind == "ftyp" else { return untouched }
        var moov: Mp4Box?
        var sidx: Mp4Box?
        var reachedMedia = false
        for box in boxes {
            if box.kind == "moof" || box.kind == "mdat" {
                reachedMedia = true
                break
            }
            if box.end > n { return more(box.end) }
            if box.kind == "moov" { moov = box }
            if box.kind == "sidx", moov != nil {
                sidx = box
                break
            }
        }
        if moov == nil || (sidx == nil && !reachedMedia) {
            // Ran out of bytes before the moov (or the index after it): read on, unless this was the whole file.
            if !reachedMedia { return more(n + Int(firstRead)) }
            return untouched    // moov at the end: a plain MP4 written without faststart
        }
        guard let moov, moov.first("mvex") != nil else { return untouched }    // a plain (non-fragmented) MP4
        guard let sidx, let index = Mp4Index.parse(Data(prefix[0..<sidx.end])), index.timescale > 0 else {
            // Fragmented without an index: zero the moov durations, the fragments then make up the length.
            return .done(Result(patch: rebuilt(prefix, moov: moov, mehd: nil)))
        }
        guard let mvhd = moov.first("mvhd").flatMap({ FullBoxTimes.read(prefix, $0, kind: .mvhd) }), mvhd.timescale > 0 else {
            return untouched
        }
        let units = (Double(index.durationUnits) * Double(mvhd.timescale) / Double(index.timescale)).rounded()
        let mehd = units < Double(UInt64.max / 2) ? UInt64(units) : nil
        return .done(Result(patch: rebuilt(prefix, moov: moov, mehd: mehd), duration: index.duration, index: index))
    }

    /// The patched moov (same size), or nil when it would be identical (already fixed) or the moov is malformed.
    static func rebuilt(_ b: [UInt8], moov: Mp4Box, mehd: UInt64?) -> Patch? {
        let original = Array(b[moov.offset..<moov.end])
        let candidates = [mehd.flatMap { withMehd(b, moov: moov, units: $0) }, zeroed(b, moov: moov)]
        guard let bytes = candidates.compactMap({ $0 }).first, bytes.count == original.count else { return nil }
        return bytes == original ? nil : Patch(offset: Int64(moov.offset), bytes: bytes)
    }

    /// The moov with `mvhd`/`tkhd`/`mdhd` durations set to 0, nothing else changed.
    static func zeroed(_ b: [UInt8], moov: Mp4Box) -> [UInt8]? {
        var out = Array(b[moov.offset..<moov.end])
        let base = moov.offset
        func zero(_ box: Mp4Box?, _ kind: FullBoxTimes.Kind) {
            guard let box, let t = FullBoxTimes.read(b, box, kind: kind) else { return }
            for i in 0..<t.durationWidth { out[t.durationOffset - base + i] = 0 }
        }
        zero(moov.first("mvhd"), .mvhd)
        for trak in moov.children where trak.kind == "trak" {
            zero(trak.first("tkhd"), .tkhd)
            zero(trak.find("mdia/mdhd"), .mdhd)
        }
        return out
    }

    /// The zeroed moov with a `mehd` of `units` (movie timescale) first in `mvex`; `udta`/`free`/`skip` dropped to make
    /// room and a `free` box padding it back to the original size. Nil when it doesn't fit.
    static func withMehd(_ b: [UInt8], moov: Mp4Box, units: UInt64) -> [UInt8]? {
        guard let zeroedMoov = zeroed(b, moov: moov) else { return nil }
        // Children re-read from the zeroed copy (same layout, offsets relative to the copy).
        let children = Mp4Box.parse(zeroedMoov, from: moov.headerSize, to: zeroedMoov.count)
        let bodySize = moov.size - moov.headerSize
        guard children.reduce(0, { $0 + $1.size }) == bodySize, children.allSatisfy({ $0.end <= zeroedMoov.count }) else { return nil }
        let mehdBox: [UInt8] = units <= UInt64(UInt32.max)
            ? Mp4Bytes.box("mehd", [0, 0, 0, 0] + Mp4Bytes.be32(UInt32(units)))
            : Mp4Bytes.box("mehd", [1, 0, 0, 0] + Mp4Bytes.be64(units))
        var body: [UInt8] = []
        for child in children {
            let raw = Array(zeroedMoov[child.offset..<child.end])
            switch child.kind {
            case "udta", "free", "skip":
                continue
            case "mvex":
                var inner = mehdBox
                for c in child.children where c.kind != "mehd" { inner += zeroedMoov[c.offset..<c.end] }
                let covered = child.children.reduce(0) { $0 + $1.size }
                guard covered == child.size - child.headerSize else { return nil }
                body += Mp4Bytes.box("mvex", inner)
            default:
                body += raw
            }
        }
        let slack = bodySize - body.count
        if slack >= 8 {
            body += Mp4Bytes.box("free", [UInt8](repeating: 0, count: slack - 8))
        } else if slack != 0 {
            return nil
        }
        let header = Array(zeroedMoov[0..<moov.headerSize])
        return header + body
    }
}

/// Applies `Mp4HeaderFix` to a file that arrives in pieces from its start (the stream's `.part` file). Not thread-safe:
/// the owner (the stream's serial queue) calls it.
public struct Mp4HeaderGate: Sendable {
    public let total: Int64
    public private(set) var result: Mp4HeaderFix.Result?
    private var need: Int64

    public init(total: Int64, initialRead: Int64 = Mp4HeaderFix.firstRead) {
        self.total = total
        self.need = min(max(8, initialRead), total)
    }

    /// Decided: bytes may be served (patched through `overlay`).
    public var isDecided: Bool { result != nil }

    /// Bytes from 0 the gate is waiting for (nil once decided).
    public var waitingFor: Int64? { result == nil ? need : nil }

    /// Call when bytes from the start may have arrived: `available` = contiguous bytes from 0, `read(n)` = the first
    /// `n` of them. Returns true when this call decided.
    @discardableResult
    public mutating func update(available: Int64, read: (Int) -> [UInt8]?) -> Bool {
        while result == nil, available >= need {
            guard let prefix = read(Int(need)), Int64(prefix.count) >= need else { return false }
            switch Mp4HeaderFix.examine(prefix, total: total) {
            case .needMore(let n):
                guard n > need else { result = Mp4HeaderFix.Result(); return true }
                need = n
            case .done(let r):
                result = r
                return true
            }
        }
        return false
    }

    /// File bytes from `offset` as the player should see them.
    public func overlay(_ data: Data, at offset: Int64) -> Data {
        guard let patch = result?.patch else { return data }
        return patch.apply(to: data, at: offset)
    }
}

/// The header fix for a file on disk (finished cache copies, including ones written before the fix): patched in place,
/// same length, so it's idempotent and safe while another reader has the file open.
public enum Mp4FileRepair {
    /// Fixes `url` if it needs it. Returns what the header says (nil when the file can't be read).
    @discardableResult
    public static func repair(_ url: URL) -> Mp4HeaderFix.Result? {
        guard let handle = try? FileHandle(forUpdating: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return nil }
        var gate = Mp4HeaderGate(total: Int64(size))
        gate.update(available: Int64(size)) { n in
            guard (try? handle.seek(toOffset: 0)) != nil, let d = try? handle.read(upToCount: n) else { return nil }
            return [UInt8](d)
        }
        guard let result = gate.result else { return nil }
        if let patch = result.patch {
            do {
                try handle.seek(toOffset: UInt64(patch.offset))
                try handle.write(contentsOf: Data(patch.bytes))
                try handle.synchronize()
            } catch {
                return nil
            }
        }
        return result
    }
}
