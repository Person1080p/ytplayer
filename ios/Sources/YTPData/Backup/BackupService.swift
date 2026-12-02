import Foundation
import YTPCore

/// What a backup file holds, after validation. Holds an extracted copy of the database in a temp dir until
/// `BackupService.discard` or a restore runs.
public struct BackupInspection: Sendable {
    public var manifest: BackupManifest
    public var prefs: [String: JSONValue]
    public var hasSecrets: Bool
    /// The backup's schema is older than this app's (restore migrates it).
    public var schemaIsOlder: Bool
    let workDir: URL
    let databaseURL: URL
    let secretsBlob: Data?
}

public struct BackupRestoreOptions: Sendable {
    public enum Mode: Sendable { case replace, merge }
    public var mode: Mode
    public var restoreSecrets: Bool
    public var password: String?
    public init(mode: Mode = .replace, restoreSecrets: Bool = false, password: String? = nil) {
        self.mode = mode; self.restoreSecrets = restoreSecrets; self.password = password
    }
}

public struct BackupRestoreSummary: Sendable, Equatable {
    public var mode: BackupRestoreOptions.Mode
    public var counts: [String: Int] = [:]
    public var secretsRestored = 0
    public var warnings: [String] = []
    /// True after a replace: services hold the old queue and caches in memory, so the app has to be relaunched.
    public var needsRestart: Bool
}

/// Backup & restore core (Linux-testable): consistent snapshot, zip, optional sealed secrets, restore (replace or merge),
/// pruning. The app glue (folder bookmark, pickers, background task, Keychain password, AES) lives in `Sources/YTP/Platform`.
public final class BackupService: Sendable {
    let store: DataStore
    let secrets: any SecretStore
    let prefs: any BackupPrefsStore
    let crypto: any BackupCrypto
    let changes: ChangeBroadcaster
    let clock: any Clock
    let version: BuildVersion
    let cachedVideoIds: @Sendable () -> [String]
    let sync: SyncService?
    let timeZone: TimeZone

    public init(store: DataStore, secrets: any SecretStore, prefs: any BackupPrefsStore = NoBackupPrefs(), crypto: any BackupCrypto,
                changes: ChangeBroadcaster, clock: any Clock = SystemClock(), version: BuildVersion = BuildVersion(),
                cachedVideoIds: @escaping @Sendable () -> [String] = { [] }, sync: SyncService? = nil, timeZone: TimeZone = .current) {
        self.store = store; self.secrets = secrets; self.prefs = prefs; self.crypto = crypto; self.changes = changes; self.clock = clock
        self.version = version; self.cachedVideoIds = cachedVideoIds; self.sync = sync; self.timeZone = timeZone
    }

    // MARK: Create

    static let countedTables = ["tracks", "liked", "playlists", "playlist_items", "linked_playlists", "spotify_playlists", "history"]

