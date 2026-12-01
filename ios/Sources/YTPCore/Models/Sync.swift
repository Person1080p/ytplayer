import Foundation

/// Server connection and sync state (docs/SYNC.md 1.2), published as `DataChange.sync`.
public struct SyncStatus: Hashable, Sendable {
    public enum Reachability: Hashable, Sendable {
        case notConfigured, checking, reachable, unauthorized, outdated, blockedByATS, wrongServer
        case unreachable(String)
    }
    public enum CredentialState: Hashable, Sendable {
        case off, ok, noServerToken, insecureAddress, error(String)
    }

    public var reachability: Reachability
    public var activeURL: String?
    public var syncing: Bool
    /// Unix seconds.
    public var lastSyncAt: Int?
    public var lastError: String?
    /// Local rows not yet acknowledged by the server.
    public var pending: Int
    public var credentials: CredentialState
    public var cache: CacheSyncState

    public init(reachability: Reachability = .notConfigured, activeURL: String? = nil, syncing: Bool = false, lastSyncAt: Int? = nil,
                lastError: String? = nil, pending: Int = 0, credentials: CredentialState = .off, cache: CacheSyncState = CacheSyncState()) {
        self.reachability = reachability; self.activeURL = activeURL; self.syncing = syncing; self.lastSyncAt = lastSyncAt
        self.lastError = lastError; self.pending = pending; self.credentials = credentials; self.cache = cache
    }
}

public struct CacheSyncState: Hashable, Sendable {
    public var pinnedFiles: Int
    public var pinnedBytes: Int64
    public var capBytes: Int64
    public var downloading: Bool
    /// Why the server doesn't take uploads (nil = it does, or unknown).
    public var uploadsBlockedReason: String?
    /// The server's cache retention in hours (-1 = forever), nil when unknown.
    public var serverCacheHours: Int?
    public init(pinnedFiles: Int = 0, pinnedBytes: Int64 = 0, capBytes: Int64 = 0, downloading: Bool = false,
                uploadsBlockedReason: String? = nil, serverCacheHours: Int? = nil) {
        self.pinnedFiles = pinnedFiles; self.pinnedBytes = pinnedBytes; self.capBytes = capBytes
        self.downloading = downloading; self.uploadsBlockedReason = uploadsBlockedReason; self.serverCacheHours = serverCacheHours
    }
}

/// A finished file in the audio cache (root play copy or `pinned/` download).
public struct LocalCacheFile: Hashable, Sendable {
    public var videoId: String
    public var url: URL
    public var bytes: Int64
    /// Unix seconds.
    public var modified: Int
    public var pinned: Bool
    public init(videoId: String, url: URL, bytes: Int64, modified: Int, pinned: Bool) {
        self.videoId = videoId; self.url = url; self.bytes = bytes; self.modified = modified; self.pinned = pinned
    }
}
