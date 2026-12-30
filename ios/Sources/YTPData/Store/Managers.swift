import Foundation
import YTPCore

// MARK: - Source list (services/sources.rs: complete / parse / validate)

/// The audio source priority list stored at `prefs.sources` (spec-server 6.2, 8.3).
public enum SourceList {
    static let legacyPreferPlex = "prefs.prefer_plex"

    /// Each source once (first wins), missing ones appended on.
    public static func complete(_ list: [SourcePref]) -> [SourcePref] {
        var seen = Set<SourceId>()
        var out = list.filter { seen.insert($0.id).inserted }
        out += SourceId.allCases.filter { !seen.contains($0) }.map { SourcePref(id: $0, on: true) }
        return out
    }

    /// The list from stored JSON. Unknown entries are skipped, garbage falls back to the default; before there was a
    /// list, "Prefer Plex" off meant YouTube first.
    public static func parse(stored: String?, preferPlex: String?) -> [SourcePref] {
        if let stored, let data = stored.data(using: .utf8),
           let raw = try? JSONSerialization.jsonObject(with: data) as? [Any] {
            var list: [SourcePref] = []
            for entry in raw {
                guard let obj = entry as? [String: Any], let idRaw = obj["id"] as? String,
                      let id = SourceId(rawValue: idRaw), let on = obj["on"] as? Bool else { continue }
                list.append(SourcePref(id: id, on: on))
            }
            return complete(list)
        }
        let youtubeFirst = preferPlex == "0" || preferPlex == "false"
        let order: [SourceId] = youtubeFirst ? [.youtube, .plex, .jellyfin, .local] : SourceId.allCases
        return order.map { SourcePref(id: $0, on: true) }
    }

    /// A list sent by the app must name every source exactly once.
    public static func validate(_ list: [SourcePref]) throws {
        var seen = Set<SourceId>()
        for p in list where !seen.insert(p.id).inserted {
            throw YTPError.badRequest("sources lists \(p.id.rawValue) twice")
        }
        if let missing = SourceId.allCases.first(where: { !seen.contains($0) }) {
            throw YTPError.badRequest("sources must list every source (\(missing.rawValue) is missing)")
        }
    }

    public static func encode(_ list: [SourcePref]) -> String {
        let parts = list.map { "{\"id\":\"\($0.id.rawValue)\",\"on\":\($0.on ? "true" : "false")}" }
        return "[" + parts.joined(separator: ",") + "]"
    }
}

// MARK: - Settings

/// `SettingsService`: `Prefs` <-> `prefs.*` keys with validation; device prefs under `device.*` (spec-server 6.2).
public final class SettingsManager: SettingsService, Sendable {
    let settings: any KeyValueStore
    let changes: ChangeBroadcaster
    public init(settings: any KeyValueStore, changes: ChangeBroadcaster) { self.settings = settings; self.changes = changes }

    static let legacyLastfmSyncLoves = "prefs.lastfm_sync_loves"
    public static let maxCacheHours = 720
    public static let foreverCacheHours = -1

    public func prefs() -> Prefs {
        let syncMode: Prefs.LastfmSync
        if let raw = settings.string(SettingsKey.lastfmSyncMode), let m = Prefs.LastfmSync(rawValue: raw) {
            syncMode = m
        } else if settings.bool(Self.legacyLastfmSyncLoves) == true {
            syncMode = .pull
        } else {
            syncMode = .off
        }
        let pace = settings.string(SettingsKey.importPace).flatMap(Prefs.ImportPace.init(rawValue:)) ?? .slow
        let hours = settings.int(SettingsKey.audioCacheHours) ?? 3
        return Prefs(
            sources: SourceList.parse(stored: settings.string(SettingsKey.sources), preferPlex: settings.string(SourceList.legacyPreferPlex)),
            scrobble: settings.bool(SettingsKey.scrobble) ?? true,
            reportYoutube: settings.bool(SettingsKey.reportYoutube) ?? true,
            loveOnLastfm: settings.bool(SettingsKey.loveOnLastfm) ?? true,
            lastfmSync: syncMode,
            logYoutube: settings.bool(SettingsKey.logYoutube) ?? false,
            importPace: pace,
            audioCacheHours: hours,
            deezer: settings.bool(SettingsKey.deezer) ?? (settings.string(SettingsKey.deezerUserId) != nil))
    }

