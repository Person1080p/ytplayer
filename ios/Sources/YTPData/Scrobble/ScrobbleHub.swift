import Foundation
import YTPCore

public struct ScrobbleTargetStatus: Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var connected: Bool
    public var enabled: Bool
    public var loveEnabled: Bool
    public var syncMode: Prefs.LastfmSync
    public var playlistsEnabled: Bool
    public var recommendationsEnabled: Bool
    public var supportsCustomPlaylists: Bool
    public var username: String?
    public var queued: Int
}

/// All scrobble targets plus their per-service feature toggles. The global "Scrobble" pref, Fresh start and the active
/// profile are applied by `PlaybackReporter`; this manages every scrobbling service on equal footing.
public final class ScrobbleHub: @unchecked Sendable {
    public let lastfm: LastFmTarget
    public let listenBrainz: ListenBrainzTarget
    public let libreFm: LibreFmTarget
    public let custom: ListenBrainzTarget
    public let targets: [any ScrobbleTarget]
    let settings: any KeyValueStore
    let queue: ScrobbleQueue
    let changes: ChangeBroadcaster?

    public init(lastfm: LastFmClient, http: any HTTPTransport, settings: any KeyValueStore, secrets: any SecretStore,
                db: SQLiteDatabase, cache: (any ResponseCacheStore)? = nil, clock: any Clock,
                changes: ChangeBroadcaster? = nil) {
        self.settings = settings
        self.changes = changes
        self.lastfm = LastFmTarget(client: lastfm)
        listenBrainz = ListenBrainzTarget(id: ScrobbleTargetID.listenbrainz, displayName: "ListenBrainz", http: http, settings: settings, secrets: secrets,
                                          cache: cache, clock: clock, tokenKey: SecretKey.listenbrainzToken, usernameKey: SettingsKey.listenbrainzUsername,
                                          baseURL: { ListenBrainzTarget.officialBase })
        libreFm = LibreFmTarget(http: http, settings: settings, secrets: secrets, cache: cache, clock: clock)
        custom = ListenBrainzTarget(id: ScrobbleTargetID.custom, displayName: "Custom server", http: http, settings: settings, secrets: secrets,
                                    cache: cache, clock: clock, tokenKey: SecretKey.customScrobbleToken, usernameKey: SettingsKey.customScrobbleUsername,
                                    baseURL: { settings.string(SettingsKey.customScrobbleURL) })
        targets = [self.lastfm, listenBrainz, libreFm, custom]
        queue = ScrobbleQueue(db: db, clock: clock)
    }

    public func target(_ id: String) -> (any ScrobbleTarget)? { targets.first { $0.id == id } }

    /// Connected and switched on for scrobbling.
    public func isEnabled(_ t: any ScrobbleTarget) -> Bool { t.isConnected && t.toggleOn(settings) }
    public var enabledTargets: [any ScrobbleTarget] { targets.filter(isEnabled) }
    public var connectedTargets: [any ScrobbleTarget] { targets.filter(\.isConnected) }
    public var loveTargets: [any ScrobbleTarget] { targets.filter { $0.isConnected && $0.loveToggleOn(settings) } }
    public var playlistTargets: [any ScrobbleTarget] { targets.filter { $0.isConnected && $0.playlistsToggleOn(settings) } }
    public var recommendationTargets: [any ScrobbleTarget] { targets.filter { $0.isConnected && $0.recommendationsToggleOn(settings) } }

    public func isPlaylistsEnabled(_ id: String) -> Bool {
        target(id)?.playlistsToggleOn(settings) ?? true
    }

    public func setEnabled(_ id: String, _ on: Bool) {
        settings.set(SettingsKey.scrobbleTargetEnabled(id), bool: on)
        changes?.publish(.lastfm)
    }

    public func setLoveEnabled(_ id: String, _ on: Bool) {
        settings.set(SettingsKey.scrobbleLoveEnabled(id), bool: on)
        notifyPrefChange(id)
    }

    public func setSyncMode(_ id: String, _ mode: Prefs.LastfmSync) {
        settings.set(SettingsKey.scrobbleSyncMode(id), mode.rawValue)
        notifyPrefChange(id)
    }

    public func setPlaylistsEnabled(_ id: String, _ on: Bool) {
        settings.set(SettingsKey.scrobblePlaylistsEnabled(id), bool: on)
        changes?.publish(.scrobblePlaylists)
        changes?.publish(.lastfm)
    }

