import Foundation
import YTPCore

/// `ImportService`: the job runner (spec-server 7.5, 7.9, 7.10) over the parsers in this directory. Jobs run as
/// background-priority tasks; the parsed items are staged in `import_pending` while a job runs.
public final class ImportManager: ImportService, @unchecked Sendable {
    let db: SQLiteDatabase
    let youtube: any YouTubeMusicAPI
    let youtubeAuth: any YouTubeAuthService
    let lastfm: LastFmClient
    let deferred: DeferredResolver
    let tracks: any TrackStore
    let settings: any KeyValueStore
    let http: any HTTPTransport
    let clock: any Clock
    let changes: ChangeBroadcaster
    let notifier: any UserNotifying
    private let lock = NSLock()
    private var running: [Task<Void, Never>] = []

    public init(db: SQLiteDatabase, youtube: any YouTubeMusicAPI, youtubeAuth: any YouTubeAuthService, lastfm: LastFmClient,
                deferred: DeferredResolver, tracks: any TrackStore, settings: any KeyValueStore, http: any HTTPTransport,
                clock: any Clock, changes: ChangeBroadcaster, notifier: any UserNotifying) {
        self.db = db; self.youtube = youtube; self.youtubeAuth = youtubeAuth; self.lastfm = lastfm; self.deferred = deferred
        self.tracks = tracks; self.settings = settings; self.http = http; self.clock = clock; self.changes = changes
        self.notifier = notifier
    }

    // MARK: Jobs

    public func jobs() async -> [ImportJob] {
        let rows = (try? db.query("SELECT id,provider,status,total,done,matched,error,started_at,finished_at,note FROM import_jobs ORDER BY id DESC LIMIT 20")) ?? []
        return rows.map { r in
            ImportJob(id: Int(r[0].int ?? 0), provider: r[1].text ?? "", status: ImportJob.Status(rawValue: r[2].text ?? "") ?? .failed,
                      total: Int(r[3].int ?? 0), done: Int(r[4].int ?? 0), matched: Int(r[5].int ?? 0), error: r[6].text, note: r[9].text,
                      startedAt: Int(r[7].int ?? 0), finishedAt: r[8].int.map { Int($0) })
        }
    }

    public func failInterruptedJobs() async {
        _ = try? db.execute("UPDATE import_jobs SET status='failed', error='app was closed', finished_at=?1 WHERE status='running'", [clock.unixNow()])
        changes.publish(.importJobs)
    }

    /// Waits until every started job finished (tests, background-task completion).
    public func waitForJobs() async {
        while true {
            let tasks = lock.withLock { () -> [Task<Void, Never>] in let t = running; running.removeAll(); return t }
            if tasks.isEmpty { return }
            for t in tasks { await t.value }
        }
    }

    private func createJob(_ provider: String) throws -> Int {
        try db.execute("INSERT INTO import_jobs(provider,status,started_at) VALUES(?1,'running',?2)", [provider, clock.unixNow()])
        changes.publish(.importJobs)
        return Int(db.lastInsertRowID)
    }

    private func finish(_ job: Int, _ error: Error?) {
        let err = error.map { YTPError.wrap($0).message }
        _ = try? db.execute("UPDATE import_jobs SET status=?1, error=?2, finished_at=?3 WHERE id=?4",
                            [error == nil ? "done" : "failed", err, clock.unixNow(), job])
        _ = try? db.execute("DELETE FROM import_pending WHERE job_id=?1", [job])
        changes.publish(.importJobs)
    }

    private func spawn(_ provider: String, _ body: @escaping @Sendable (Int) async throws -> Void) throws -> Int {
        let job = try createJob(provider)
        let t = Task { [self] in
            await RequestContext.$priority.withValue(.background) {
                await RequestContext.$origin.withValue("import:\(provider)") {
                    do { try await body(job); finish(job, nil) } catch {
                        Log.warn("import \(provider) failed: \(error)")
                        finish(job, error)
                    }
                }
            }
        }
        lock.withLock { running.append(t) }
        return job
    }

