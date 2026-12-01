import Foundation

/// googlevideo range rules (spec-playback 3.1.4 / 3.3): never open-ended or > 8 MiB per request.
public enum ByteRanges {
    public static let chunkSize: Int64 = 8 * 1024 * 1024

    /// `bytes=a-b` / `bytes=a-` → (a, b?); suffix, multi-range, b < a, non-bytes → nil.
    public static func simpleRange(_ header: String) -> (start: Int64, end: Int64?)? {
        let h = header.trimmingCharacters(in: .whitespaces)
        guard h.hasPrefix("bytes=") else { return nil }
        let spec = h.dropFirst("bytes=".count)
        guard !spec.contains(",") else { return nil }
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let a = parts[0].trimmingCharacters(in: .whitespaces)
        let b = parts[1].trimmingCharacters(in: .whitespaces)
        guard !a.isEmpty, let start = Int64(a), start >= 0 else { return nil }
        if b.isEmpty { return (start, nil) }
        guard let end = Int64(b), end >= start else { return nil }
        return (start, end)
    }

    /// First byte asked for (0 when absent); suffix ranges (`bytes=-N`) count as mid-file (`Int64.max`).
    public static func rangeStart(_ header: String?) -> Int64 {
        guard let header else { return 0 }
        if let r = simpleRange(header) { return r.start }
        return Int64.max
    }

    /// Inclusive `[start, end]` split into pieces of at most `size` bytes.
    public static func chunks(from start: Int64, to end: Int64, size: Int64 = chunkSize) -> [ClosedRange<Int64>] {
        guard end >= start, size > 0 else { return [] }
        var out: [ClosedRange<Int64>] = []
        var a = start
        while a <= end {
            let b = min(end, a + size - 1)
            out.append(a...b)
            if b == Int64.max { break }
            a = b + 1
        }
        return out
    }

    /// `Content-Range: bytes a-b/total` → (a, b, total).
    public static func contentRange(_ header: String) -> (start: Int64, end: Int64, total: Int64)? {
        let h = header.trimmingCharacters(in: .whitespaces)
        guard h.lowercased().hasPrefix("bytes ") else { return nil }
        let spec = h.dropFirst("bytes ".count)
        let halves = spec.split(separator: "/", maxSplits: 1)
        guard halves.count == 2 else { return nil }
        let span = halves[0].split(separator: "-", maxSplits: 1)
        guard span.count == 2,
              let a = Int64(span[0].trimmingCharacters(in: .whitespaces)),
              let b = Int64(span[1].trimmingCharacters(in: .whitespaces)),
              let total = Int64(halves[1].trimmingCharacters(in: .whitespaces)),
              a >= 0, b >= a, total > b
        else { return nil }
        return (a, b, total)
    }

    /// `Range` header value for an inclusive range.
    public static func header(_ r: ClosedRange<Int64>) -> String { "bytes=\(r.lowerBound)-\(r.upperBound)" }
}

/// `Mp4Index.parse` (top boxes, sidx) and the local HLS playlist (spec-playback 3.1.5 / 3.3 C).
public struct Mp4Index: Hashable, Sendable {
    public struct Segment: Hashable, Sendable {
        public var offset: Int64
        public var size: Int64
        public var seconds: Double
        public init(offset: Int64, size: Int64, seconds: Double) { self.offset = offset; self.size = size; self.seconds = seconds }
    }
    /// `moov` end: the init segment is bytes `0..<initLength`.
    public var initLength: Int64
    /// `sidx` end.
    public var indexEnd: Int64
    public var segments: [Segment]
    /// The `sidx` timescale and the sum of its subsegment durations in it (exact, for the `mehd` the header fix writes).
    public var timescale: UInt32
    public var durationUnits: UInt64

    public init(initLength: Int64, indexEnd: Int64, segments: [Segment], timescale: UInt32 = 0, durationUnits: UInt64 = 0) {
        self.initLength = initLength; self.indexEnd = indexEnd; self.segments = segments
        self.timescale = timescale; self.durationUnits = durationUnits
    }