    /// Writes the backup zip to `url` (replacing a file there) and returns its manifest.
    @discardableResult
    public func makeArchive(at url: URL, options: BackupOptions = BackupOptions()) throws -> BackupManifest {
        let fm = FileManager.default
        var password: String?
        if options.includeSecrets {
            guard let p = options.password, !p.isEmpty else { throw BackupError.passwordRequired }
            password = p
        }
        let work = fm.temporaryDirectory.appendingPathComponent("ytp-backup-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        // 1. Consistent snapshot of the live database, scrubbed of caches and anything secret.
        let snapURL = work.appendingPathComponent(BackupFormat.databaseName)
        var counts: [String: Int] = [:]
        var profiles = Set<String>(["main"])
        var schemaVersion = Schema.version
        do {
            let snap = try SQLiteDatabase(path: snapURL.path, wal: false)
            try SQLiteBackup.copy(from: store.db, to: snap)
            try snap.execute("DELETE FROM api_cache")
            try snap.execute("DELETE FROM import_pending")
            for key in SecretKey.all { try snap.execute("DELETE FROM settings WHERE key = ?1", [key]) }
            try snap.executeScript("VACUUM")
            for t in Self.countedTables { counts[t] = Int(try snap.queryOne("SELECT COUNT(*) FROM \(t)")?[0].int ?? 0) }
            for r in try snap.query("SELECT DISTINCT profile FROM history") { if let p = r[0].text { profiles.insert(p) } }
            if let a = try snap.queryOne("SELECT value FROM settings WHERE key = ?1", [SettingsKey.profileActive])?[0].text { profiles.insert(a) }
            if try snap.queryOne("SELECT 1 FROM settings WHERE key = ?1", [SettingsKey.queue(.fresh)]) != nil { profiles.insert("fresh") }
            schemaVersion = Int(try snap.queryOne("PRAGMA user_version")?[0].int ?? Int64(Schema.version))
        }
        for suffix in ["-wal", "-shm", "-journal"] { try? fm.removeItem(atPath: snapURL.path + suffix) }

        // 2. Prefs outside SQLite, and (opt-in) the Keychain secrets sealed with the password.
        let prefsData = try Self.encoder.encode(BackupPrefsFile(values: prefs.exportPrefs()))
        var secretsData: Data?
        if let password {
            var dict: [String: String] = [:]
            for k in SecretKey.all { if let v = secrets.secret(k), !v.isEmpty { dict[k] = v } }
            secretsData = try crypto.seal(try JSONEncoder().encode(dict), password: password)
        }

        let manifest = BackupManifest(appVersion: version.version, appBuild: version.build, schemaVersion: schemaVersion,
                                      createdAt: clock.unixNow(), profiles: profiles.sorted(), counts: counts,
                                      cachedVideoIds: cachedVideoIds().sorted(), hasSecrets: secretsData != nil)
        var entries: [(name: String, data: Data)] = [(BackupFormat.manifestName, try Self.encoder.encode(manifest))]
        entries.append((BackupFormat.databaseName, try Data(contentsOf: snapURL, options: .mappedIfSafe)))
        entries.append((BackupFormat.prefsName, prefsData))
        if let secretsData { entries.append((BackupFormat.secretsName, secretsData)) }

        let partial = work.appendingPathComponent("archive.partial")
        do { try ZipWriter.write(entries, to: partial) } catch { throw BackupError.writeFailed("\(error)") }
        do {
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: partial, to: url)
        } catch { throw BackupError.writeFailed(error.localizedDescription) }
        return manifest
    }

    /// Writes `YTP Backup YYYY-MM-DD HHmm.ytpbackup` into `directory`. Pruning is separate (`prune`), so a failed
    /// backup never deletes older ones.
    public func create(in directory: URL, options: BackupOptions = BackupOptions()) throws -> BackupResult {
        let name = BackupFormat.fileName(for: clock.now(), timeZone: timeZone)
        let url = directory.appendingPathComponent(name)
        let manifest = try makeArchive(at: url, options: options)
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
        return BackupResult(url: url, name: name, size: size, manifest: manifest)
    }

    /// Keeps the newest `keep` backups this app wrote in `directory` and deletes the older ones. Other files, including
    /// other `.ytpbackup` names, are never touched. Returns the deleted names.
    @discardableResult
    public static func prune(directory: URL, keep: Int = BackupFormat.keepNewest) -> [String] {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []).filter(BackupFormat.isOurs)
        // The name starts with the date and time, so descending name order is newest first.
        let stale = names.sorted(by: >).dropFirst(max(keep, 1))
        var deleted: [String] = []
        for n in stale where (try? fm.removeItem(at: directory.appendingPathComponent(n))) != nil { deleted.append(n) }
        return deleted.sorted()
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    // MARK: Inspect

