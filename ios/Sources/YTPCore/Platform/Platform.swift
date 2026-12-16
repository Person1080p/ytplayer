import Foundation

// MARK: - Secrets

/// Keychain on iOS (`KeychainSecretStore` in the app target), in-memory in tests.
/// Keys: see `SecretKey`. Values are never logged.
public protocol SecretStore: Sendable {
    func secret(_ key: String) -> String?
    func setSecret(_ key: String, _ value: String?)
}

public enum SecretKey {
    public static let ytmusicCookie = "ytmusic.cookie"
    public static let plexToken = "plex.token"
    public static let plexAccountToken = "plex.account_token"
    public static let jellyfinToken = "jellyfin.token"
    public static let lastfmSessionKey = "lastfm.session_key"
    public static let lastfmApiKey = "lastfm.api_key"
    public static let lastfmApiSecret = "lastfm.api_secret"
    public static let syncServerToken = "sync.server_token"
    /// Extra scrobble targets (never server-synced; included in the opt-in backup secrets).
    public static let listenbrainzToken = "scrobble.listenbrainz.token"
    public static let librefmSessionKey = "scrobble.librefm.session_key"
    public static let customScrobbleToken = "scrobble.custom.token"
    public static let all = [ytmusicCookie, plexToken, plexAccountToken, jellyfinToken, lastfmSessionKey, lastfmApiKey, lastfmApiSecret, syncServerToken,
                             listenbrainzToken, librefmSessionKey, customScrobbleToken]
}

public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]
    public init(_ values: [String: String] = [:]) { self.values = values }
    public func secret(_ key: String) -> String? { lock.withLock { values[key] } }
    public func setSecret(_ key: String, _ value: String?) { lock.withLock { values[key] = value } }
}

// MARK: - Clock

/// Injected time source. `sleep` is how retry/backoff/pacing waits, so tests can fast-forward.
public protocol Clock: Sendable {
    func now() -> Date
    func sleep(seconds: Double) async throws
}

public extension Clock {
    /// Unix seconds.
    func unixNow() -> Int { Int(now().timeIntervalSince1970) }
}

public struct SystemClock: Clock {
    public init() {}
    public func now() -> Date { Date() }
    public func sleep(seconds: Double) async throws {
        guard seconds > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

/// Test clock: `sleep` advances time instantly and records the requested durations.
public final class ManualClock: Clock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private var _sleeps: [Double] = []
    public init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) { current = start }
    public func now() -> Date { lock.withLock { current } }
    public func sleep(seconds: Double) async throws { lock.withLock { _sleeps.append(seconds); current += seconds } }
    public func advance(_ seconds: Double) { lock.withLock { current += seconds } }
    public func set(_ date: Date) { lock.withLock { current = date } }
    public var sleeps: [Double] { lock.withLock { _sleeps } }
}

// MARK: - Randomness

/// Injected randomness (uids, jitter, cpn, shuffles, session ids).
public protocol RandomSource: Sendable {
    func nextUInt64() -> UInt64
}

public extension RandomSource {
    /// Uniform double in [0, 1).
    func unit() -> Double { Double(nextUInt64() >> 11) / Double(1 << 53) }
    /// Uniform int in [0, upperBound).
    func int(below upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(nextUInt64() % UInt64(upperBound))
    }
    func shuffled<T>(_ items: [T]) -> [T] {
        var a = items
        guard a.count > 1 else { return a }
        for i in stride(from: a.count - 1, to: 0, by: -1) { a.swapAt(i, int(below: i + 1)) }
        return a
    }
    /// `n` chars from `alphabet`.
    func string(length n: Int, alphabet: String) -> String {
        let chars = Array(alphabet)
        return String((0..<n).map { _ in chars[int(below: chars.count)] })
    }
    /// 12 lowercase hex chars (queue item uid).
    func queueUID() -> String { string(length: 12, alphabet: "0123456789abcdef") }
    /// 16 base36 chars (playback session id).
    func sessionID() -> String { string(length: 16, alphabet: "0123456789abcdefghijklmnopqrstuvwxyz") }
}

public struct SystemRandom: RandomSource {
    public init() {}
    public func nextUInt64() -> UInt64 { UInt64.random(in: .min ... .max) }
}

