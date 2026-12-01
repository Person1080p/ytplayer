import Foundation
import YTPCore

/// The audio cache sync planner (pure functions, docs/SYNC.md §7.3) and executor.
public enum CachePlanner {
    /// Server files to fetch: newest first, skipping ids already local (either directory), as the greedy prefix whose
    /// cumulative bytes fit the cap.
    public static func desiredDownloads(listing: [CacheListing.File], local: [LocalCacheFile], capBytes: Int64) -> [CacheListing.File] {
        let have = Set(local.map(\.videoId))
        var total: Int64 = 0
        var out: [CacheListing.File] = []
        for f in listing.sorted(by: { $0.mtime > $1.mtime }) where !have.contains(f.videoId) {
            if total + f.bytes > capBytes { break }
            total += f.bytes
            out.append(f)
        }
        return out
    }

    /// Pinned files to delete (oldest first, never one in `desired`) so that `pinnedBytes + incoming <= cap`.
    /// nil when even evicting everything allowed doesn't make room.
    public static func evictions(pinned: [LocalCacheFile], desired: Set<String>, incoming: Int64, capBytes: Int64) -> [LocalCacheFile]? {
        var used = pinned.reduce(Int64(0)) { $0 + $1.bytes }
        if used + incoming <= capBytes { return [] }
        var out: [LocalCacheFile] = []
        for f in pinned.filter({ !desired.contains($0.videoId) }).sorted(by: { $0.modified < $1.modified }) {
            out.append(f); used -= f.bytes
            if used + incoming <= capBytes { return out }
        }
        return nil
    }

    /// "Downloaded N of M songs": the songs this phone aims to hold (newest first, the greedy prefix within the cap; every
    /// listed song with No limit) and how many of those are already on the phone (pinned or a play copy).
    public static func progress(listing: [CacheListing.File], local: [LocalCacheFile], capBytes: Int64?) -> CacheDownloadProgress {
        let have = Set(local.map(\.videoId))
        var p = CacheDownloadProgress(serverFiles: listing.count)
        for f in listing.sorted(by: { $0.mtime > $1.mtime }) {
            if let cap = capBytes, p.targetBytes + f.bytes > cap { break }
            p.targetFiles += 1; p.targetBytes += f.bytes
            if have.contains(f.videoId) { p.haveFiles += 1; p.haveBytes += f.bytes }
        }
        return p
    }

    public struct UploadRecord: Sendable { public var status: String; public var attempts: Int }

    /// Root `.m4a` play copies the server lacks, newest first. Pinned (server-originated) files are never candidates.
    public static func uploadCandidates(local: [LocalCacheFile], serverIds: Set<String>, records: [String: UploadRecord], maxBytes: Int64,
                                        retentionHours: Int, now: Int, limit: Int = 20) -> [LocalCacheFile] {
        guard retentionHours != 0 else { return [] }
        let done: Set<String> = ["stored", "exists", "rejected"]
        return local.filter { f in
            guard !f.pinned, f.url.pathExtension.lowercased() == "m4a", MediaID.isYouTubeId(f.videoId), !serverIds.contains(f.videoId),
                  f.bytes <= maxBytes, f.bytes > 0 else { return false }
            if retentionHours > 0, f.modified + retentionHours * 3600 < now { return false }
            if let r = records[f.videoId] {
                if done.contains(r.status) { return false }
                if r.status == "failed", r.attempts >= 3 { return false }
            }
            return true
        }
        .sorted { $0.modified > $1.modified }
        .prefix(limit).map { $0 }
    }

    /// "Artist - Title [id]" listing name → a safe local `…[videoId].mp3`.
    public static func pinnedFileName(listingName: String, videoId: String) -> String {
        var stem = listingName
        if stem.lowercased().hasSuffix(".mp3") { stem.removeLast(4) }
        stem = safeName(stem)
        if !stem.hasSuffix("[\(videoId)]") { stem = "[\(videoId)]" }
        return stem + ".mp3"
    }