    /// Reads and validates a backup. The caller holds security-scoped access to `url`.
    public func inspect(archive url: URL) throws -> BackupInspection {
        let fm = FileManager.default
        guard let raw = try? Data(contentsOf: url, options: .mappedIfSafe) else { throw BackupError.notABackup }
        guard let entries = try? Zip.entries(Array(raw)) else { throw BackupError.notABackup }
        func entry(_ n: String) -> Data? { entries.first { $0.name == n }.map { Data($0.data) } }
        guard let manifestData = entry(BackupFormat.manifestName) else { throw BackupError.notABackup }
        guard let manifest = try? JSONDecoder().decode(BackupManifest.self, from: manifestData) else { throw BackupError.manifestInvalid }
        guard manifest.format >= 1 else { throw BackupError.manifestInvalid }
        guard manifest.format <= BackupFormat.version else { throw BackupError.unsupportedFormat(manifest.format) }
        guard manifest.schemaVersion <= Schema.version else { throw BackupError.newerSchema(manifest.schemaVersion) }
        guard let dbData = entry(BackupFormat.databaseName), !dbData.isEmpty else { throw BackupError.missingDatabase }
        guard dbData.prefix(16) == Data("SQLite format 3\0".utf8) else { throw BackupError.damagedDatabase("not a database") }

        let work = fm.temporaryDirectory.appendingPathComponent("ytp-restore-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        var ok = false
        defer { if !ok { try? fm.removeItem(at: work) } }
        let dbURL = work.appendingPathComponent(BackupFormat.databaseName)
        do { try dbData.write(to: dbURL) } catch { throw BackupError.damagedDatabase("couldn't unpack") }
        do {
            let db = try SQLiteDatabase(path: dbURL.path, wal: false)
            _ = try? db.execute("PRAGMA trusted_schema = OFF")
            let check = try db.query("PRAGMA quick_check").first?[0].text ?? "no result"
            if check != "ok" { throw BackupError.damagedDatabase(check) }
            let tables = Set(try db.query("SELECT name FROM sqlite_master WHERE type='table'").compactMap { $0[0].text })
            guard tables.contains("settings"), tables.contains("tracks") else { throw BackupError.damagedDatabase("not a YTP library") }
            let uv = Int(try db.queryOne("PRAGMA user_version")?[0].int ?? 0)
            if uv > Schema.version { throw BackupError.newerSchema(uv) }
        } catch let e as BackupError { throw e } catch {
            throw BackupError.damagedDatabase((error as? SQLiteError)?.message ?? "\(error)")
        }
        var prefsValues: [String: JSONValue] = [:]
        if let p = entry(BackupFormat.prefsName), let file = try? JSONDecoder().decode(BackupPrefsFile.self, from: p) { prefsValues = file.values }
        let blob = entry(BackupFormat.secretsName)
        ok = true
        return BackupInspection(manifest: manifest, prefs: prefsValues, hasSecrets: blob != nil, schemaIsOlder: manifest.schemaVersion < Schema.version,
                                workDir: work, databaseURL: dbURL, secretsBlob: blob)
    }

    public func discard(_ inspection: BackupInspection) { try? FileManager.default.removeItem(at: inspection.workDir) }

    /// True when there is nothing worth keeping (no library, likes, playlists or history): a fresh install.
    public func isLibraryEmpty() -> Bool {
        for t in ["liked", "history", "playlists", "linked_playlists", "spotify_playlists"] {
            if (try? store.db.queryOne("SELECT 1 FROM \(t) LIMIT 1")) != nil { return false }
        }
        return true
    }

    // MARK: Restore

    static let syncBindingKeys = [SettingsKey.syncCursor, SettingsKey.syncServerId, SettingsKey.syncFirstDone,
                                  SettingsKey.syncLastSyncAt, SettingsKey.syncLastError]

    public func restore(_ inspection: BackupInspection, options: BackupRestoreOptions,
                        progress: (@Sendable (String) -> Void)? = nil) async throws -> BackupRestoreSummary {
        // The password is checked before anything is touched; a wrong one keeps the inspection so the caller can retry.
        var restoredSecrets: [String: String] = [:]
        if options.restoreSecrets, inspection.hasSecrets {
            guard let pw = options.password, !pw.isEmpty else { throw BackupError.passwordRequired }
            guard let blob = inspection.secretsBlob else { throw BackupError.noSecrets }
            let plain = try crypto.open(blob, password: pw)
            guard let dict = try? JSONDecoder().decode([String: String].self, from: plain) else { throw BackupError.wrongPassword }
            restoredSecrets = dict.filter { SecretKey.all.contains($0.key) && !$0.value.isEmpty }
        }
        defer { try? FileManager.default.removeItem(at: inspection.workDir) }

        var summary = BackupRestoreSummary(mode: options.mode, needsRestart: options.mode == .replace)
        switch options.mode {
        case .replace: try await replace(inspection, secrets: restoredSecrets, summary: &summary, progress: progress)
        case .merge: try await merge(inspection, secrets: restoredSecrets, summary: &summary, progress: progress)
        }
        prefs.importPrefs(inspection.prefs, overwrite: options.mode == .replace)
        publish()
        return summary
    }

    private func replace(_ insp: BackupInspection, secrets restored: [String: String], summary: inout BackupRestoreSummary,
                         progress: (@Sendable (String) -> Void)?) async throws {
        let live = store.db
        progress?("Preparing the backup")
        let snap: SQLiteDatabase
        do {
            snap = try SQLiteDatabase(path: insp.databaseURL.path, wal: false)
            _ = try? snap.execute("PRAGMA trusted_schema = OFF")
            // An older backup goes through the normal migrations (v1 → v2 adds sync tables, uids, triggers).
            try Schema.migrate(snap)
        } catch { throw BackupError.damagedDatabase((error as? SQLiteError)?.message ?? "\(error)") }

        // What stays this device's own, and the sync reset (SYNC.md §4.1 first-sync mode, §4.6): no server binding and
        // everything pending, so the next sync merges by `changed_at` instead of duplicating or deleting.
        let keepLive = [SettingsKey.syncDeviceId, SettingsKey.folderBookmark, SettingsKey.folderName, SettingsKey.folderLastScan]
        try snap.transaction {
            for k in Self.syncBindingKeys + keepLive { try snap.execute("DELETE FROM settings WHERE key = ?1", [k]) }
            for k in keepLive {
                if let v = try live.queryOne("SELECT value FROM settings WHERE key = ?1", [k])?[0].text {
                    try snap.execute("INSERT OR REPLACE INTO settings(key, value) VALUES(?1, ?2)", [k, v])
                }
            }
            try snap.execute("UPDATE sync_index SET pending = 1")
            try snap.execute("DELETE FROM sync_cache_uploads")
            try snap.execute("DELETE FROM scrobble_queue")   // another device's unsent listens must not be sent from here
            try snap.execute("UPDATE sync_counter SET muted = 0 WHERE id = 1")
            // Sign-in fields without a token (secrets are only restored when the user opted in) would show a ghost sign-in.
            func has(_ k: String) -> Bool { !(restored[k] ?? self.secrets.secret(k) ?? "").isEmpty }
            if !has(SecretKey.ytmusicCookie) { try snap.execute("DELETE FROM settings WHERE key LIKE ?1 OR key = ?2", [SettingsKey.ytCookiePrefix + "%", SettingsKey.ytSessionExpired]) }
            if !has(SecretKey.plexToken) { try snap.execute("DELETE FROM settings WHERE key = ?1", [SettingsKey.plexURL]) }
            if !has(SecretKey.jellyfinToken) {
                for k in [SettingsKey.jellyfinURL, SettingsKey.jellyfinUserId, SettingsKey.jellyfinUser, SettingsKey.jellyfinServerName] {
                    try snap.execute("DELETE FROM settings WHERE key = ?1", [k])
                }
            }
            if !has(SecretKey.lastfmSessionKey) { try snap.execute("DELETE FROM settings WHERE key = ?1", [SettingsKey.lastfmUsername]) }
            if !has(SecretKey.listenbrainzToken) { try snap.execute("DELETE FROM settings WHERE key = ?1", [SettingsKey.listenbrainzUsername]) }
            if !has(SecretKey.librefmSessionKey) { try snap.execute("DELETE FROM settings WHERE key = ?1", [SettingsKey.librefmUsername]) }
            if !has(SecretKey.customScrobbleToken) { try snap.execute("DELETE FROM settings WHERE key IN (?1, ?2)", [SettingsKey.customScrobbleURL, SettingsKey.customScrobbleUsername]) }
        }
        for t in Self.countedTables { summary.counts[t] = Int(try snap.queryOne("SELECT COUNT(*) FROM \(t)")?[0].int ?? 0) }

        progress?("Replacing this iPhone's library")
        await sync?.pause()
        do {
            // One atomic copy into the live connection: the old library is replaced or untouched, never half-written.
            try SQLiteBackup.copy(from: snap, to: live)
            try Schema.migrate(live)
        } catch {
            await sync?.resume()
            throw BackupError.damagedDatabase((error as? SQLiteError)?.message ?? "\(error)")
        }
        // Sync stays paused: the app restarts next, and the first sync after that does the full merge.
        for (k, v) in restored { self.secrets.setSecret(k, v); summary.secretsRestored += 1 }
    }

    private func merge(_ insp: BackupInspection, secrets restored: [String: String], summary: inout BackupRestoreSummary,
                       progress: (@Sendable (String) -> Void)?) async throws {
        let importer = ServerDBImporter(store: store, settings: store.settings, secrets: secrets, changes: changes, clock: clock, sync: sync)
        let inspection: ServerDBInspection
        do { inspection = try importer.inspect(files: [insp.databaseURL]) } catch let e as YTPError {
            throw BackupError.damagedDatabase(e.message)
        }
        let s = try await importer.run(inspection, options: ServerDBImportOptions(mode: .merge, importSignIns: false), progress: progress)
        summary.counts = s.counts
        summary.warnings = s.warnings
        // Merge only fills sign-ins that are missing here.
        for (k, v) in restored where (secrets.secret(k) ?? "").isEmpty { secrets.setSecret(k, v); summary.secretsRestored += 1 }
    }

    private func publish() {
        changes.publish(.liked); changes.publish(.playlists); changes.publish(.linkedPlaylists)
        changes.publish(.spotifyPlaylists); changes.publish(.history)
        changes.publish(.prefs(SettingsManager(settings: store.settings, changes: changes).prefs()))
        changes.publish(.plex); changes.publish(.lastfm); changes.publish(.jellyfin)
    }
}
