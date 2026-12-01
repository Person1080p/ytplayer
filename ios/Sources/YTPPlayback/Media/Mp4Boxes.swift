import Foundation

/// ISO BMFF (MP4) box reading: the tree, and the durations the header claims (the 2x length bug, ROUND2 item 1).
public struct Mp4Box: Hashable, Sendable {
    public var kind: String
    /// Offset of the box header in the buffer.
    public var offset: Int
    public var size: Int
    public var headerSize: Int
    public var children: [Mp4Box]

    public var end: Int { offset + size }
    public var bodyOffset: Int { offset + headerSize }

    public func first(_ kind: String) -> Mp4Box? { children.first { $0.kind == kind } }

    /// `moov/trak/mdia` style lookup.
    public func find(_ path: String) -> Mp4Box? {
        var box: Mp4Box? = self
        for part in path.split(separator: "/") { box = box?.first(String(part)) }
        return box
    }

    /// Boxes holding other boxes (and nothing else) that the inspector descends into.
    static let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl", "mvex", "edts", "dinf", "moof", "traf", "udta"]

    /// Boxes in `b[from..<to]`. Stops at the first box that is malformed or runs past `to` (a truncated head keeps what fits:
    /// the partial box is listed, its children are not).
    public static func parse(_ b: [UInt8], from: Int = 0, to: Int? = nil) -> [Mp4Box] {
        let len = min(to ?? b.count, b.count)
        var out: [Mp4Box] = []
        var off = from
        while off + 8 <= len {
            let size32 = Int(Mp4Bytes.u32(b, off))
            let kind = String(decoding: b[(off + 4)..<(off + 8)], as: UTF8.self)
            var header = 8
            let size: Int
            if size32 == 1 {
                guard off + 16 <= len else { break }
                let s64 = Mp4Bytes.u64(b, off + 8)
                guard s64 <= UInt64(Int.max / 2) else { break }
                size = Int(s64)
                header = 16
            } else if size32 == 0 {
                size = len - off    // to the end of the file
            } else {
                size = size32
            }
            guard size >= header else { break }
            var box = Mp4Box(kind: kind, offset: off, size: size, headerSize: header, children: [])
            if off + size <= len, containers.contains(kind) {
                box.children = parse(b, from: off + header, to: off + size)
            }
            out.append(box)
            guard off + size <= len else { break }
            off += size
        }
        return out
    }

    /// `ftyp moov(mvhd trak(tkhd mdia(mdhd …))) sidx (moof(…) mdat)×22`: repeats (single boxes or pairs) collapsed.
    public static func describe(_ boxes: [Mp4Box]) -> String {
        let tokens = boxes.map { $0.kind + ($0.children.isEmpty ? "" : "(\(describe($0.children)))") }
        var parts: [String] = []
        var i = 0
        while i < tokens.count {
            var n = 1
            while i + n < tokens.count, tokens[i + n] == tokens[i] { n += 1 }
            if n > 1 {
                parts.append("\(tokens[i])×\(n)")
                i += n
                continue
            }
            var pairs = 1
            while i + 2 * pairs + 1 < tokens.count, tokens[i + 2 * pairs] == tokens[i], tokens[i + 2 * pairs + 1] == tokens[i + 1] { pairs += 1 }
            if pairs > 1 {
                parts.append("(\(tokens[i]) \(tokens[i + 1]))×\(pairs)")
                i += 2 * pairs
            } else {
                parts.append(tokens[i])
                i += 1
            }
        }
        return parts.joined(separator: " ")
    }
}

/// Big-endian reads and writes.
enum Mp4Bytes {
    static func u16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) << 8 | UInt16(b[i + 1]) }
    static func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }
    static func u64(_ b: [UInt8], _ i: Int) -> UInt64 { UInt64(u32(b, i)) << 32 | UInt64(u32(b, i + 4)) }

    static func put32(_ b: inout [UInt8], _ i: Int, _ v: UInt32) {
        b[i] = UInt8(v >> 24); b[i + 1] = UInt8(v >> 16 & 0xff); b[i + 2] = UInt8(v >> 8 & 0xff); b[i + 3] = UInt8(v & 0xff)
    }
    static func put64(_ b: inout [UInt8], _ i: Int, _ v: UInt64) {
        put32(&b, i, UInt32(v >> 32)); put32(&b, i + 4, UInt32(v & 0xffff_ffff))
    }
    static func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xff), UInt8(v >> 8 & 0xff), UInt8(v & 0xff)] }
    static func be64(_ v: UInt64) -> [UInt8] { be32(UInt32(v >> 32)) + be32(UInt32(v & 0xffff_ffff)) }
    static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xff)] }

    static func box(_ kind: String, _ body: [UInt8]) -> [UInt8] { be32(UInt32(8 + body.count)) + Array(kind.utf8) + body }
}