    static func safeName(_ s: String) -> String {
        var out = ""
        for c in s.unicodeScalars {
            switch c {
            case "/", "\\", "|": out.append("-")
            case ":": out.append(" -")
            case "\"": out.append("'")
            case "<", ">", "?", "*": continue
            default:
                if c.properties.generalCategory == .control { continue }
                out.unicodeScalars.append(c)
            }
        }
        var t = Substring(out.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "))
        while let f = t.first, f == "." || f == " " { t = t.dropFirst() }
        while let l = t.last, l == "." || l == " " { t = t.dropLast() }
        return String(t)
    }

    /// An MP3 starts with an ID3 tag or an MPEG frame sync (0xFF 0xE0 mask).
    public static func looksLikeMP3(_ head: Data) -> Bool {
        let b = [UInt8](head.prefix(3))
        if b.count >= 3, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 { return true }
        return b.count >= 2 && b[0] == 0xFF && (b[1] & 0xE0) == 0xE0
    }
}

/// Download progress of the server's cached songs, for Settings → Server & sync → Offline songs.
public struct CacheDownloadProgress: Sendable, Equatable {
    public var serverFiles = 0
    public var targetFiles = 0
    public var targetBytes: Int64 = 0
    public var haveFiles = 0
    public var haveBytes: Int64 = 0
    /// Downloads are paused because the phone is below `ServerSettings.freeSpaceFloorBytes`.
    public var pausedForSpace = false
    public var downloading = false
    public init(serverFiles: Int = 0, targetFiles: Int = 0, targetBytes: Int64 = 0, haveFiles: Int = 0, haveBytes: Int64 = 0,
                pausedForSpace: Bool = false, downloading: Bool = false) {
        self.serverFiles = serverFiles; self.targetFiles = targetFiles; self.targetBytes = targetBytes
        self.haveFiles = haveFiles; self.haveBytes = haveBytes; self.pausedForSpace = pausedForSpace; self.downloading = downloading
    }
}

/// Free space on the volume that holds the audio cache (nil = unknown, never blocks).
public protocol FreeSpaceProviding: Sendable {
    func availableBytes() -> Int64?
}

/// `volumeAvailableCapacityForImportantUsage` on Apple platforms (what iOS would free up for a user-requested
/// download), the plain available capacity elsewhere.
public struct SystemFreeSpace: FreeSpaceProviding {
    public let directory: URL
    public init(directory: URL = URL(fileURLWithPath: NSHomeDirectory())) { self.directory = directory }
    public func availableBytes() -> Int64? {
        #if canImport(Darwin)
        if let v = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage {
            return v
        }
        #endif
        return (try? directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).flatMap { $0 }.map(Int64.init)
    }
}

/// Executes cache sync after a data sync run.
struct CacheSync: Sendable {
    let db: SQLiteDatabase
    let settings: ServerSettings
    let kv: any KeyValueStore
    let client: SyncClient
    let cache: any AudioCacheSyncing
    let transfer: any CacheTransferring
    let network: any NetworkConditions
    let clock: any Clock
    let changes: ChangeBroadcaster
    let tracks: any TrackStore
    var freeSpace: any FreeSpaceProviding = SystemFreeSpace()
    /// Called as soon as the listing is in, so Settings can show "N of M" while downloads run.
    var onListing: @Sendable (CacheListing) async -> Void = { _ in }

    static let maxDownloadsPerRun = 50

    struct Outcome: Sendable {
        var listing: CacheListing?
        var uploadsBlocked: String?
        /// The per-run download limit was hit with more to fetch: the service runs again right away.
        var moreToDownload = false
        /// Stopped at the free-space floor; nil = downloads didn't run this time.
        var lowSpace: Bool?
    }

    /// `allowStart`: false in background refreshes (no new transfers).
    func run(base: String, info: SyncInfo, allowStart: Bool) async -> Outcome {
        var outcome = Outcome()
        let wantDown = settings.cacheDownload, wantUp = settings.cacheUpload
        guard info.cache?.available ?? true else { outcome.uploadsBlocked = "ffmpeg isn't available on the server"; return outcome }
        guard let listing = try? await client.cacheListing(base: base) else { return outcome }
        outcome.listing = listing
        await onListing(listing)
        if !listing.uploads { outcome.uploadsBlocked = Self.uploadReason(listing, info) }
        guard allowStart, wantDown || wantUp else { return outcome }
        guard await network.isUnmetered else { return outcome }
        if wantDown {
            let r = await download(base: base, listing: listing)
            outcome.moreToDownload = r.more
            outcome.lowSpace = r.lowSpace
        }
        if wantUp, listing.uploads { outcome.uploadsBlocked = await upload(base: base, listing: listing) }
        return outcome
    }

    static func uploadReason(_ l: CacheListing, _ info: SyncInfo) -> String {
        if !info.accessTokenConfigured { return "the server has no access token" }
        if l.hours == 0 { return "its cache is turned off" }
        return "uploads are disabled on the server"
    }

    // MARK: Download

