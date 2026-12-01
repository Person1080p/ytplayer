import Foundation

/// User preferences (spec-server 4.2 / 6.2). Stored in the SQLite `settings` table under the `prefs.*` keys.
/// Validation (`importPace`, `audioCacheHours` in -1...720, `sources` each exactly once) lives in YTPData.
public struct Prefs: Codable, Hashable, Sendable {
    public enum LastfmSync: String, Codable, Sendable, CaseIterable { case off, pull, both }
    public enum ImportPace: String, Codable, Sendable, CaseIterable {
        case original, normal, slow
        case verySlow = "very_slow"
        /// Base gap between background InnerTube requests, ms.
        public var baseGapMs: Int {
            switch self {
            case .original: return 0
            case .normal: return 3000
            case .slow: return 6000
            case .verySlow: return 12000
            }
        }
    }

    public var sources: [SourcePref]
    public var scrobble: Bool
    public var reportYoutube: Bool
    public var loveOnLastfm: Bool
    public var lastfmSync: LastfmSync
    public var logYoutube: Bool
    /// Server default is `slow` (the web UI comment that guessed `normal` is wrong).
    public var importPace: ImportPace
    /// 0 off, -1 forever, default 3, max 720.
    public var audioCacheHours: Int
    public var deezer: Bool

    public init(sources: [SourcePref] = SourcePref.defaults, scrobble: Bool = true, reportYoutube: Bool = true,
                loveOnLastfm: Bool = true, lastfmSync: LastfmSync = .off, logYoutube: Bool = false,
                importPace: ImportPace = .slow, audioCacheHours: Int = 3, deezer: Bool = false) {
        self.sources = sources
        self.scrobble = scrobble
        self.reportYoutube = reportYoutube
        self.loveOnLastfm = loveOnLastfm
        self.lastfmSync = lastfmSync
        self.logYoutube = logYoutube
        self.importPace = importPace
        self.audioCacheHours = audioCacheHours
        self.deezer = deezer
    }

    public static let `default` = Prefs()

    public func isOn(_ source: SourceId) -> Bool { sources.first { $0.id == source }?.on ?? true }
    public var youtubeEnabled: Bool { isOn(.youtube) }
    /// The ids of the sources that are on, in priority order.
    public var enabledOrder: [SourceId] { sources.filter(\.on).map(\.id) }
}

public enum QualityPref: String, Codable, Sendable, CaseIterable {
    case auto, high, normal, low

    /// Manual budgets in kbps (nil = no limit). `auto` is computed (spec-playback 2.3).
    public var manualBudget: Int? {
        switch self {
        case .auto, .high: return nil
        case .normal: return 96
        case .low: return 48
        }
    }
}

public enum AudioLevel: String, Codable, Sendable, CaseIterable {
    case high, medium, low
    public static func forBudget(_ kbps: Int?) -> AudioLevel {
        guard let k = kbps else { return .high }
        return k >= 128 ? .high : k >= 64 ? .medium : .low
    }
}

/// Preferences that the web kept per device ("this device only"). Stored under `device.*` settings keys.
public struct DevicePrefs: Codable, Hashable, Sendable {
    public var quality: QualityPref
    /// 0...12 seconds, 0 = off (gapless AVQueuePlayer path).
    public var crossfadeSeconds: Int
    /// Experimental: allow HE-AAC itag 139 for Medium/Low (spec-playback quirk 6). Off until verified on device.
    public var allowHEAAC: Bool

    public init(quality: QualityPref = .auto, crossfadeSeconds: Int = 0, allowHEAAC: Bool = false) {
        self.quality = quality
        self.crossfadeSeconds = crossfadeSeconds
        self.allowHEAAC = allowHEAAC
    }

    public static let `default` = DevicePrefs()
}
