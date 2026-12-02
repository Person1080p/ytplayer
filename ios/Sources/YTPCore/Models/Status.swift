import Foundation

/// A cookie as read from the sign-in WKWebView's `WKHTTPCookieStore` (converted from `HTTPCookie` in the app target).
public struct BrowserCookie: Codable, Hashable, Sendable {
    public var name: String
    public var value: String
    /// As reported by WebKit, may carry a leading dot (`.youtube.com`).
    public var domain: String
    public var path: String
    public var expiresAt: Date?
    public var secure: Bool
    public init(name: String, value: String, domain: String, path: String = "/", expiresAt: Date? = nil, secure: Bool = true) {
        self.name = name; self.value = value; self.domain = domain; self.path = path; self.expiresAt = expiresAt; self.secure = secure
    }
}

/// YouTube Music sign-in state (spec-server 1.5 `ytmusic`, adapted).
public struct YouTubeAuthState: Codable, Hashable, Sendable {
    /// A saved cookie with a SAPISID exists.
    public var authenticated: Bool
    /// `authenticated` and the active profile is `main`.
    public var activeNow: Bool
    /// `webview` or `manual`.
    public var source: String?
    public var account: String?
    public var syncedAt: Int?
    public var syncError: String?
    /// Unix seconds since YouTube answers as signed out (`ytmusic.session_expired`).
    public var expiredSince: Int?
    /// From `account/account_menu` (cached, refreshed daily): display name, `@handle`, photo URL.
    public var accountName: String?
    public var accountHandle: String?
    public var accountPhoto: String?
    /// Unix seconds of the last time YouTube accepted the saved sign-in (`ytmusic.verified_at`).
    public var verifiedAt: Int?

    public init(authenticated: Bool = false, activeNow: Bool = false, source: String? = nil, account: String? = nil,
                syncedAt: Int? = nil, syncError: String? = nil, expiredSince: Int? = nil,
                accountName: String? = nil, accountHandle: String? = nil, accountPhoto: String? = nil, verifiedAt: Int? = nil) {
        self.authenticated = authenticated; self.activeNow = activeNow; self.source = source; self.account = account
        self.syncedAt = syncedAt; self.syncError = syncError; self.expiredSince = expiredSince
        self.accountName = accountName; self.accountHandle = accountHandle; self.accountPhoto = accountPhoto
        self.verifiedAt = verifiedAt
    }

    public static let signedOut = YouTubeAuthState()
}

public struct BuildVersion: Codable, Hashable, Sendable {
    public var version: String
    public var build: String
    public var commit: String?
    public var builtAt: Int?
    public init(version: String = "1.0.0", build: String = "1", commit: String? = nil, builtAt: Int? = nil) {
        self.version = version; self.build = build; self.commit = commit; self.builtAt = builtAt
    }
}

public struct AudioCacheStats: Codable, Hashable, Sendable {
    public var available: Bool
    public var hours: Int
    public var files: Int
    public var bytes: Int64
    public init(available: Bool = true, hours: Int = 3, files: Int = 0, bytes: Int64 = 0) {
        self.available = available; self.hours = hours; self.files = files; self.bytes = bytes
    }
}

/// Everything the Settings screen and the source-aware screens need. Assembled on device from the individual
/// services (no `/status` call); see `StatusProviding`. Server-only fields (yt-dlp, tailscale, publicUrl,
/// spotify export dirs) are dropped.
public struct AppStatus: Codable, Hashable, Sendable {
    public var ytmusic: YouTubeAuthState
    public var plex: PlexInfo
    public var jellyfin: JellyfinInfo
    public var lastfm: LastFmInfo
    public var folder: FolderState
    public var deezerUserId: String?
    public var prefs: Prefs
    public var device: DevicePrefs
    public var audioCache: AudioCacheStats
    public var profile: ProfileInfo
    public var version: BuildVersion

    public init(ytmusic: YouTubeAuthState = .signedOut, plex: PlexInfo = PlexInfo(), jellyfin: JellyfinInfo = JellyfinInfo(),
                lastfm: LastFmInfo = LastFmInfo(), folder: FolderState = FolderState(), deezerUserId: String? = nil,
                prefs: Prefs = .default, device: DevicePrefs = .default, audioCache: AudioCacheStats = AudioCacheStats(),
                profile: ProfileInfo = ProfileInfo(), version: BuildVersion = BuildVersion()) {
        self.ytmusic = ytmusic; self.plex = plex; self.jellyfin = jellyfin; self.lastfm = lastfm; self.folder = folder
        self.deezerUserId = deezerUserId; self.prefs = prefs; self.device = device; self.audioCache = audioCache
        self.profile = profile; self.version = version
    }

    /// `sourceConnected` (web serverStatus.ts): local = folder ready, plex/jellyfin = connected, youtube = always.
    public func isConnected(_ source: SourceId) -> Bool {
        switch source {
        case .plex: return plex.connected
        case .jellyfin: return jellyfin.connected
        case .local: return folder.state == .ready && folder.tracks > 0
        case .youtube: return true
        }
    }
}
