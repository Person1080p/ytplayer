import Foundation

/// Keys of the SQLite `settings` table shared between modules (spec-server 4.2). Secrets are in `SecretKey`.
public enum SettingsKey {
    // prefs.* (YTPData encodes/decodes `Prefs`)
    public static let scrobble = "prefs.scrobble"
    public static let reportYoutube = "prefs.report_youtube"
    public static let loveOnLastfm = "prefs.love_on_lastfm"
    public static let lastfmSyncMode = "prefs.lastfm_sync_mode"
    public static let importPace = "prefs.import_pace"
    public static let sources = "prefs.sources"
    public static let audioCacheHours = "prefs.audio_cache_hours"
    public static let logYoutube = "prefs.log_youtube"
    public static let deezer = "prefs.deezer"
    public static let deezerUserId = "deezer.user_id"

    // device-only prefs (web localStorage)
    public static let deviceQuality = "device.quality"
    public static let deviceWifiQuality = "device.wifi_quality"
    public static let deviceCellularQuality = "device.cellular_quality"
    public static let deviceOfflineMode = "device.offline_mode"
    public static let deviceDownloadOverWifiOnly = "device.download_over_wifi_only"
    public static let deviceCrossfade = "device.crossfade"
    public static let deviceAllowHEAAC = "device.allow_heaac"
    public static let devicePlaybackSpeed = "device.playback_speed"
    public static let deviceLoudnessNormalization = "device.loudness_normalization"
    public static let deviceMonoAudio = "device.mono_audio"
    public static let deviceStereoBalance = "device.stereo_balance"
    public static let deviceEQEnabled = "device.eq_enabled"
    public static let deviceEQPreset = "device.eq_preset"
    public static let deviceEQBands = "device.eq_bands"
    public static let deviceFallbackToCacheOnFailure = "device.fallback_to_cache_on_failure"
    public static let deviceSpeedEstimate = "device.speed_estimate"   // JSON {kbps, at, interface}
    public static let connectDeviceName = "connect.device_name"

    // YouTube sign-in (the cookie itself is SecretKey.ytmusicCookie)
    public static let ytCookiePrefix = "ytmusic.cookie"
    public static let ytCookieSource = "ytmusic.cookie_source"
    public static let ytCookieSyncedAt = "ytmusic.cookie_synced_at"
    public static let ytCookieAccount = "ytmusic.cookie_account"
    public static let ytCookieSyncError = "ytmusic.cookie_sync_error"
    public static let ytAccountName = "ytmusic.account_name"
    public static let ytAccountHandle = "ytmusic.account_handle"
    public static let ytAccountPhoto = "ytmusic.account_photo"
    public static let ytAccountInfoAt = "ytmusic.account_info_at"
    public static let ytVerifiedAt = "ytmusic.verified_at"
    public static let ytAccountPrefix = "ytmusic.account_"
    public static let ytSessionExpired = "ytmusic.session_expired"
    public static let ytVisitorMain = "ytmusic.visitor"                  // new: visitorData of the main profile
    public static let ytResolverLastClient = "ytmusic.resolver_client"   // new: last InnerTube client that played

    // profiles
    public static let profileActive = "profile.active"
    public static let profileFreshVisitor = "profile.fresh.visitor"
    public static let profileFreshStarted = "profile.fresh.started"

    // queue
    public static func queue(_ profile: ListenerProfile) -> String { profile == .main ? "queue.state" : "queue.state.fresh" }

    // Last.fm non-secret
    public static let lastfmUsername = "lastfm.username"
    public static let lastfmSyncLastRun = "lastfm.sync_last_run"

