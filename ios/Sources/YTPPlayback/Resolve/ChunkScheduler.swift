import Foundation

/// Pure planning for the chunked googlevideo downloader (spec-playback 3.3 A): which `≤ 8 MiB` range to fetch next
/// given what the `.part` file already holds, what is in flight and where the player wants bytes; at most two in flight;
/// never an open-ended request. When `prefetchAll` is set it keeps going to the end (and then fills earlier gaps),
/// because that is how the cache copy completes.
public enum ChunkScheduler {
    public static let maxInFlight = 2

    /// Merges sorted/unsorted half-open ranges.
    public static func merge(_ ranges: [Range<Int64>]) -> [Range<Int64>] {
        let sorted = ranges.filter { !$0.isEmpty }.sorted { $0.lowerBound < $1.lowerBound }
        var out: [Range<Int64>] = []
        for r in sorted {
            if let last = out.last, r.lowerBound <= last.upperBound {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                out.append(r)
            }
        }
        return out
    }

    /// The next range to request, or nil when nothing more is needed (or no slot is free).
    /// - Parameters:
    ///   - total: file size, nil while unknown (then only one first chunk from 0 is allowed, to learn it).
    ///   - have: ranges already in the part file.
    ///   - inFlight: remaining ranges of running requests (from their write cursor to their end).
    ///   - focus: the lowest byte a pending player request still needs (or the prefetch cursor).
    public static func next(total: Int64?, have: [Range<Int64>], inFlight: [Range<Int64>], focus: Int64,
                            prefetchAll: Bool, chunkSize: Int64 = ByteRanges.chunkSize) -> ClosedRange<Int64>? {
        guard inFlight.count < maxInFlight else { return nil }
        guard let total else {
            return inFlight.isEmpty ? 0...(chunkSize - 1) : nil
        }
        guard total > 0 else { return nil }
        let occupied = merge(have + inFlight)
        if let r = gap(from: max(0, min(focus, total)), total: total, occupied: occupied, chunkSize: chunkSize) { return r }
        if prefetchAll, focus > 0, let r = gap(from: 0, total: total, occupied: occupied, chunkSize: chunkSize) { return r }
        return nil
    }

    static func gap(from start: Int64, total: Int64, occupied: [Range<Int64>], chunkSize: Int64) -> ClosedRange<Int64>? {
        var a = start
        for r in occupied where r.upperBound > a {
            if r.lowerBound <= a { a = r.upperBound; continue }
            break
        }
        guard a < total else { return nil }
        var limit = total
        if let nextOccupied = occupied.first(where: { $0.lowerBound > a }) { limit = min(limit, nextOccupied.lowerBound) }
        let end = min(limit - 1, a + chunkSize - 1)
        return a...end
    }

    /// Indexes of running requests to cancel so a seek target gets bytes now: only when every slot is busy and none of
    /// them is going to deliver `focus` (bytes already written stay in the part file).
    public static func toCancel(inFlight: [Range<Int64>], have: [Range<Int64>], focus: Int64) -> [Int] {
        guard inFlight.count >= maxInFlight else { return [] }
        if merge(have).contains(where: { $0.contains(focus) }) { return [] }
        if inFlight.contains(where: { $0.contains(focus) }) { return [] }
        // Keep the request that ends closest after the focus? No: none of them serves it, free the farthest one.
        guard let farthest = inFlight.indices.max(by: { distance(inFlight[$0], focus) < distance(inFlight[$1], focus) })
        else { return [] }
        return [farthest]
    }

    private static func distance(_ r: Range<Int64>, _ x: Int64) -> Int64 {
        if x < r.lowerBound { return r.lowerBound - x }
        if x >= r.upperBound { return x - r.upperBound + 1 }
        return 0
    }
}