    private func start(_ provider: String, lazy: Bool, fetch: @escaping @Sendable () async throws -> [ImportItem]) throws -> Int {
        try spawn(provider) { [self] job in
            let items = try await fetch()
            stage(job, items)
            try setTotal(job, items.count)
            let (matched, deferredCount) = try await process(job: job, provider: provider, items: items, done0: 0, matched0: 0, lazy: lazy)
            if deferredCount > 0 {
                let note = deferredCount == 1 ? "1 song is matched when it first plays" : "\(deferredCount) songs are matched when they first play"
                setJob(job, done: items.count, matched: matched, note: note)
            }
        }
    }

    private func stage(_ job: Int, _ items: [ImportItem]) {
        _ = try? db.transaction {
            for (i, it) in items.enumerated() {
                if let d = try? JSONEncoder().encode(it) { try db.execute("INSERT OR REPLACE INTO import_pending(job_id, idx, json) VALUES(?1,?2,?3)", [job, i, String(decoding: d, as: UTF8.self)]) }
            }
        }
    }

    private func setTotal(_ job: Int, _ n: Int) throws {
        try db.execute("UPDATE import_jobs SET total=?1 WHERE id=?2", [n, job])
        changes.publish(.importJobs)
    }

    func setJob(_ job: Int, done: Int, matched: Int, note: String) {
        _ = try? db.execute("UPDATE import_jobs SET done=?1, matched=?2, note=?3 WHERE id=?4", [done, matched, note, job])
        changes.publish(.importJobs)
    }

    // MARK: process_items (spec-server 7.5)

    func process(job: Int, provider: String, items: [ImportItem], done0: Int, matched0: Int, lazy: Bool) async throws -> (matched: Int, deferred: Int) {
        var matched = matched0
        var deferredCount = 0
        let gap = settings.string(SettingsKey.importPace) == Prefs.ImportPace.original.rawValue ? 0.12 : 0
        for (i, it) in items.enumerated() {
            try Task.checkCancellation()
            var existing = (try db.queryOne("SELECT video_id FROM liked WHERE provider=?1 AND provider_id=?2", [provider, it.providerId]))?[0].text
            if let e = existing, !lazy, MediaID.isSongId(e) { existing = nil }
            var status = LikedEntry.Status.unmatched
            var videoId: String?
            if let v = it.videoId {
                await ensureTrack(v, it)
                videoId = v
            } else if let e = existing {
                videoId = e
            } else if lazy {
                if case .some(.some(let v)) = deferred.remembered(artist: it.artist, title: it.title) { videoId = v } else { videoId = deferredSong(it) }
            } else {
                do {
                    let t = try await deferred.resolveSong(artist: it.artist, title: it.title, album: it.album, duration: it.duration, force: false)
                    if gap > 0 { try? await clock.sleep(seconds: gap) }
                    videoId = t?.videoId
                } catch {
                    if case .cancelled = YTPError.wrap(error) { throw error }
                    Log.warn("lookup failed for \(it.artist) - \(it.title): \(error)")
                    if gap > 0 { try? await clock.sleep(seconds: gap) }
                    status = .error
                }
            }
            if let v = videoId {
                if MediaID.isSongId(v) { status = .deferred; deferredCount += 1 } else { status = .matched; matched += 1 }
            }
            let done = done0 + i + 1
            try db.transaction {
                try db.execute("""
                    INSERT INTO liked(provider,provider_id,title,artist,album,duration,video_id,status,added_at) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)
                    ON CONFLICT(provider,provider_id) DO UPDATE SET
                      title=excluded.title, artist=excluded.artist, album=excluded.album, duration=excluded.duration,
                      video_id=CASE WHEN liked.status='manual' THEN liked.video_id ELSE excluded.video_id END,
                      status=CASE WHEN liked.status='manual' THEN 'manual' ELSE excluded.status END
                    """, [provider, it.providerId, it.title, it.artist, it.album, it.duration, videoId, status.rawValue, clock.unixNow()])
                try db.execute("UPDATE import_jobs SET done=?1, matched=?2 WHERE id=?3", [done, matched, job])
            }
            if done % 10 == 0 { changes.publish(.importJobs) }
        }
        changes.publish(.liked)
        return (matched - matched0, deferredCount)
    }

