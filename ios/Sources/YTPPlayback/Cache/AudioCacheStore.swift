import Foundation
import YTPCore

/// The on-device audio cache (spec-playback 3.4): `Artist - Title [videoId].m4a` originals in
/// `AppPaths.audioCache` (`Documents/Cache`, visible in Files, excluded from backup), songs synced from the server in
/// its `Synced/` folder, `.part` sparse files with `CachePart` range tracking in the hidden `.parts/` folder,
/// retention from `prefs.audio_cache_hours` (grace 30 min, parts 1 h idle), purge, 200 MiB guard,
/// never purging the current/next item's file.
public actor AudioCacheStore: AudioCacheService {
    let directory: URL
    /// The pre-Documents location (`Application Support/YTP/audio-cache`); its files are moved into `directory` once.
    let legacyDirectory: URL?
    let settings: any KeyValueStore
    let clock: any Clock
    private var protected: Set<String> = []

    struct Entry: Hashable { var url: URL; var modified: Date; var bytes: Int64 }
    private var entries: [String: Entry] = [:]
    /// Songs downloaded from the server (`pinned/`): always fresh, never purged or cleared (docs/SYNC.md 7.1).
    private var pinnedEntries: [String: Entry] = [:]
    private var scanned = false
    private var parts: [String: CachePartFile] = [:]
    private var onChange: (@Sendable () -> Void)?
    private var pinnedProvider: (@Sendable () -> Set<String>)?

    /// Temporary buffers (cache off, lower quality, download-then-play) live here.
    var tempDirectory: URL { directory.appendingPathComponent(CacheNaming.tempDirectoryName, isDirectory: true) }
    /// Half-downloaded cache copies: hidden, so Files only ever shows finished songs.
    var partsDirectory: URL { directory.appendingPathComponent(CacheNaming.partsDirectoryName, isDirectory: true) }

    public init(directory: URL, legacyDirectory: URL? = nil, settings: any KeyValueStore, clock: any Clock = SystemClock()) {
        self.directory = directory
        self.legacyDirectory = legacyDirectory
        self.settings = settings
        self.clock = clock
    }

    /// Called after a copy is finished, purged or cleared (the engine publishes `.audioCache`).
    public func setOnChange(_ handler: (@Sendable () -> Void)?) { onChange = handler }

    /// Supplies videoIds explicitly downloaded/pinned by the user so `purge()` and `clear()` never evict them.
    public func setPinnedProvider(_ provider: (@Sendable () -> Set<String>)?) { pinnedProvider = provider }

    private func userPinnedIDs() -> Set<String> { pinnedProvider?() ?? [] }

    public var retention: CacheRetention {
        CacheRetention(hours: settings.int(SettingsKey.audioCacheHours) ?? CacheRetention.defaultHours)
    }

    // MARK: AudioCacheService

    public func stats() async -> AudioCacheStats {
        rescan()   // the user may have added or deleted files in Files
        let ytEntries = entries.filter { MediaID.isYouTubeId($0.key) && CacheNaming.isYouTubeCacheFile($0.value.url.lastPathComponent) }
        let bytes = ytEntries.values.reduce(Int64(0)) { $0 + $1.bytes }
        return AudioCacheStats(available: true, hours: retention.hours, files: ytEntries.count, bytes: bytes)
    }

    public func freshVideoIDs() async -> Set<String> {
        scanIfNeeded()
        pruneMissing()
        let r = retention
        let now = clock.now()
        let userPinned = userPinnedIDs()
        return Set(entries.filter { userPinned.contains($0.key) || r.isFresh(age: now.timeIntervalSince($0.value.modified)) }.keys).union(pinnedEntries.keys)
    }

    /// All videoIds currently present on disk in the cache (root entries and server-synced `Synced/` entries).
    public func cachedVideoIDs() async -> Set<String> {
        scanIfNeeded()
        pruneMissing()
        return Set(entries.keys).union(pinnedEntries.keys)
    }

    /// All audio files currently stored on disk in the cache (root entries + server-synced `Synced/` entries).
    public func allCachedEntries() async -> [(videoId: String, url: URL)] {
        scanIfNeeded()
        pruneMissing()
        var seen: Set<String> = []
        var result: [(videoId: String, url: URL)] = []
        result.reserveCapacity(entries.count + pinnedEntries.count)
        for (id, e) in entries {
            seen.insert(id)
            result.append((videoId: id, url: e.url))
        }
        for (id, e) in pinnedEntries where !seen.contains(id) {
            result.append((videoId: id, url: e.url))
        }
        result.sort { $0.videoId < $1.videoId }
        return result
    }

    /// Total bytes across all cached audio files (root cache + server-synced entries).
    public func totalSizeBytes() async -> Int64 {
        scanIfNeeded()
        pruneMissing()
        let rootBytes = entries.values.reduce(Int64(0)) { $0 + $1.bytes }
        let syncedBytes = pinnedEntries.values.reduce(Int64(0)) { $0 + $1.bytes }
        return rootBytes + syncedBytes
    }

    /// Bytes occupied by a specific subset of cached videoIds (e.g. explicitly downloaded tracks).
    public func sizeBytes(for videoIds: Set<String>) async -> Int64 {
        scanIfNeeded()
        pruneMissing()
        var total: Int64 = 0
        for id in videoIds {
            if let e = entries[id] { total += e.bytes }
            else if let p = pinnedEntries[id] { total += p.bytes }
        }
        return total
    }

    /// Removes the cached file (and any in-progress part) for a single videoId.
    public func remove(videoId: String) async {
        scanIfNeeded()
        let fm = FileManager.default
        var changed = false
        if let e = entries.removeValue(forKey: videoId) {
            try? fm.removeItem(at: e.url)
            changed = true
        }
        if let part = parts.removeValue(forKey: videoId) {
            part.discard()
            changed = true
        }
        if changed { onChange?() }
    }

    /// Moves a completed explicit download into the cache root and indexes it, regardless of auto-cache retention.
    @discardableResult
    public func storeDownloaded(videoId: String, from sourceURL: URL, artist: String?, title: String?,
                                fileExtension: String = CacheNaming.fileExtension) async throws -> URL {
        guard MediaID.isValidAnyId(videoId) else {
            throw YTPError.badRequest("invalid video id for download")
        }
        scanIfNeeded()
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.excludeFromBackup(directory)
        let ext = fileExtension.lowercased() == CacheNaming.serverExtension
            ? CacheNaming.serverExtension
            : CacheNaming.fileExtension
        let stem = CacheNaming.fileStem(videoId: videoId, artist: artist, title: title)
        let dest = directory.appendingPathComponent("\(stem).\(ext)")
        if let old = entries[videoId], old.url != dest { try? fm.removeItem(at: old.url) }
        if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
        try fm.moveItem(at: sourceURL, to: dest)
        if ext == CacheNaming.fileExtension {
            Mp4FileRepair.repair(dest)
        }
        let now = clock.now()
        try? fm.setAttributes([.modificationDate: now], ofItemAtPath: dest.path)
        Self.excludeFromBackup(dest)
        let bytes = ((try? fm.attributesOfItem(atPath: dest.path))?[.size] as? NSNumber)?.int64Value ?? 0
        entries[videoId] = Entry(url: dest, modified: now, bytes: bytes)
        Log.info("audio cache: stored explicit download \(dest.lastPathComponent)")
        onChange?()
        return dest
    }

    public func purge() async {
        scanIfNeeded()
        let r = retention
        let now = clock.now()
        let fm = FileManager.default
        let keepIds = protected.union(userPinnedIDs())
        var changed = false
        // In-memory part records untouched for an hour are dropped (not the protected/pinned ones).
        for (id, part) in parts where !keepIds.contains(id) && CacheRetention.shouldDeletePart(idle: now.timeIntervalSince(part.lastTouched)) {
            if part.persistent && !part.isComplete { part.close() } else if !part.persistent { part.discard() } else { part.close() }
            parts[id] = nil
        }
        let activePaths = Set(parts.values.map { $0.currentURL.standardizedFileURL.path })
        for dir in [directory, partsDirectory, tempDirectory] {
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names {
                let url = dir.appendingPathComponent(name)
                if activePaths.contains(url.standardizedFileURL.path) { continue }
                guard let modified = Self.modificationDate(url) else { continue }
                let age = now.timeIntervalSince(modified)
                if dir == directory, let id = CacheNaming.youtubeVideoId(fileName: name) {
                    if keepIds.contains(id) { continue }
                    if r.shouldDelete(age: age), (try? fm.removeItem(at: url)) != nil {
                        if entries[id]?.url.lastPathComponent == name { entries[id] = nil }
                        changed = true
                    }
                } else if name.hasSuffix(".part") || name.hasSuffix(".tmp") || dir != directory {
                    if dir == directory {
                        guard let id = Self.partVideoId(name), MediaID.isYouTubeId(id) else { continue }
                        if keepIds.contains(id) { continue }
                    } else if let id = Self.partVideoId(name), keepIds.contains(id) {
                        continue
                    }
                    if CacheRetention.shouldDeletePart(idle: age) { try? fm.removeItem(at: url) }
                }
            }
        }
        if changed { onChange?() }
    }

    public func clear() async {
        scanIfNeeded()
        let fm = FileManager.default
        let keepIds = protected.union(userPinnedIDs())
        for (id, e) in entries where !keepIds.contains(id) {
            guard MediaID.isYouTubeId(id), CacheNaming.isYouTubeCacheFile(e.url.lastPathComponent) else { continue }
            try? fm.removeItem(at: e.url)
            entries[id] = nil
        }
        for (id, part) in parts where !keepIds.contains(id) {
            guard MediaID.isYouTubeId(id) else { continue }
            part.discard()
            parts[id] = nil
        }
        for dir in [directory, partsDirectory] {
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names where name.hasSuffix(".part") || name.hasSuffix(".tmp") {
                guard let id = Self.partVideoId(name), MediaID.isYouTubeId(id) else { continue }
                if keepIds.contains(id) { continue }
                try? fm.removeItem(at: dir.appendingPathComponent(name))
            }
        }
        onChange?()
    }

    // MARK: engine API

    /// File URL of a fresh cached copy for `videoId` allowed at `budgetKbps` (`cache_ok`), nil otherwise.
    public func freshFile(for videoId: String, budgetKbps: Int?) -> URL? {
        scanIfNeeded()
        let userPinned = userPinnedIDs().contains(videoId)
        if let e = entries[videoId],
           userPinned || (CacheRetention.cacheOK(budgetKbps: budgetKbps) && retention.isFresh(age: clock.now().timeIntervalSince(e.modified))) {
            if FileManager.default.fileExists(atPath: e.url.path) { return e.url }
            entries[videoId] = nil
        }
        // A copy synced from the server is always offered; the phone's own original (above) wins when both exist.
        if let p = pinnedEntries[videoId] {
            if FileManager.default.fileExists(atPath: p.url.path) { return p.url }
            pinnedEntries[videoId] = nil
        }
        return nil
    }

    /// Whether a fresh copy exists (`peek`).
    public func isFresh(_ videoId: String) -> Bool { freshFile(for: videoId, budgetKbps: nil) != nil }

    /// The engine marks the files backing the current/next items so purge never deletes them.
    public func setProtected(_ videoIds: Set<String>) { protected = videoIds }

    /// The part file the downloader fills for a stream: reused when one for the same file size exists, otherwise new.
    /// `persist` asks for a cache copy (High level only); it is dropped when the cache is off, the file is too big or a
    /// fresh copy already exists, and the part is then a temporary buffer.
    public func openPart(videoId: String, total: Int64, artist: String?, title: String?, persist: Bool) -> CachePartFile? {
        guard total > 0, MediaID.isValidAnyId(videoId) else { return nil }
        scanIfNeeded()
        let keep = persist && retention.mayCache(total: total) && !isFresh(videoId)
        if let existing = parts[videoId], existing.total == total, existing.persistent == keep,
           existing.isComplete || FileManager.default.fileExists(atPath: existing.currentURL.path) {
            existing.touch(clock.now())
            return existing
        }
        if let old = parts[videoId] {
            if old.persistent { old.close() } else { old.discard() }
        }
        let path = keep
            ? partsDirectory.appendingPathComponent(CacheNaming.partName(videoId: videoId, artist: artist, title: title, total: total))
            : tempDirectory.appendingPathComponent("\(videoId).\(total).part")
        guard let part = try? CachePartFile(videoId: videoId, total: total, path: path, persistent: keep,
                                            artist: artist, title: title, clock: clock)
        else { return nil }
        part.setCompletion { [weak self] p in
            guard let self else { return }
            Task { await self.finish(p) }
        }
        parts[videoId] = part
        return part
    }

    /// The engine no longer needs this stream (not current/next): temporary buffers are deleted, cache parts kept
    /// (their bytes still count toward the copy) until they go idle.
    public func release(videoId: String) {
        guard let part = parts[videoId], !protected.contains(videoId) else { return }
        if !part.persistent {
            part.discard()
            parts[videoId] = nil
        }
    }

    /// The playable `.m4a` of a completed part (finishing it now if the completion hasn't run yet); nil if incomplete.
    public func finalize(_ part: CachePartFile) -> URL? {
        guard part.isComplete else { return nil }
        if part.completedURL == nil { finish(part) }
        return part.completedURL
    }

    /// A completed part becomes a cache entry (persistent) or a temporary playable `.m4a`.
    func finish(_ part: CachePartFile) {
        guard part.completedURL == nil, parts[part.videoId] === part else { return }
        let fm = FileManager.default
        if part.persistent && retention.enabled {
            let dest = directory.appendingPathComponent(CacheNaming.fileName(videoId: part.videoId, artist: part.artist, title: part.title))
            do {
                try part.moveFinished(to: dest)
                // The copy carries the length fix (same size, see Mp4HeaderFix), so it plays right from the file.
                Mp4FileRepair.repair(dest)
                let now = clock.now()
                try? fm.setAttributes([.modificationDate: now], ofItemAtPath: dest.path)
                Self.excludeFromBackup(dest)
                if let old = entries[part.videoId], old.url != dest { try? fm.removeItem(at: old.url) }
                entries[part.videoId] = Entry(url: dest, modified: now, bytes: part.total)
                Log.info("audio cache: saved \(dest.lastPathComponent)")
                onChange?()
            } catch {
                Log.warn("audio cache: couldn't finish \(part.videoId): \(error)")
            }
        } else {
            let dest = tempDirectory.appendingPathComponent("\(part.videoId).\(part.total).m4a")
            if (try? part.moveFinished(to: dest)) != nil { Mp4FileRepair.repair(dest) }
        }
    }

    // MARK: index

    private func scanIfNeeded() {
        guard !scanned else { return }
        scanned = true
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.excludeFromBackup(directory)
        if let legacyDirectory { CacheMigration.migrate(from: legacyDirectory, to: directory) }
        scanPinned()
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return }
        for url in urls {
            let name = url.lastPathComponent
            guard let id = CacheNaming.cachedId(fileName: name), Self.isKnownCacheId(id) else { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  let modified = values.contentModificationDate else { continue }
            let bytes = Int64(values.fileSize ?? 0)
            if let existing = entries[id], existing.modified >= modified { continue }
            entries[id] = Entry(url: url, modified: modified, bytes: bytes)
        }
    }

    /// True for canonical YTP track IDs (YouTube 11-char IDs and prefixed library/song IDs),
    /// rejecting arbitrary bracketed words in user music files like `[Remix].m4a` or `[2024].mp3`.
    private static func isKnownCacheId(_ id: String) -> Bool {
        MediaID.isYouTubeId(id)
            || MediaID.isPlexId(id)
            || MediaID.isJellyfinId(id)
            || MediaID.isSpotifyId(id)
            || MediaID.isSongId(id)
            || MediaID.isLocalId(id)
    }

    /// Re-reads the directory (tests, or after files changed behind the store's back).
    public func rescan() {
        scanned = false
        entries = [:]
        pinnedEntries = [:]
        scanIfNeeded()
    }

    /// Forgets entries whose file the user deleted in Files.
    private func pruneMissing() {
        let fm = FileManager.default
        for (id, e) in entries where !fm.fileExists(atPath: e.url.path) { entries[id] = nil }
        for (id, e) in pinnedEntries where !fm.fileExists(atPath: e.url.path) { pinnedEntries[id] = nil }
    }

    static func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// `… [id].<total>.part` or `<id>.<total>.part` / `.m4a` in the temp dir.
    static func partVideoId(_ name: String) -> String? {
        if let open = name.lastIndex(of: "["), let close = name.lastIndex(of: "]"), open < close {
            return String(name[name.index(after: open)..<close])
        }
        return name.split(separator: ".").first.map(String.init)
    }

    static func excludeFromBackup(_ url: URL) {
        #if os(iOS) || os(macOS)
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? u.setResourceValues(values)
        #endif
    }

    private var pinnedDirectory: URL { directory.appendingPathComponent(CacheNaming.pinnedDirectoryName, isDirectory: true) }

    private func scanPinned() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fm.contentsOfDirectory(at: pinnedDirectory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return }
        for url in urls {
            let name = url.lastPathComponent
            guard let id = CacheNaming.cachedId(fileName: name), Self.isKnownCacheId(id) else { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  let modified = values.contentModificationDate else { continue }
            pinnedEntries[id] = Entry(url: url, modified: modified, bytes: Int64(values.fileSize ?? 0))
        }
    }
}

