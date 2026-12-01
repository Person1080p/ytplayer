import Foundation
import YTPCore

/// One sparse `.part` file being filled by the chunk downloader, readable while it fills (spec-playback 3.3 A.8):
/// the tee *is* this file. Thread-safe (the resource loader writes from its own queue, the cache actor finishes it).
public final class CachePartFile: @unchecked Sendable {
    public let videoId: String
    public let total: Int64
    /// Becomes a cache entry (`Artist - Title [id].m4a`) when complete; otherwise a temporary buffer.
    public let persistent: Bool
    public let artist: String?
    public let title: String?

    private let lock = NSLock()
    private var part: CachePart
    private var handle: FileHandle?
    private var path: URL
    private var touched: Date
    private var finishedURL: URL?
    private var completion: (@Sendable (CachePartFile) -> Void)?
    private let clock: any Clock

    init(videoId: String, total: Int64, path: URL, persistent: Bool, artist: String?, title: String?, clock: any Clock) throws {
        self.videoId = videoId
        self.total = total
        self.path = path
        self.persistent = persistent
        self.artist = artist
        self.title = title
        self.part = CachePart(total: total)
        self.clock = clock
        self.touched = clock.now()
        let fm = FileManager.default
        try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: path.path) { try fm.removeItem(at: path) }
        guard fm.createFile(atPath: path.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forUpdating: path)
    }

    func setCompletion(_ handler: @escaping @Sendable (CachePartFile) -> Void) {
        lock.withLock { completion = handler }
    }

    /// Writes bytes at `offset` (clipped to `total`). Returns true exactly once, for the write that completed the file.
    @discardableResult
    public func write(_ data: Data, at offset: Int64) -> Bool {
        guard offset >= 0, offset < total, !data.isEmpty else { return false }
        let n = Int(min(Int64(data.count), total - offset))
        let completedNow: Bool = lock.withLock {
            touched = clock.now()
            guard let handle, !part.done else { return false }
            do {
                try handle.seek(toOffset: UInt64(offset))
                try handle.write(contentsOf: n == data.count ? data : data.prefix(n))
            } catch {
                return false
            }
            return part.add(offset, offset + Int64(n))
        }
        if completedNow {
            let handler = lock.withLock { completion }
            handler?(self)
        }
        return completedNow
    }

    /// The bytes present from `offset` on, at most `maxLength`; nil when `offset` is in a gap.
    public func read(at offset: Int64, maxLength: Int) -> Data? {
        lock.withLock {
            let avail = part.available(from: offset)
            guard avail > 0, maxLength > 0, let handle else { return nil }
            let n = Int(min(avail, Int64(maxLength)))
            do {
                try handle.seek(toOffset: UInt64(offset))
                return try handle.read(upToCount: n)
            } catch {
                return nil
            }
        }
    }

    public func available(from offset: Int64) -> Int64 { lock.withLock { part.available(from: offset) } }
    public var ranges: [Range<Int64>] { lock.withLock { part.ranges } }
    public var isComplete: Bool { lock.withLock { part.done } }
    public var receivedBytes: Int64 { lock.withLock { part.receivedBytes } }
    /// Where the bytes are now (the `.part` path, or the finished file after `finish`).
    public var currentURL: URL { lock.withLock { finishedURL ?? path } }
    /// The finished, playable `.m4a` (cache entry or temporary copy), nil until complete and moved.
    public var completedURL: URL? { lock.withLock { finishedURL } }
    var lastTouched: Date { lock.withLock { touched } }

    func touch(_ now: Date) { lock.withLock { touched = now } }

    /// Moves the finished bytes to `destination` (an open handle keeps working across the rename).
    func moveFinished(to destination: URL) throws {
        try lock.withLock {
            let fm = FileManager.default
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try handle?.synchronize()
            try fm.moveItem(at: path, to: destination)
            finishedURL = destination
            path = destination
        }
    }

    func close() {
        lock.withLock {
            try? handle?.close()
            handle = nil
        }
    }

    /// Closes and deletes whatever file this part currently has.
    func discard() {
        let url: URL = lock.withLock {
            try? handle?.close()
            handle = nil
            return finishedURL ?? path
        }
        try? FileManager.default.removeItem(at: url)
    }
}