    public func update(_ prefs: Prefs) throws -> Prefs {
        if prefs.audioCacheHours != Self.foreverCacheHours && !(0...Self.maxCacheHours).contains(prefs.audioCacheHours) {
            throw YTPError.badRequest("audioCacheHours must be 0 to \(Self.maxCacheHours), or \(Self.foreverCacheHours) to keep copies forever")
        }
        try SourceList.validate(prefs.sources)
        // Only what changed is written. Writing every key would turn untouched defaults into fresh edits, which the
        // server sync (an INSERT of an absent key is tracked) would then push over the server's real values.
        let old = self.prefs()
        if prefs.sources != old.sources { settings.set(SettingsKey.sources, SourceList.encode(prefs.sources)) }
        if prefs.scrobble != old.scrobble { settings.set(SettingsKey.scrobble, bool: prefs.scrobble) }
        if prefs.reportYoutube != old.reportYoutube { settings.set(SettingsKey.reportYoutube, bool: prefs.reportYoutube) }
        if prefs.loveOnLastfm != old.loveOnLastfm { settings.set(SettingsKey.loveOnLastfm, bool: prefs.loveOnLastfm) }
        if prefs.lastfmSync != old.lastfmSync { settings.set(SettingsKey.lastfmSyncMode, prefs.lastfmSync.rawValue) }
        if prefs.logYoutube != old.logYoutube { settings.set(SettingsKey.logYoutube, bool: prefs.logYoutube) }
        if prefs.importPace != old.importPace { settings.set(SettingsKey.importPace, prefs.importPace.rawValue) }
        if prefs.audioCacheHours != old.audioCacheHours { settings.set(SettingsKey.audioCacheHours, int: prefs.audioCacheHours) }
        if prefs.deezer != old.deezer { settings.set(SettingsKey.deezer, bool: prefs.deezer) }
        let saved = self.prefs()
        changes.publish(.prefs(saved))
        return saved
    }

    public func devicePrefs() -> DevicePrefs {
        let quality = settings.string(SettingsKey.deviceQuality).flatMap(QualityPref.init(rawValue:)) ?? .auto
        let wifiQuality = settings.string(SettingsKey.deviceWifiQuality).flatMap(QualityPref.init(rawValue:)) ?? quality
        let cellularQuality = settings.string(SettingsKey.deviceCellularQuality).flatMap(QualityPref.init(rawValue:)) ?? .normal
        let offlineMode = settings.bool(SettingsKey.deviceOfflineMode) ?? false
        let downloadWifiOnly = settings.bool(SettingsKey.deviceDownloadOverWifiOnly) ?? true
        let crossfade = min(12, max(0, settings.int(SettingsKey.deviceCrossfade) ?? 0))
        let allowHEAAC = settings.bool(SettingsKey.deviceAllowHEAAC) ?? false
        let speed = settings.string(SettingsKey.devicePlaybackSpeed).flatMap(Double.init) ?? 1.0
        let loudness = settings.bool(SettingsKey.deviceLoudnessNormalization) ?? true
        let mono = settings.bool(SettingsKey.deviceMonoAudio) ?? false
        let balance = settings.string(SettingsKey.deviceStereoBalance).flatMap(Double.init) ?? 0.0
        let eqEnabled = settings.bool(SettingsKey.deviceEQEnabled) ?? false
        let eqPreset = settings.string(SettingsKey.deviceEQPreset).flatMap(EQPreset.init(rawValue:)) ?? .flat
        let eqBands: [Double] = {
            guard let raw = settings.string(SettingsKey.deviceEQBands),
                  let data = raw.data(using: .utf8),
                  let parsed = try? JSONDecoder().decode([Double].self, from: data) else {
                return eqPreset.defaultBands
            }
            return EQPreset.clampedBands(parsed)
        }()
        let fallbackToCacheOnFailure = settings.bool(SettingsKey.deviceFallbackToCacheOnFailure) ?? true
        return DevicePrefs(
            quality: quality,
            wifiQuality: wifiQuality,
            cellularQuality: cellularQuality,
            offlineMode: offlineMode,
            downloadOverWifiOnly: downloadWifiOnly,
            crossfadeSeconds: crossfade,
            allowHEAAC: allowHEAAC,
            playbackSpeed: speed,
            loudnessNormalization: loudness,
            monoAudio: mono,
            stereoBalance: balance,
            eqEnabled: eqEnabled,
            eqPreset: eqPreset,
            eqBands: eqBands,
            fallbackToCacheOnFailure: fallbackToCacheOnFailure
        )
    }