    /// Newest first within the cap (all of them with No limit), at most `maxDownloadsPerRun`, Wi-Fi only, and never
    /// below the free-space floor.
    func download(base: String, listing: CacheListing) async -> (more: Bool, lowSpace: Bool) {
        let local = await cache.syncInventory()
        let cap = settings.cacheCapBytes ?? Int64.max
        let desired = CachePlanner.desiredDownloads(listing: listing.files, local: local, capBytes: cap)
        let desiredIds = Set(desired.map(\.videoId))
        var pinned = local.filter(\.pinned)
        var done = 0
        for file in desired {
            if done >= Self.maxDownloadsPerRun { return (true, false) }
            if Task.isCancelled { break }
            guard await network.isUnmetered else { break }
            if let free = freeSpace.availableBytes(), free - file.bytes < ServerSettings.freeSpaceFloorBytes {
                Log.info("cache download paused: \(free) bytes free")
                return (false, true)
            }
            guard let evict = CachePlanner.evictions(pinned: pinned, desired: desiredIds, incoming: file.bytes, capBytes: cap) else { break }
            if !evict.isEmpty {
                await cache.removePinned(Set(evict.map(\.videoId)))
                let gone = Set(evict.map(\.videoId))
                pinned.removeAll { gone.contains($0.videoId) }
            }
            guard MediaID.isCacheId(file.videoId), let req = try? client.cacheDownloadRequest(base: base, videoId: file.videoId) else { continue }
            do {
                let tmp = try await transfer.download(req, expectedBytes: file.bytes)
                let url = try await Self.verifyAndAdopt(tmp, file: file, cache: cache)
                done += 1
                pinned.append(LocalCacheFile(videoId: file.videoId, url: url, bytes: file.bytes, modified: clock.unixNow(), pinned: true))
                changes.publish(.audioCache)
            } catch is CancellationError {
                break
            } catch {
                Log.warn("cache download of \(file.videoId) failed: \(YTPError.wrap(error).message)")
            }
        }
        return (false, false)
    }

    /// Size and magic bytes must match before a file is adopted (also used for background-session inbox files).
    static func verifyAndAdopt(_ tmp: URL, file: CacheListing.File, cache: any AudioCacheSyncing) async throws -> URL {
        let size = (try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size] as? NSNumber)??.int64Value ?? -1
        let head = (try? FileHandle(forReadingFrom: tmp)).flatMap { h -> Data? in defer { try? h.close() }; return try? h.read(upToCount: 4) } ?? Data()
        guard size == file.bytes, CachePlanner.looksLikeMP3(head) else {
            try? FileManager.default.removeItem(at: tmp)
            throw YTPError.badRequest("downloaded file for \(file.videoId) failed verification")
        }
        return try await cache.adoptPinned(videoId: file.videoId, from: tmp,
                                           fileName: CachePlanner.pinnedFileName(listingName: file.name, videoId: file.videoId))
    }

    // MARK: Upload

    /// Returns a "blocked" reason when the server says stop for good, else nil.
    func upload(base: String, listing: CacheListing) async -> String? {
        let local = await cache.syncInventory()
        var records: [String: CachePlanner.UploadRecord] = [:]
        for r in (try? db.query("SELECT video_id, status, attempts FROM sync_cache_uploads")) ?? [] {
            if let id = r[0].text { records[id] = .init(status: r[1].text ?? "", attempts: Int(r[2].int ?? 0)) }
        }
        let hours = kv.int(SettingsKey.audioCacheHours) ?? 3
        let candidates = CachePlanner.uploadCandidates(local: local, serverIds: Set(listing.files.map(\.videoId)), records: records,
                                                       maxBytes: listing.maxUploadBytes, retentionHours: hours, now: clock.unixNow())
        var blocked: String?
        for f in candidates {
            if Task.isCancelled { break }
            guard await network.isUnmetered else { break }
            guard let sha = try? StreamingSHA256.hexOfFile(f.url),
                  let req = try? client.cacheUploadRequest(base: base, videoId: f.videoId, sha256: sha, track: tracks.track(f.videoId)) else { continue }
            let attempts = (records[f.videoId]?.attempts ?? 0) + 1
            do {
                let resp = try await transfer.upload(req, file: f.url)
                switch resp.status {
                case 201: record(f, "stored", attempts, nil)
                case 200: record(f, "exists", attempts, nil)
                case 400, 413:
                    record(f, "rejected", attempts, String(resp.text.prefix(200)))
                case 429:
                    return nil
                case 412, 507:
                    blocked = resp.status == 507 ? "the server's cache is full" : "the server doesn't accept uploads"
                    return blocked
                default: record(f, "failed", attempts, "HTTP \(resp.status)")
                }
            } catch is CancellationError {
                break
            } catch {
                record(f, "failed", attempts, YTPError.wrap(error).message)
            }
        }
        return blocked
    }

    private func record(_ f: LocalCacheFile, _ status: String, _ attempts: Int, _ error: String?) {
        _ = try? db.execute("""
            INSERT INTO sync_cache_uploads(video_id,status,attempts,bytes,at,error) VALUES(?1,?2,?3,?4,?5,?6)
            ON CONFLICT(video_id) DO UPDATE SET status=excluded.status, attempts=excluded.attempts, bytes=excluded.bytes, at=excluded.at, error=excluded.error
            """, [f.videoId, status, attempts, f.bytes, clock.unixNow(), error])
    }
}

extension MediaID {
    /// `[A-Za-z0-9_-]{1,64}`: ids the server may list as cached (they become file names).
    static func isCacheId(_ id: String) -> Bool { EntityCodec.validId(id) }
}
