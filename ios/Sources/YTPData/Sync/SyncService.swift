import Foundation
import YTPCore

public enum SyncTrigger: Sendable, Equatable {
    case launch, resume, network, periodic, dataChange, manual
    /// BGAppRefresh: probe and sync, no new cache transfers.
    case background
}

/// Two-way sync with the YTP server (docs/SYNC.md §4.1). One actor: only one probe and one sync run at a time;
/// requests made meanwhile coalesce into one follow-up run.
public actor SyncService {
    let store: DataStore
    let kv: any KeyValueStore
    let secrets: any SecretStore
    let http: any HTTPTransport
    let clock: any Clock
    let random: any RandomSource
    let changes: ChangeBroadcaster
    let cache: any AudioCacheSyncing
    let transfer: any CacheTransferring
    let network: any NetworkConditions
    let inboxDirectory: URL?
    let freeSpace: any FreeSpaceProviding

    let settings: ServerSettings
    let monitor: ServerMonitor
    let index: SyncStore
    let codec: EntityCodec

    private var status = SyncStatus()
    private var running = false
    private var rerun = false
    private var paused = false
    private var foreground = true
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var loopTask: Task<Void, Never>?
    private var changeTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var started = false
    private var uploadsBlocked: String?
    private var downloading = false
    private var serverCacheHours: Int?
    private var lastListing: CacheListing?
    private var cacheLowSpace = false

    public init(store: DataStore, settings: any KeyValueStore, secrets: any SecretStore, http: any HTTPTransport, clock: any Clock,
                random: any RandomSource, changes: ChangeBroadcaster, cache: any AudioCacheSyncing, transfer: any CacheTransferring,
                network: any NetworkConditions, inboxDirectory: URL? = nil, freeSpace: (any FreeSpaceProviding)? = nil,
                baseDirectory: URL? = nil) {
        self.store = store; self.kv = settings; self.secrets = secrets; self.http = http; self.clock = clock; self.random = random
        self.changes = changes; self.cache = cache; self.transfer = transfer; self.network = network; self.inboxDirectory = inboxDirectory
        self.freeSpace = freeSpace ?? SystemFreeSpace()   // the app container: the same volume as the audio cache
        let s = ServerSettings(settings: settings, secrets: secrets)
        self.settings = s
        monitor = ServerMonitor(settings: s, http: http, clock: clock, random: random, network: network)
        index = SyncStore(db: store.db)
        codec = EntityCodec(db: store.db, baseDirectory: baseDirectory)
    }

    // MARK: Public API

    /// Adopts finished background downloads, then probes and syncs; keeps probing on the §1.2 schedule.
    public func start() {
        guard !started else { return }
        started = true
        let stream = changes.changes()
        changeTask = Task { [weak self] in
            for await change in stream {
                switch change {
                case .liked, .playlists, .linkedPlaylists, .spotifyPlaylists, .scrobblePlaylists,
                     .history, .scrobbled, .prefs, .playlistMeta, .contentFilters,
                     .followedArtists, .searchHistory, .artwork, .missing, .plex, .jellyfin, .lastfm:
                    await self?.localDataChanged()
                default: break
                }
            }
        }
        loopTask = Task { [weak self] in
            await self?.adoptInbox()
            await self?.cycle(.launch)
            while !Task.isCancelled {
                guard let self else { return }
                let delay = await self.monitor.nextDelay()
                do { try await self.clock.sleep(seconds: delay) } catch { return }
                await self.periodicTick()
            }
        }
    }

    public func stop() {
        loopTask?.cancel(); changeTask?.cancel(); debounceTask?.cancel()
        loopTask = nil; changeTask = nil; debounceTask = nil
        started = false
    }

    public func setForeground(_ on: Bool) { foreground = on }

    public func trigger(_ reason: SyncTrigger) {
        switch reason {
        case .network:
            debounce(seconds: 2, resetBackoff: true) { await self.cycle(.network) }
        case .dataChange:
            debounce(seconds: 10, resetBackoff: false) { await self.cycle(.dataChange) }
        case .resume, .launch, .manual, .periodic, .background:
            Task { [weak self] in
                if reason == .resume { await self?.monitor.resetBackoff() }
                await self?.cycle(reason)
            }
        }
    }

    /// Forced probe plus sync; returns when a run has finished.
    @discardableResult
    public func syncNow() async -> SyncStatus {
        await monitor.resetBackoff()
        if running {
            rerun = true
            await withCheckedContinuation { waiters.append($0) }
        } else {
            await cycle(.manual)
        }
        return await currentStatus()
    }

    public func status() async -> SyncStatus { await currentStatus() }

    /// What the last probe saw for each address (HTTP status or transport error), for the small print in Settings.
    public func lastProbe() -> String? { settings.lastProbe }

    /// "Downloaded N of M songs" for the server's cached songs; nil while downloads are off or no listing was seen yet.
    public func cacheProgress() async -> CacheDownloadProgress? {
        guard settings.cacheDownload, let listing = lastListing else { return nil }
        var p = CachePlanner.progress(listing: listing.files, local: await cache.syncInventory(), capBytes: settings.cacheCapBytes)
        p.pausedForSpace = cacheLowSpace
        p.downloading = downloading
        return p
    }

    private func gotListing(_ l: CacheListing) async {
        lastListing = l
        changes.publish(.sync(await currentStatus()))
    }

    /// The importer pauses sync while it runs (an actor-level flag).
    public func pause() { paused = true }
    public func resume() {
        paused = false
        trigger(.manual)
    }

    /// Clears addresses, token, server id and cursor; local data stays.
    public func forgetServer() async {
        settings.forget()
        await monitor.resetBackoff()
        _ = await monitor.probe()
        status = SyncStatus()
        status = await currentStatus()
        changes.publish(.sync(status))
    }

    /// Called after settings (addresses, token, toggles) changed.
    public func configurationChanged() {
        Task { [weak self] in
            // Bring up the iOS Local Network prompt now, even if a sync run is busy and the probe has to wait.
            await self?.monitor.triggerLocalNetworkPrompt()
            await self?.monitor.resetBackoff()
            await self?.cycle(.manual)
        }
    }

    // MARK: Scheduling

    private func debounce(seconds: Double, resetBackoff: Bool, _ body: @escaping @Sendable () async -> Void) {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            do { try await self?.clock.sleep(seconds: seconds) } catch { return }
            if Task.isCancelled { return }
            if resetBackoff { await self?.monitor.resetBackoff() }
            await body()
        }
    }

    private func localDataChanged() async {
        guard case .reachable = await monitor.state, settings.enabled, index.pendingCount() > 0 else { return }
        trigger(.dataChange)
    }

    private func periodicTick() async {
        guard foreground else { return }
        await cycle(.periodic)
    }

    private func cycle(_ reason: SyncTrigger) async {
        if paused { return }
        if running { rerun = true; return }
        running = true
        repeat {
            rerun = false
            await runOnce(reason)
        } while rerun && !paused && !Task.isCancelled
        running = false
        let w = waiters
        waiters = []
        for c in w { c.resume() }
    }

    // MARK: One run

    private func publish() async {
        status = await currentStatus()
        changes.publish(.sync(status))
    }

    private func currentStatus() async -> SyncStatus {
        var s = status
        s.pending = index.pendingCount()
        s.lastSyncAt = kv.int(SettingsKey.syncLastSyncAt)
        s.lastError = kv.string(SettingsKey.syncLastError)
        let pinned = await cache.pinnedStats()
        s.cache = CacheSyncState(pinnedFiles: pinned.files, pinnedBytes: pinned.bytes, capBytes: settings.cacheCapBytes ?? 0,
                                 downloading: downloading, uploadsBlockedReason: uploadsBlocked, serverCacheHours: serverCacheHours)
        if settings.urls.isEmpty { s.reachability = .notConfigured; s.activeURL = nil }
        return s
    }

    private func runOnce(_ reason: SyncTrigger) async {
        guard settings.enabled else {
            status.syncing = false
            await publish()
            return
        }
        status.reachability = .checking
        let probe = await monitor.probe()
        status.reachability = probe.state
        status.activeURL = probe.url
        guard case .reachable = probe.state, let info = probe.info, let base = probe.url else {
            status.syncing = false
            await publish()
            return
        }
        serverCacheHours = info.cache?.hours
        status.syncing = true
        await publish()
        let client = SyncClient(http: http, deviceId: settings.deviceId(random: random), token: settings.token)
        do {
            try await runSync(client: client, base: base, info: info, allowTransfers: reason != .background)
            kv.set(SettingsKey.syncLastError, nil)
        } catch is CancellationError {
        } catch let e as SyncClientError {
            switch e {
            case .unreachable(let r):
                status.reachability = .unreachable(r); await monitor.markFailed(.unreachable(r))
            case .unauthorized:
                status.reachability = .unauthorized; await monitor.markFailed(.unauthorized)
            case .outdated:
                status.reachability = .outdated; await monitor.markFailed(.outdated)
            default:
                kv.set(SettingsKey.syncLastError, e.summary)
            }
        } catch {
            kv.set(SettingsKey.syncLastError, "sync failed")
            Log.warn("sync failed: \(error)")
        }
        status.syncing = false
        downloading = false
        await publish()
    }

    // MARK: §4.1

    func runSync(client: SyncClient, base: String, info: SyncInfo, allowTransfers: Bool) async throws {
        var reconcile = false
        let storedId = kv.string(SettingsKey.syncServerId)
        var cursor = kv.int(SettingsKey.syncCursor) ?? 0
        if storedId == nil || storedId != info.serverId {
            try store.db.transaction {
                try index.markAllPending()
                _ = try store.db.execute("INSERT INTO settings(key,value) VALUES(?1,'0') ON CONFLICT(key) DO UPDATE SET value='0'", [SettingsKey.syncCursor])
                _ = try store.db.execute("DELETE FROM settings WHERE key=?1", [SettingsKey.syncFirstDone])
                _ = try store.db.execute("INSERT INTO settings(key,value) VALUES(?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                                         [SettingsKey.syncServerId, info.serverId])
            }
            cursor = 0
        } else if info.seq < cursor {
            reconcile = true
            cursor = 0
        }

        var touched = Set<String>()
        var touchedSettings = Set<String>()
        try await pull(client: client, base: base, from: cursor, reconcile: reconcile, touched: &touched, touchedSettings: &touchedSettings)
        try await pushPending(client: client, base: base)
        try await pull(client: client, base: base, from: kv.int(SettingsKey.syncCursor) ?? 0, reconcile: false, touched: &touched, touchedSettings: &touchedSettings)

        kv.set(SettingsKey.syncFirstDone, "1")
        kv.set(SettingsKey.syncLastSyncAt, String(clock.unixNow()))
        index.pruneTombstones(nowMs: Int64(clock.now().timeIntervalSince1970 * 1000) + (Int64(kv.string(SettingsKey.syncClockOffsetMs) ?? "") ?? 0))
        publishChanges(touched, settings: touchedSettings)
        await publish()

        // Credentials (§6)
        if let blocked = CredentialSync.gate(settings: settings, info: info, base: base) {
            status.credentials = blocked
        } else {
            status.credentials = await CredentialSync(db: store.db, kv: kv, secrets: secrets, client: client, changes: changes).run(base: base)
        }

        // Cache (§7)
        var cs = CacheSync(db: store.db, settings: settings, kv: kv, client: client, cache: cache, transfer: transfer,
                           network: network, clock: clock, changes: changes, tracks: store.tracks)
        cs.freeSpace = freeSpace
        cs.onListing = { [weak self] l in await self?.gotListing(l) }
        if allowTransfers, settings.cacheDownload { downloading = true }
        let out = await cs.run(base: base, info: info, allowStart: allowTransfers && foreground)
        downloading = false
        if let l = out.listing { serverCacheHours = l.hours; lastListing = l }
        if let low = out.lowSpace { cacheLowSpace = low }
        uploadsBlocked = out.uploadsBlocked
        // More songs to fetch after a full batch: run again right away (foreground only) instead of waiting 5 minutes.
        if out.moreToDownload, allowTransfers, foreground { rerun = true }
    }

    private func publishChanges(_ entities: Set<String>, settings touchedSettings: Set<String>) {
        var publishedPlaylistMeta = false
        var publishedArtwork = false
        for e in entities.sorted() {
            switch e {
            case "liked": changes.publish(.liked)
            case "playlist":
                changes.publish(.playlists)
                if !publishedPlaylistMeta { publishedPlaylistMeta = true; changes.publish(.playlistMeta) }
            case "playlist_folder", "pin":
                if !publishedPlaylistMeta { publishedPlaylistMeta = true; changes.publish(.playlistMeta) }
            case "linked": changes.publish(.linkedPlaylists)
            case "spotify": changes.publish(.spotifyPlaylists)
            case "scrobble_playlist": changes.publish(.scrobblePlaylists)
            case "history": changes.publish(.history)
            case "content_filter": changes.publish(.contentFilters)
            case "followed_artist", "new_release": changes.publish(.followedArtists)
            case "search_history": changes.publish(.searchHistory)
            case "artwork_override":
                if !publishedArtwork { publishedArtwork = true; changes.publish(.artwork(videoId: "")) }
            case "plex_match": changes.publish(.plex)
            case "source_match": changes.publish(.jellyfin)
            case "missing_audio":
                let rows = (try? store.db.query("SELECT video_id FROM missing_audio")) ?? []
                changes.publish(.missing(Set(rows.compactMap { $0[0].text })))
            case "setting":
                changes.publish(.prefs(SettingsManager(settings: kv, changes: changes).prefs()))
                if touchedSettings.contains(where: { $0.hasPrefix("scrobble.") }) { changes.publish(.lastfm) }
                if touchedSettings.contains(ArtworkSources.settingsKey), !publishedArtwork {
                    publishedArtwork = true
                    changes.publish(.artwork(videoId: ""))
                }
            default: break
            }
        }
    }

    /// Ensures `playlist_folder` applies/pushes before `playlist`, and `playlist` before `pin` (preserving order within tiers).
    private static func entityOrder(_ entity: String) -> Int {
        switch entity {
        case "playlist_folder": return 0
        case "playlist": return 1
        default: return 2
        }
    }

    // MARK: Pull (§4.4, §4.7)

    private func pull(client: SyncClient, base: String, from start: Int, reconcile startReconcile: Bool,
                      touched: inout Set<String>, touchedSettings: inout Set<String>) async throws {
        var cursor = start
        var reconcile = startReconcile
        var seen = Set<String>()
        var expiredOnce = false
        var deferredFolders: [(playlistUid: String, folderUid: String)] = []
        var deferredPins: [SyncChange] = []
        while true {
            try Task.checkCancellation()
            let page: ChangesPage
            do { page = try await client.changes(base: base, since: cursor) } catch SyncClientError.cursorExpired {
                guard !expiredOnce else { throw SyncClientError.cursorExpired }
                expiredOnce = true; reconcile = true; cursor = 0; seen = []
                deferredFolders = []; deferredPins = []
                continue
            }
            let firstDone = kv.string(SettingsKey.syncFirstDone) == "1"
            let now = clock.unixNow()
            // Apply playlist_folder before playlist, and playlist before pin, so references resolve on first pass.
            let ordered = page.changes.enumerated().sorted { a, b in
                let oa = Self.entityOrder(a.element.entity), ob = Self.entityOrder(b.element.entity)
                return oa != ob ? oa < ob : a.offset < b.offset
            }.map(\.element)
            try index.muted {
                for c in ordered {
                    if reconcile { seen.insert(c.entity + "\u{0}" + c.key) }
                    guard SyncEntity(rawValue: c.entity) != nil else { continue }
                    if let err = EntityCodec.validate(c) { Log.warn("skipped invalid \(c.entity) change: \(err)"); continue }
                    if let l = index.index(entity: c.entity, key: c.key), l.pending, l.changedAt > c.changedAt { continue }
                    if c.entity == "playlist", !c.deleted, let d = EntityCodec.decode(PlaylistData.self, c.data) {
                        if !firstDone, !codec.playlistExists(uid: d.uid) {
                            _ = try codec.adoptLocalPlaylist(matching: d)
                        }
                        if let fuid = d.folderUid, !codec.folderExists(uid: fuid) {
                            deferredFolders.append((d.uid, fuid))
                        }
                    }
                    if c.entity == "pin", !c.deleted, let d = EntityCodec.decode(PinData.self, c.data),
                       d.kind == "playlist", !codec.playlistExists(uid: d.itemId) {
                        deferredPins.append(c)
                        continue
                    }
                    if case .applied = try codec.apply(c, now: now) {
                        try index.recordApplied(entity: c.entity, key: c.key, changedAt: c.changedAt, deleted: c.deleted)
                        touched.insert(c.entity)
                        if c.entity == "setting" { touchedSettings.insert(c.key) }
                    }
                }
                _ = try store.db.execute("INSERT INTO settings(key,value) VALUES(?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                                         [SettingsKey.syncCursor, String(page.next)])
            }
            cursor = page.next
            if !page.hasMore { break }
        }
        if !deferredFolders.isEmpty || !deferredPins.isEmpty {
            let now = clock.unixNow()
            try index.muted {
                for link in deferredFolders {
                    try codec.resolvePlaylistFolder(playlistUid: link.playlistUid, folderUid: link.folderUid)
                }
                for c in deferredPins {
                    if let l = index.index(entity: c.entity, key: c.key), l.pending, l.changedAt > c.changedAt { continue }
                    if case .applied = try codec.apply(c, now: now) {
                        try index.recordApplied(entity: c.entity, key: c.key, changedAt: c.changedAt, deleted: c.deleted)
                        touched.insert(c.entity)
                    }
                }
            }
        }
        if reconcile { try removeUnseen(seen, touched: &touched) }
    }

    /// §4.7: local rows that aren't pending and weren't seen in the full pull are gone on the server.
    private func removeUnseen(_ seen: Set<String>, touched: inout Set<String>) throws {
        let rows = try store.db.query("SELECT entity, key, changed_at FROM sync_index WHERE pending=0 AND deleted=0")
        let now = clock.unixNow()
        try index.muted {
            for r in rows {
                guard let e = r[0].text, let k = r[1].text, !seen.contains(e + "\u{0}" + k) else { continue }
                let c = SyncChange(entity: e, key: k, deleted: true, changedAt: r[2].int ?? 0)
                _ = try codec.apply(c, now: now)
                try index.recordApplied(entity: e, key: k, changedAt: r[2].int ?? 0, deleted: true)
                touched.insert(e)
            }
        }
    }

    // MARK: Push (§4.3)

    private func pushPending(client: SyncClient, base: String) async throws {
        let deviceId = settings.deviceId(random: random)
        for _ in 0..<20 {
            try Task.checkCancellation()
            let rows = try index.pending(limit: 200)
            if rows.isEmpty { return }
            var batch: [(row: SyncStore.PendingRow, change: SyncChange)] = []
            var bytes = 0
            for row in rows {
                var change = SyncChange(entity: row.entity, key: row.key, deleted: true, changedAt: row.changedAt)
                if !row.deleted {
                    switch codec.read(entity: row.entity, key: row.key) {
                    case .data(let d): change.deleted = false; change.data = d
                    case .gone: break
                    case .invalid(let why):
                        Log.warn("not pushing \(row.entity) row: \(why)")
                        index.acknowledge(entity: row.entity, key: row.key, seq: row.seq)
                        continue
                    }
                }
                let size = change.data?.encoded().count ?? 64
                if !batch.isEmpty, bytes + size > 4 * 1_048_576 { break }
                bytes += size
                batch.append((row, change))
            }
            if batch.isEmpty { continue }
            // Send playlist_folder before playlist, and playlist before pin, so server resolves references in one pass.
            batch = batch.enumerated().sorted { a, b in
                let oa = Self.entityOrder(a.element.change.entity), ob = Self.entityOrder(b.element.change.entity)
                return oa != ob ? oa < ob : a.offset < b.offset
            }.map(\.element)
            let resp = try await client.push(base: base, PushRequest(deviceId: deviceId, changes: batch.map(\.change)))
            for (i, item) in batch.enumerated() {
                if i < resp.results.count, resp.results[i].status == "invalid" {
                    Log.warn("server rejected a \(item.row.entity) change: \(resp.results[i].error ?? "invalid")")
                }
                index.acknowledge(entity: item.row.entity, key: item.row.key, seq: item.row.seq)
            }
        }
    }

    // MARK: Inbox (§7.4)

    /// Files the background session finished while the app wasn't running: `<videoId>.<bytes>.<fileName>`.
    func adoptInbox() async {
        guard let dir = inboxDirectory,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for f in files {
            let name = f.lastPathComponent
            let parts = name.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, EntityCodec.validId(parts[0]), let bytes = Int64(parts[1]) else {
                try? FileManager.default.removeItem(at: f); continue
            }
            let file = CacheListing.File(videoId: parts[0], name: parts[2], bytes: bytes, mtime: 0)
            if (try? await CacheSync.verifyAndAdopt(f, file: file, cache: cache)) != nil { changes.publish(.audioCache) }
        }
    }
}