// MARK: - Server cache sync (docs/SYNC.md 7)

extension AudioCacheStore: AudioCacheSyncing {
    public func syncInventory() async -> [LocalCacheFile] {
        scanIfNeeded()
        func file(_ id: String, _ e: Entry, pinned: Bool) -> LocalCacheFile {
            LocalCacheFile(videoId: id, url: e.url, bytes: e.bytes, modified: Int(e.modified.timeIntervalSince1970), pinned: pinned)
        }
        return entries.map { file($0.key, $0.value, pinned: false) } + pinnedEntries.map { file($0.key, $0.value, pinned: true) }
    }

    public func adoptPinned(videoId: String, from file: URL, fileName: String) async throws -> URL {
        scanIfNeeded()
        let fm = FileManager.default
        guard !fileName.contains("/"), CacheNaming.cachedId(fileName: fileName) == videoId else {
            throw YTPError.badRequest("not a valid cache file name")
        }
        try fm.createDirectory(at: pinnedDirectory, withIntermediateDirectories: true)
        Self.excludeFromBackup(pinnedDirectory)
        let dest = pinnedDirectory.appendingPathComponent(fileName)
        if let old = pinnedEntries[videoId], old.url != dest { try? fm.removeItem(at: old.url) }
        try? fm.removeItem(at: dest)
        try fm.moveItem(at: file, to: dest)
        let now = clock.now()
        try? fm.setAttributes([.modificationDate: now], ofItemAtPath: dest.path)
        Self.excludeFromBackup(dest)
        let bytes = ((try? fm.attributesOfItem(atPath: dest.path))?[.size] as? NSNumber)?.int64Value ?? 0
        pinnedEntries[videoId] = Entry(url: dest, modified: now, bytes: bytes)
        onChange?()
        return dest
    }

    public func removePinned(_ videoIds: Set<String>?) async {
        scanIfNeeded()
        for (id, e) in pinnedEntries where videoIds == nil || videoIds!.contains(id) {
            try? FileManager.default.removeItem(at: e.url)
            pinnedEntries[id] = nil
        }
        onChange?()
    }

    public func pinnedStats() async -> (files: Int, bytes: Int64) {
        scanIfNeeded()
        return (pinnedEntries.count, pinnedEntries.values.reduce(0) { $0 + $1.bytes })
    }
}