    private func deferredSong(_ it: ImportItem) -> String {
        let id = Matching.songId(artist: it.artist, title: it.title)
        if tracks.track(id) == nil {
            tracks.upsert([Track(videoId: id, title: it.title, artist: it.artist, album: it.album, duration: it.duration)])
        }
        return id
    }

    private func ensureTrack(_ videoId: String, _ it: ImportItem) async {
        if tracks.track(videoId) != nil || MediaID.isLibraryOnlyId(videoId) || MediaID.isDeferredId(videoId) { return }
        let complete = !it.title.isEmpty && !it.artist.isEmpty
        if !complete && !SourceList.youtubeEnabled(settings) { return }
        if complete {
            tracks.upsert([Track(videoId: videoId, title: it.title, artist: it.artist, album: it.album, duration: it.duration,
                                 thumbnail: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")])
        } else {
            try? await clock.sleep(seconds: 0.1)
            if let t = try? await youtube.songInfo(videoId: videoId) { tracks.upsert([t]) }
        }
    }

    // MARK: ImportService

    public func importYouTubeMusic() async throws -> Int {
        guard SourceList.youtubeEnabled(settings) else { throw YTPError.notConfigured(DeferredResolver.youtubeOffMessage) }
        guard await youtubeAuth.state().authenticated else { throw YTPError.notConfigured("Add your YouTube Music cookie in Settings first") }
        let youtube = self.youtube, tracks = self.tracks
        return try start(ImportProvider.ytmusic, lazy: false) {
            let liked = try await youtube.likedSongs(limit: 10_000)
            tracks.upsert(liked)
            return liked.map { ImportItem(providerId: $0.videoId, title: $0.title, artist: $0.artist, album: $0.album, duration: $0.duration, videoId: $0.videoId) }
        }
    }

    public func importLastfmLoves() async throws -> Int {
        guard lastfm.hasSession else { throw YTPError.notConfigured("Connect Last.fm in Settings first") }
        return try start(ImportProvider.lastfm, lazy: false) { [self] in try await lastfmLovedItems() }
    }

    /// One-way pull (loves -> library): songs already in the library from another source are skipped, un-loved entries removed.
    func lastfmLovedItems() async throws -> [ImportItem] {
        let loved = try await lastfm.lovedTracks()
        let lib = libraryRows()
        let elsewhere = Set(lib.filter { $0.provider != ImportProvider.lastfm }.map { LastFmSync.loveKey($0.artist, $0.title) })
        let items = loved.filter { !elsewhere.contains(LastFmSync.loveKey($0.artist, $0.title)) }.map(Self.lastfmItem)
        let keep = Set(items.map(\.providerId))
        let existing = ((try? db.query("SELECT id, provider_id FROM liked WHERE provider='lastfm'")) ?? []).compactMap { r -> (Int, String)? in
            guard let id = r[0].int, let pid = r[1].text else { return nil }
            return (Int(id), pid)
        }
        deleteRows(existing.filter { !keep.contains($0.1) }.map(\.0))
        return items
    }

    static func lastfmItem(_ ref: LastFmTrackRef) -> ImportItem {
        ImportItem(providerId: ImportParsers.lowerKey(ref.artist, ref.title), title: ref.title, artist: ref.artist)
    }

    func libraryRows() -> [LastFmSync.LibraryRow] {
        ((try? db.query("SELECT id, provider, artist, title FROM liked")) ?? []).map {
            LastFmSync.LibraryRow(id: Int($0[0].int ?? 0), provider: $0[1].text ?? "", artist: $0[2].text ?? "", title: $0[3].text ?? "")
        }
    }

    func deleteRows(_ ids: [Int]) {
        guard !ids.isEmpty else { return }
        _ = try? db.transaction { for id in ids { try db.execute("DELETE FROM liked WHERE id=?1", [id]) } }
        changes.publish(.liked)
    }

    public func syncLastfmLoves() async throws -> Int {
        guard lastfm.hasSession else { throw YTPError.notConfigured("Connect Last.fm in Settings first") }
        return try spawn(ImportProvider.lastfmSync) { [self] job in try await twoWay(job) }
    }

    /// Library <-> Last.fm loves (spec-server 9.6).
    func twoWay(_ job: Int) async throws {
        guard lastfm.hasSession else { throw YTPError.notConfigured("Connect Last.fm in Settings first") }
        let loved = try await lastfm.lovedTracks().map { ($0.artist, $0.title) }
        let lib = libraryRows()
        var prev: [String: Bool] = [:]
        for r in (try? db.query("SELECT key, lf_seen FROM lastfm_sync")) ?? [] { if let k = r[0].text { prev[k] = r[1].int == 1 } }
        let plan = LastFmSync.plan(library: lib, loved: loved.map { (artist: $0.0, title: $0.1) }, prev: prev)
        if let msg = LastFmSync.safetyMessage(plan, prevCount: prev.count) { throw YTPError.unavailable(msg) }

        try setTotal(job, plan.love.count + plan.unlove.count + plan.remove.count + plan.add.count)
        var synced: [(String, Bool)] = plan.both.map { ($0, true) } + plan.pending.map { ($0, false) }
        var done = 0, lovedN = 0, unlovedN = 0, failed = 0, streak = 0
        let pace = 0.25
        for s in plan.love {
            do { try await lastfm.setLoved(artist: s.artist, title: s.title, loved: true); lovedN += 1; streak = 0; synced.append((s.key, false)) }
            catch { failed += 1; streak += 1; Log.warn("Last.fm love \(s.artist) - \(s.title): \(error)") }
            done += 1
            if streak >= 10 {
                saveSynced(synced)
                throw YTPError.unavailable("Last.fm keeps refusing loves; stopped after \(lovedN)")
            }
            if done % 10 == 0 { setJob(job, done: done, matched: 0, note: LastFmSync.summary(loved: lovedN, unloved: unlovedN, removed: 0, added: 0, failed: failed)) }
            try? await clock.sleep(seconds: pace)
        }
        for s in plan.unlove {
            do { try await lastfm.setLoved(artist: s.artist, title: s.title, loved: false); unlovedN += 1 }
            catch { failed += 1; synced.append((s.key, true)); Log.warn("Last.fm unlove \(s.artist) - \(s.title): \(error)") }
            done += 1
            try? await clock.sleep(seconds: pace)
        }
        let removedN = plan.remove.count
        deleteRows(plan.remove.flatMap(\.ids))
        done += removedN
        setJob(job, done: done, matched: 0, note: LastFmSync.summary(loved: lovedN, unloved: unlovedN, removed: removedN, added: 0, failed: failed))
        saveSynced(synced)

        let items = plan.add.map { ImportItem(providerId: ImportParsers.lowerKey($0.artist, $0.title), title: $0.title, artist: $0.artist) }
        let (matched, _) = try await process(job: job, provider: ImportProvider.lastfm, items: items, done0: done, matched0: 0, lazy: false)
        synced += plan.add.map { ($0.key, true) }
        saveSynced(synced)
        setJob(job, done: done + items.count, matched: matched, note: LastFmSync.summary(loved: lovedN, unloved: unlovedN, removed: removedN, added: items.count, failed: failed))
        settings.set(SettingsKey.lastfmSyncLastRun, String(clock.unixNow()))
    }

    func saveSynced(_ synced: [(String, Bool)]) {
        _ = try? db.transaction {
            try db.execute("DELETE FROM lastfm_sync")
            for (k, seen) in synced {
                try db.execute("INSERT INTO lastfm_sync(key, lf_seen) VALUES(?1, ?2) ON CONFLICT(key) DO UPDATE SET lf_seen = MAX(lf_seen, excluded.lf_seen)", [k, seen])
            }
        }
    }

    /// Daily trigger (spec-server 10): runs the sync selected in prefs when connected and the last run is older than 24 h.
    /// Returns the started job id.
    @discardableResult
    public func runDailyLastfmSyncIfDue() async -> Int? {
        guard lastfm.hasSession else { return nil }
        let last = settings.int(SettingsKey.lastfmSyncLastRun) ?? 0
        guard clock.unixNow() - last > 86400 else { return nil }
        let mode = SettingsManager(settings: settings, changes: changes).prefs().lastfmSync
        settings.set(SettingsKey.lastfmSyncLastRun, String(clock.unixNow()))
        switch mode {
        case .off: return nil
        case .pull: return try? await importLastfmLoves()
        case .both: return try? await syncLastfmLoves()
        }
    }

    public func importDeezer(userId: String, accessToken: String?) async throws -> Int {
        let id = Deezer.userID(userId)
        if id.isEmpty { throw YTPError.badRequest("Deezer user id required") }
        settings.set(SettingsKey.deezerUserId, id)
        let token = accessToken.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        let http = self.http
        return try start(ImportProvider.deezer, lazy: false) { try await Deezer.favorites(http: http, userId: id, token: token) }
    }

    public func importText(_ content: String, provider: String, lazy: Bool) async throws -> Int {
        let items = try ImportParsers.parseText(content)
        if items.isEmpty { throw YTPError.badRequest("No tracks found. Use a CSV export or 'Artist - Title' lines.") }
        return try start(provider.isEmpty ? ImportProvider.file : provider, lazy: lazy) { items }
    }

    public func importFile(_ data: Data, name: String, provider: String, lazy: Bool) async throws -> Int {
        let items = try ImportParsers.parseFile(data, filename: name.isEmpty ? "upload" : name)
        return try start(provider.isEmpty ? ImportProvider.file : provider, lazy: lazy) { items }
    }

    public func rematch() async throws -> Int {
        try spawn(ImportProvider.rematch) { [self] job in
            let rows = ((try? db.query("SELECT id, artist, title, album, duration FROM liked WHERE status IN ('unmatched','error')")) ?? [])
            try setTotal(job, rows.count)
            let gap = settings.string(SettingsKey.importPace) == Prefs.ImportPace.original.rawValue ? 0.12 : 0
            var matched = 0
            for (i, r) in rows.enumerated() {
                try Task.checkCancellation()
                guard let id = r[0].int else { continue }
                var vid: String?
                var status = "unmatched"
                do {
                    if let t = try await deferred.resolveSong(artist: r[1].text ?? "", title: r[2].text ?? "", album: r[3].text, duration: r[4].int.map { Int($0) }, force: true) {
                        vid = t.videoId; status = "matched"
                    }
                } catch {
                    if case .cancelled = YTPError.wrap(error) { throw error }
                    status = "error"
                }
                if vid != nil { matched += 1 }
                _ = try? db.execute("UPDATE liked SET video_id=?1, status=?2 WHERE id=?3 AND status<>'manual'", [vid, status, id])
                _ = try? db.execute("UPDATE import_jobs SET done=?1, matched=?2 WHERE id=?3", [i + 1, matched, job])
                if (i + 1) % 10 == 0 { changes.publish(.importJobs) }
                if gap > 0 { try? await clock.sleep(seconds: gap) }
            }
            changes.publish(.liked)
        }
    }
}