    // Extra scrobble targets (non-secret; the tokens are in SecretKey). Per-target preference toggles sync via syncedSettingsKeys.
    public static func scrobbleTargetEnabled(_ id: String) -> String { "scrobble.target.\(id).enabled" }
    /// Per-service feature toggles & sync state. Last.fm maps to the existing synced `prefs.*` / `lastfm.*` keys.
    public static func scrobbleLoveEnabled(_ id: String) -> String { id == "lastfm" ? loveOnLastfm : "scrobble.target.\(id).love" }
    public static func scrobbleSyncMode(_ id: String) -> String { id == "lastfm" ? lastfmSyncMode : "scrobble.target.\(id).sync_mode" }
    public static func scrobbleSyncLastRun(_ id: String) -> String { id == "lastfm" ? lastfmSyncLastRun : "scrobble.target.\(id).sync_last_run" }
    public static func scrobblePlaylistsEnabled(_ id: String) -> String { "scrobble.target.\(id).playlists" }
    public static func scrobbleRecommendationsEnabled(_ id: String) -> String { "scrobble.target.\(id).recommendations" }
    public static let listenbrainzUsername = "scrobble.listenbrainz.username"
    public static let librefmUsername = "scrobble.librefm.username"
    public static let customScrobbleURL = "scrobble.custom.url"
    public static let customScrobbleUsername = "scrobble.custom.username"

    // Plex / Jellyfin non-secret
    public static let plexClientId = "plex.client_id"
    public static let plexURL = "plex.url"
    public static let jellyfinURL = "jellyfin.url"
    public static let jellyfinUserId = "jellyfin.user_id"
    public static let jellyfinUser = "jellyfin.user"
    public static let jellyfinServerName = "jellyfin.server_name"
    public static let jellyfinDeviceId = "jellyfin.device_id"

    // music folder
    public static let folderBookmark = "folder.bookmark"   // base64 security-scoped bookmark
    public static let folderName = "folder.name"
    public static let folderLastScan = "folder.last_scan"

    public static let resolverVersion = "resolver.version"

    // server sync (docs/SYNC.md §1.1). None of the `sync.*` keys is synced.
    public static let syncServerURLs = "sync.server_urls"          // JSON array of strings
    public static let syncEnabled = "sync.enabled"
    public static let syncCredentials = "sync.credentials"
    public static let syncCredentialsHTTP = "sync.credentials_http"
    public static let syncCacheDownload = "sync.cache_download"
    public static let syncCacheUpload = "sync.cache_upload"
    public static let syncCacheCapMB = "sync.cache_cap_mb"
    public static let syncDeviceId = "sync.device_id"
    public static let syncServerId = "sync.server_id"
    public static let syncCursor = "sync.cursor"
    public static let syncClockOffsetMs = "sync.clock_offset_ms"
    public static let syncFirstDone = "sync.first_done"
    public static let syncLastSyncAt = "sync.last_sync_at"
    public static let syncLastError = "sync.last_error"
    public static let syncTriggersVersion = "sync.triggers_version"
    public static func syncCredFingerprint(_ service: String) -> String { "sync.cred.\(service)" }

    /// The shared prefs that sync as settings (docs/SYNC.md §2.4); identical on the server.
    public static let syncedSettingsKeys: [String] = [
        "prefs.scrobble", "prefs.report_youtube", "prefs.love_on_lastfm", "prefs.lastfm_sync_mode",
        "prefs.import_pace", "prefs.sources", "prefs.deezer", "deezer.user_id",
        "prefs.artwork_sources",
        "scrobble.target.lastfm.playlists", "scrobble.target.lastfm.recommendations",
        "scrobble.target.listenbrainz.enabled", "scrobble.target.listenbrainz.love",
        "scrobble.target.listenbrainz.sync_mode", "scrobble.target.listenbrainz.playlists",
        "scrobble.target.listenbrainz.recommendations",
        "scrobble.target.librefm.enabled", "scrobble.target.librefm.love",
        "scrobble.target.librefm.sync_mode", "scrobble.target.librefm.playlists",
        "scrobble.target.librefm.recommendations",
        "scrobble.target.custom.enabled", "scrobble.target.custom.love",
        "scrobble.target.custom.sync_mode", "scrobble.target.custom.playlists",
        "scrobble.target.custom.recommendations",
    ]
}