/// What a file's header says about its length.
public struct Mp4Inspection: Hashable, Sendable {
    public var tree: String
    /// `moov/mvex` present: the samples live in `moof` fragments.
    public var fragmented: Bool
    /// `mvhd` duration in seconds.
    public var movieDuration: Double?
    /// `mvex/mehd` (the whole fragmented movie) in seconds; nil when there is no `mehd`.
    public var fragmentDuration: Double?
    /// First track's `tkhd` (movie timescale) and `mdhd` (media timescale) durations in seconds.
    public var trackDuration: Double?
    public var mediaDuration: Double?
    /// Samples in the `moov` sample tables (`stsz` count); 0 for a fragmented file.
    public var moovSamples: Int
    /// `sidx` sum, when the head holds a whole index.
    public var indexDuration: Double?
}

public enum Mp4Inspector {
    public static func inspect(_ data: Data) -> Mp4Inspection? {
        let b = [UInt8](data)
        let boxes = Mp4Box.parse(b)
        guard let moov = boxes.first(where: { $0.kind == "moov" }), moov.end <= b.count else { return nil }
        let mvhd = moov.first("mvhd").flatMap { FullBoxTimes.read(b, $0, kind: .mvhd) }
        let timescale = mvhd?.timescale ?? 0
        func secs(_ v: UInt64?, _ ts: UInt32) -> Double? { v.flatMap { ts > 0 ? Double($0) / Double(ts) : nil } }
        let trak = moov.first("trak")
        let tkhd = trak?.first("tkhd").flatMap { FullBoxTimes.read(b, $0, kind: .tkhd) }
        let mdhd = trak?.find("mdia/mdhd").flatMap { FullBoxTimes.read(b, $0, kind: .mdhd) }
        var mehd: UInt64?
        if let box = moov.find("mvex/mehd"), box.size >= box.headerSize + 8 {
            let v = b[box.bodyOffset]
            mehd = v == 1 && box.size >= box.headerSize + 12 ? Mp4Bytes.u64(b, box.bodyOffset + 4) : UInt64(Mp4Bytes.u32(b, box.bodyOffset + 4))
        }
        var samples = 0
        if let stsz = trak?.find("mdia/minf/stbl/stsz"), stsz.size >= stsz.headerSize + 12 {
            samples = Int(Mp4Bytes.u32(b, stsz.bodyOffset + 8))
        }
        return Mp4Inspection(
            tree: Mp4Box.describe(boxes),
            fragmented: moov.first("mvex") != nil,
            movieDuration: secs(mvhd?.duration, timescale),
            fragmentDuration: secs(mehd, timescale),
            trackDuration: secs(tkhd?.duration, timescale),
            mediaDuration: secs(mdhd?.duration, mdhd?.timescale ?? 0),
            moovSamples: samples,
            indexDuration: Mp4Index.parse(data)?.duration
        )
    }
}

/// Where `mvhd` / `tkhd` / `mdhd` keep their timescale and duration (version 0: 32-bit times, version 1: 64-bit).
struct FullBoxTimes {
    enum Kind { case mvhd, tkhd, mdhd }
    var version: UInt8
    var timescale: UInt32
    var duration: UInt64
    /// Absolute offset of the duration field and its width (4 or 8).
    var durationOffset: Int
    var durationWidth: Int

    static func read(_ b: [UInt8], _ box: Mp4Box, kind: Kind) -> FullBoxTimes? {
        let o = box.bodyOffset
        guard box.end <= b.count, box.size >= box.headerSize + 4 else { return nil }
        let v = b[o]
        // After version+flags: creation, modification (4 or 8 each), then timescale (mvhd/mdhd) or track id + reserved (tkhd).
        let t = v == 1 ? 8 : 4
        let tsAt = o + 4 + 2 * t
        let durAt = kind == .tkhd ? tsAt + 8 : tsAt + 4
        guard durAt + t <= box.end else { return nil }
        let ts: UInt32 = kind == .tkhd ? 0 : Mp4Bytes.u32(b, tsAt)
        let dur = t == 8 ? Mp4Bytes.u64(b, durAt) : UInt64(Mp4Bytes.u32(b, durAt))
        return FullBoxTimes(version: v, timescale: ts, duration: dur, durationOffset: durAt, durationWidth: t)
    }
}