    /// The real length: the sum of the fragments' durations.
    public var duration: Double { segments.reduce(0) { $0 + $1.seconds } }

    /// End of the last fragment (the file's length when the index covers it all).
    public var mediaEnd: Int64 { segments.last.map { $0.offset + $0.size } ?? indexEnd }

    struct Box { var kind: String; var offset: Int; var size: Int }

    static func topBoxes(_ b: [UInt8]) -> [Box] {
        var out: [Box] = []
        var off = 0
        let len = b.count
        while off + 8 <= len {
            let size32 = Int(u32(b, off))
            let kind = String(decoding: b[(off + 4)..<(off + 8)], as: UTF8.self)
            let size: Int
            if size32 == 1, off + 16 <= len {
                let s64 = u64(b, off + 8)
                guard s64 <= UInt64(Int.max) else { break }
                size = Int(s64)
            } else if size32 == 0 || size32 == 1 {
                break
            } else {
                size = size32
            }
            if size < 8 { break }
            out.append(Box(kind: kind, offset: off, size: size))
            guard off + size <= len else { break }
            off += size
        }
        return out
    }

    /// Needs top-level `moov` and `sidx`; nil for anything else (WebM, truncated sidx, chained index).
    public static func parse(_ head: Data) -> Mp4Index? {
        let b = [UInt8](head)
        let boxes = topBoxes(b)
        guard let moov = boxes.first(where: { $0.kind == "moov" }),
              let sidx = boxes.first(where: { $0.kind == "sidx" })
        else { return nil }
        let sidxEnd = sidx.offset + sidx.size
        guard sidxEnd <= b.count else { return nil }
        let body = Array(b[(sidx.offset + 8)..<sidxEnd])
        guard body.count >= 12 else { return nil }
        let version = body[0]
        let ts = u32(body, 8)
        let timescale = Double(ts)
        guard ts > 0 else { return nil }
        var cursor: Int
        let firstOffset: UInt64
        if version == 0 {
            guard body.count >= 20 else { return nil }
            firstOffset = UInt64(u32(body, 16))
            cursor = 20
        } else {
            guard body.count >= 32 else { return nil }
            firstOffset = u64(body, 20)
            cursor = 28
        }
        cursor += 2
        guard cursor + 2 <= body.count else { return nil }
        let count = Int(u16(body, cursor))
        cursor += 2
        guard firstOffset <= UInt64(Int64.max) else { return nil }
        var offset = Int64(sidxEnd) + Int64(firstOffset)
        var segments: [Segment] = []
        var units: UInt64 = 0
        segments.reserveCapacity(count)
        for _ in 0..<count {
            guard cursor + 12 <= body.count else { return nil }
            let r = u32(body, cursor)
            if r & 0x8000_0000 != 0 { return nil }
            let size = Int64(r & 0x7fff_ffff)
            let dur = u32(body, cursor + 4)
            units += UInt64(dur)
            let secs = Double(dur) / timescale
            segments.append(Segment(offset: offset, size: size, seconds: secs))
            offset += size
            cursor += 12
        }
        return Mp4Index(initLength: Int64(moov.offset + moov.size), indexEnd: Int64(sidxEnd), segments: segments,
                        timescale: ts, durationUnits: units)
    }

    /// fMP4 VOD playlist whose entries are byte ranges of one URI (the server's `hls_playlist`).
    public func playlist(segmentURI: String) -> String {
        let target = max(1, Int((segments.map(\.seconds).max() ?? 1).rounded(.up)))
        var lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(target)",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-MAP:URI=\"\(segmentURI)\",BYTERANGE=\"\(initLength)@0\"",
        ]
        for s in segments {
            lines.append("#EXTINF:\(String(format: "%.3f", s.seconds)),")
            lines.append("#EXT-X-BYTERANGE:\(s.size)@\(s.offset)")
            lines.append(segmentURI)
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func u16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) << 8 | UInt16(b[i + 1]) }
    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }
    private static func u64(_ b: [UInt8], _ i: Int) -> UInt64 { UInt64(u32(b, i)) << 32 | UInt64(u32(b, i + 4)) }
}