    public func setRecommendationsEnabled(_ id: String, _ on: Bool) {
        settings.set(SettingsKey.scrobbleRecommendationsEnabled(id), bool: on)
        changes?.publish(.lastfm)
    }

    private func notifyPrefChange(_ id: String) {
        if id == ScrobbleTargetID.lastfm, let changes {
            let prefs = SettingsManager(settings: settings, changes: changes).prefs()
            changes.publish(.prefs(prefs))
        }
        changes?.publish(.lastfm)
    }

    public func status() -> [ScrobbleTargetStatus] {
        targets.map {
            ScrobbleTargetStatus(
                id: $0.id,
                name: $0.displayName,
                connected: $0.isConnected,
                enabled: isEnabled($0),
                loveEnabled: $0.loveToggleOn(settings),
                syncMode: $0.syncMode(settings),
                playlistsEnabled: $0.playlistsToggleOn(settings),
                recommendationsEnabled: $0.recommendationsToggleOn(settings),
                supportsCustomPlaylists: $0.supportsCustomPlaylists,
                username: $0.username,
                queued: queue.count(target: $0.id)
            )
        }
    }

    /// "Last.fm, ListenBrainz" for the root Settings row; "Off" when nothing is on.
    public func summary() -> String {
        let on = enabledTargets.map(\.displayName)
        return on.isEmpty ? (targets.contains { $0.isConnected } ? "Off" : "Not set up") : on.joined(separator: ", ")
    }

    /// Drops the unsent listens of a target (on disconnect, so they never reach a different account).
    public func discardQueue(_ id: String) { queue.clear(target: id) }
}

/// The per-target persistent retry queue (`scrobble_queue`).
struct ScrobbleQueue: Sendable {
    struct Row: Sendable { var id: Int64; var listen: ScrobbleListen; var historyId: Int64?; var attempts: Int }
    let db: SQLiteDatabase
    let clock: any Clock

    func enqueue(target: String, listen: ScrobbleListen, historyId: Int64?) {
        guard let data = try? JSONEncoder().encode(listen), let json = String(data: data, encoding: .utf8) else { return }
        _ = try? db.execute("INSERT INTO scrobble_queue(target, payload, created_at, attempts, next_at, history_id) VALUES(?1,?2,?3,0,?4,?5)",
                            [target, json, listen.listenedAt, clock.unixNow(), historyId])
    }

    /// Oldest first; only rows whose backoff has elapsed and that are inside the expiry window.
    func due(target: String, limit: Int, cutoff: Int) -> [Row] {
        let rows = (try? db.query("SELECT id, payload, history_id, attempts FROM scrobble_queue WHERE target=?1 AND next_at<=?2 AND created_at>?3 ORDER BY created_at, id LIMIT ?4",
                                  [target, clock.unixNow(), cutoff, limit])) ?? []
        return rows.compactMap { r in
            guard let id = r[0].int, let json = r[1].text, let listen = try? JSONDecoder().decode(ScrobbleListen.self, from: Data(json.utf8)) else { return nil }
            return Row(id: id, listen: listen, historyId: r[2].int, attempts: Int(r[3].int ?? 0))
        }
    }

    func delete(_ ids: [Int64]) {
        for id in ids { _ = try? db.execute("DELETE FROM scrobble_queue WHERE id=?1", [id]) }
    }

    /// Exponential backoff (1 min doubling to 1 h) unless the server said how long to wait.
    func fail(_ rows: [Row], retryAfter: Int?) {
        let now = clock.unixNow()
        for r in rows {
            let wait = retryAfter ?? min(3600, 60 * (1 << min(r.attempts, 6)))
            _ = try? db.execute("UPDATE scrobble_queue SET attempts=attempts+1, next_at=?2 WHERE id=?1", [r.id, now + wait])
        }
    }

    func purgeExpired(cutoff: Int) { _ = try? db.execute("DELETE FROM scrobble_queue WHERE created_at<=?1", [cutoff]) }
    func count(target: String) -> Int { Int((try? db.queryOne("SELECT COUNT(*) FROM scrobble_queue WHERE target=?1", [target]))?[0].int ?? 0) }
    func clear(target: String) { _ = try? db.execute("DELETE FROM scrobble_queue WHERE target=?1", [target]) }
    func hasRows(historyId: Int64) -> Bool {
        (try? db.queryOne("SELECT 1 FROM scrobble_queue WHERE history_id=?1 LIMIT 1", [historyId])) != nil
    }
}