/// Deterministic SplitMix64 for tests.
public final class SeededRandom: RandomSource, @unchecked Sendable {
    private let lock = NSLock()
    private var state: UInt64
    public init(seed: UInt64) { state = seed }
    public func nextUInt64() -> UInt64 {
        lock.withLock {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}

// MARK: - Request context

public enum RequestPriority: String, Sendable {
    /// A screen waits for the answer: 1 retry, never waits on a cooldown longer than 5 s.
    case interactive
    /// Imports, syncs, autofill, retries: paced by `Prefs.importPace`, up to 4 retries.
    case background
}

/// Task-local request metadata, so background jobs mark every InnerTube call they cause without threading
/// a parameter through every API: `RequestContext.$priority.withValue(.background) { … }`.
public enum RequestContext {
    @TaskLocal public static var priority: RequestPriority = .interactive
    /// Who caused the request (request log "origin": "home", "import", "autofill", …).
    @TaskLocal public static var origin: String = "ui"
}

// MARK: - Notifications to the user

/// Toasts raised by non-UI code (player: "Couldn't play …, skipping"; imports: "… import started").
public protocol UserNotifying: Sendable {
    func toast(_ message: String)
}

public struct SilentNotifier: UserNotifying {
    public init() {}
    public func toast(_ message: String) {}
}

// MARK: - Paths

/// On-device storage layout. iOS: `base` = Application Support/YTP (database, yt-dlp, art; not visible to the user);
/// `documents` = the app's Documents folder, which the Files app shows (On My iPhone, YTP Music).
public struct AppPaths: Hashable, Sendable {
    public var base: URL
    public var documents: URL
    public init(base: URL, documents: URL? = nil) {
        self.base = base
        self.documents = documents ?? base.appendingPathComponent("Documents", isDirectory: true)
    }

    public var database: URL { base.appendingPathComponent("ytp.sqlite3") }
    /// Visible cache of YouTube plays (`Artist - Title [id].m4a`); songs synced from the server are in `Synced/`.
    public var audioCache: URL { documents.appendingPathComponent("Cache", isDirectory: true) }
    /// Where the cache lived before it moved to Documents (migrated on first launch).
    public var legacyAudioCache: URL { base.appendingPathComponent("audio-cache", isDirectory: true) }
    /// Partial downloads from the server (not visible).
    public var syncInbox: URL { base.appendingPathComponent("sync-inbox", isDirectory: true) }
    /// The app's own music folder: files the user drops in with Files are the local library, no permission needed.
    public var appMusic: URL { documents.appendingPathComponent("Music", isDirectory: true) }
    /// Embedded cover art extracted from the music folder.
    public var folderArt: URL { base.appendingPathComponent("folder-art", isDirectory: true) }
    /// User-picked custom photos for manual artwork overrides (`ytp-custom://<filename>`).
    public var customArt: URL { base.appendingPathComponent("custom-art", isDirectory: true) }
    /// Image cache for remote artwork.
    public var artwork: URL { base.appendingPathComponent("art", isDirectory: true) }

    /// Application Support/YTP on Apple platforms, a temp dir elsewhere.
    public static func defaultBase() -> URL {
        #if os(iOS) || os(macOS)
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        #else
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        #endif
        return root.appendingPathComponent("YTP", isDirectory: true)
    }

    /// The app's Documents folder (shown in Files), a temp dir elsewhere.
    public static func defaultDocuments() -> URL {
        #if os(iOS) || os(macOS)
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        #else
        return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("YTP-Documents", isDirectory: true)
        #endif
    }

    public static func standard() -> AppPaths { AppPaths(base: defaultBase(), documents: defaultDocuments()) }
}

// MARK: - Logging

public enum Log {
    /// Lightweight logging; never pass secrets. Replace with os.Logger in the app if wanted.
    public static func info(_ message: @autoclosure () -> String, file: String = #fileID) {
        #if DEBUG
        print("[\(file)] \(message())")
        #endif
    }

    public static func warn(_ message: @autoclosure () -> String, file: String = #fileID) {
        print("[warn][\(file)] \(message())")
    }
}