    public func update(_ prefs: DevicePrefs) -> DevicePrefs {
        settings.set(SettingsKey.deviceQuality, prefs.quality.rawValue)
        settings.set(SettingsKey.deviceWifiQuality, prefs.wifiQuality.rawValue)
        settings.set(SettingsKey.deviceCellularQuality, prefs.cellularQuality.rawValue)
        settings.set(SettingsKey.deviceOfflineMode, bool: prefs.offlineMode)
        settings.set(SettingsKey.deviceDownloadOverWifiOnly, bool: prefs.downloadOverWifiOnly)
        settings.set(SettingsKey.deviceCrossfade, int: min(12, max(0, prefs.crossfadeSeconds)))
        settings.set(SettingsKey.deviceAllowHEAAC, bool: prefs.allowHEAAC)
        settings.set(SettingsKey.devicePlaybackSpeed, String(format: "%.2f", min(2.0, max(0.5, prefs.playbackSpeed))))
        settings.set(SettingsKey.deviceLoudnessNormalization, bool: prefs.loudnessNormalization)
        settings.set(SettingsKey.deviceMonoAudio, bool: prefs.monoAudio)
        settings.set(SettingsKey.deviceStereoBalance, String(format: "%.2f", min(1.0, max(-1.0, prefs.stereoBalance))))
        settings.set(SettingsKey.deviceEQEnabled, bool: prefs.eqEnabled)
        settings.set(SettingsKey.deviceEQPreset, prefs.eqPreset.rawValue)
        if let data = try? JSONEncoder().encode(EQPreset.clampedBands(prefs.eqBands)),
           let json = String(data: data, encoding: .utf8) {
            settings.set(SettingsKey.deviceEQBands, json)
        }
        settings.set(SettingsKey.deviceFallbackToCacheOnFailure, bool: prefs.fallbackToCacheOnFailure)
        let saved = devicePrefs()
        changes.publish(.devicePrefs(saved))
        return saved
    }

    public func deezerUserId() -> String? { settings.string(SettingsKey.deezerUserId) }
}

// MARK: - Profiles

/// What `ProfileManager` needs from the queue (implemented by `QueueManager`; attached by `DataServices`).
public protocol QueueProfileHandling: Sendable {
    /// Saves the live queue, runs `persist` (writes `profile.active`), loads `target`'s queue with a version bump and
    /// publishes `.queue`. A no-op (and `persist` is not called) when the live queue already belongs to `target`.
    func switchProfile(to target: ListenerProfile, persist: @Sendable () -> Void) async
    /// Reloads the live queue after the fresh profile's saved queue was deleted (only when it is the live one).
    func reloadAfterFreshReset() async
}

/// `ProfileService` (spec-server 6.4).
public final class ProfileManager: ProfileService, @unchecked Sendable {
    let db: SQLiteDatabase
    let settings: any KeyValueStore
    let clock: any Clock
    let changes: ChangeBroadcaster
    private let lock = NSLock()
    private var handler: (any QueueProfileHandling)?

    public init(db: SQLiteDatabase, settings: any KeyValueStore, clock: any Clock, changes: ChangeBroadcaster) {
        self.db = db; self.settings = settings; self.clock = clock; self.changes = changes
    }

    func attach(_ handler: any QueueProfileHandling) { lock.withLock { self.handler = handler } }
    private var queueHandler: (any QueueProfileHandling)? { lock.withLock { handler } }

    public func info() async -> ProfileInfo { currentInfo() }

    func currentInfo() -> ProfileInfo {
        let plays = (try? db.queryOne("SELECT COUNT(*) FROM history WHERE profile='fresh'"))?[0].int ?? 0
        return ProfileInfo(active: activeProfile(), freshPlays: Int(plays),
                           freshStartedAt: settings.string(SettingsKey.profileFreshStarted).flatMap { Int($0) })
    }

    public func setActive(_ profile: ListenerProfile) async throws -> ProfileInfo {
        let settings = self.settings
        let now = clock.unixNow()
        let persist: @Sendable () -> Void = {
            settings.set(SettingsKey.profileActive, profile.rawValue)
            if profile == .fresh && settings.string(SettingsKey.profileFreshStarted) == nil {
                settings.set(SettingsKey.profileFreshStarted, String(now))
            }
        }
        if let h = queueHandler {
            await h.switchProfile(to: profile, persist: persist)
        } else if activeProfile() != profile {
            persist()
        }
        let info = currentInfo()
        changes.publish(.profile(info))
        return info
    }

    public func resetFresh() async throws -> ProfileInfo {
        _ = try? db.execute("DELETE FROM history WHERE profile='fresh'")
        settings.deleteAll(withPrefix: SettingsKey.queue(.fresh))
        settings.deleteAll(withPrefix: SettingsKey.profileFreshVisitor)
        settings.set(SettingsKey.profileFreshStarted, String(clock.unixNow()))
        if let h = queueHandler { await h.reloadAfterFreshReset() }
        let info = currentInfo()
        changes.publish(.profile(info))
        return info
    }

    public func activeProfile() -> ListenerProfile {
        settings.string(SettingsKey.profileActive).flatMap(ListenerProfile.init(rawValue:)) ?? .main
    }
}

// MARK: - History

/// `HistoryService` over the `history` table (spec-server 4.3, 5.5).
public final class HistoryRepository: HistoryService, Sendable {
    let db: SQLiteDatabase
    let settings: any KeyValueStore
    public init(db: SQLiteDatabase, settings: any KeyValueStore) { self.db = db; self.settings = settings }

    var activeProfile: ListenerProfile {
        settings.string(SettingsKey.profileActive).flatMap(ListenerProfile.init(rawValue:)) ?? .main
    }

    public func history() async throws -> [HistoryEntry] {
        let rows = try db.query("""
            SELECT h.played_at, h.source, h.scrobbled, t.video_id, t.title, t.artist, t.album, t.duration, t.thumbnail
            FROM history h JOIN tracks t ON t.video_id = h.video_id WHERE h.profile = ?1
            ORDER BY h.played_at DESC, h.id DESC LIMIT 200
            """, [activeProfile.rawValue])
        return rows.compactMap { r in
            guard let track = TrackRepository.track(from: r, offset: 3) else { return nil }
            return HistoryEntry(playedAt: Int(r[0].int ?? 0), source: r[1].text ?? "youtube", scrobbled: r[2].int == 1, track: track)
        }
    }

    public func recentVideoIDs(limit: Int) async -> [String] { recent(limit: limit) }

    func recent(limit: Int) -> [String] {
        let rows = (try? db.query("SELECT video_id FROM history WHERE profile=?1 ORDER BY played_at DESC, id DESC LIMIT ?2",
                                  [activeProfile.rawValue, limit])) ?? []
        return rows.compactMap { $0[0].text }
    }
}

// MARK: - Missing audio

/// `MissingAudioStore`: an in-memory set mirroring `missing_audio` (spec-server 6.8).
public final class MissingAudioRepository: MissingAudioStore, @unchecked Sendable {
    let db: SQLiteDatabase
    let clock: any Clock
    let changes: ChangeBroadcaster
    private let lock = NSLock()
    private var ids: Set<String>

    public init(db: SQLiteDatabase, clock: any Clock, changes: ChangeBroadcaster) {
        self.db = db; self.clock = clock; self.changes = changes
        let rows = (try? db.query("SELECT video_id FROM missing_audio")) ?? []
        ids = Set(rows.compactMap { $0[0].text })
    }

    public func all() -> Set<String> { lock.withLock { ids } }

    public func mark(_ videoId: String, reason: String) {
        let snapshot: Set<String>? = lock.withLock {
            ids.insert(videoId).inserted ? ids : nil
        }
        guard let snapshot else { return }
        _ = try? db.execute("INSERT OR REPLACE INTO missing_audio(video_id, reason, at) VALUES(?1,?2,?3)",
                            [videoId, String(reason.prefix(300)), clock.unixNow()])
        changes.publish(.missing(snapshot))
    }

    public func clear(_ videoId: String) {
        let snapshot: Set<String>? = lock.withLock {
            ids.remove(videoId) != nil ? ids : nil
        }
        guard let snapshot else { return }
        _ = try? db.execute("DELETE FROM missing_audio WHERE video_id=?1", [videoId])
        changes.publish(.missing(snapshot))
    }

    // MARK: error-string helpers (services/missing.rs)

    /// YouTube limiting or blocking this device (it passes with time).
    public static func rateLimited(_ error: String) -> Bool {
        let e = error.lowercased()
        return ["try again later", "429", "too many requests", "rate-limit", "rate limit", "sign in to confirm"].contains { e.contains($0) }
    }

    /// The video itself can't be played (as opposed to a passing network or rate-limit problem).
    public static func videoGone(_ error: String) -> Bool {
        let e = error.lowercased()
        if rateLimited(e) { return false }
        return [
            "video unavailable", "private video", "this video is not available", "has been removed",
            "account associated with this video has been terminated", "copyright claim", "not available in your country",
            "members-only", "join this channel", "this video has been removed", "no longer available",
            "video is unavailable", "is not a valid url", "incomplete youtube id",
        ].contains { e.contains($0) }
    }
}

// MARK: - Source list helpers on the settings store

public extension SourceList {
    static func current(_ settings: any KeyValueStore) -> [SourcePref] {
        parse(stored: settings.string(SettingsKey.sources), preferPlex: settings.string(legacyPreferPlex))
    }
    static func youtubeEnabled(_ settings: any KeyValueStore) -> Bool {
        current(settings).contains { $0.id == .youtube && $0.on }
    }
}
