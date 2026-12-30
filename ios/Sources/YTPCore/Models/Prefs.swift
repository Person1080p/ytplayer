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
    /// Separate quality budgets for Wi-Fi vs. Cellular connections.
    public var wifiQuality: QualityPref
    public var cellularQuality: QualityPref
    /// When enabled, playback only uses cached / explicitly downloaded / local folder tracks without network streaming.
    public var offlineMode: Bool
    /// Prevent explicit downloads from using cellular data.
    public var downloadOverWifiOnly: Bool
    /// 0...12 seconds, 0 = off (gapless AVQueuePlayer path).
    public var crossfadeSeconds: Int
    /// Experimental: allow HE-AAC itag 139 for Medium/Low (spec-playback quirk 6). Off until verified on device.
    public var allowHEAAC: Bool
    /// Playback speed (0.5×–2.0×).
    public var playbackSpeed: Double
    /// Sound Check / ReplayGain loudness normalization.
    public var loudnessNormalization: Bool
    /// Downmix stereo to mono.
    public var monoAudio: Bool
    /// Stereo L–R balance (-1.0 full left ... 0.0 center ... +1.0 full right).
    public var stereoBalance: Double
    /// Multi-band equalizer state.
    public var eqEnabled: Bool
    public var eqPreset: EQPreset
    public var eqBands: [Double]
    /// Automatically shuffle local cached/folder songs after 3 consecutive YouTube playback failures.
    public var fallbackToCacheOnFailure: Bool

    public init(
        quality: QualityPref = .auto,
        wifiQuality: QualityPref? = nil,
        cellularQuality: QualityPref = .normal,
        offlineMode: Bool = false,
        downloadOverWifiOnly: Bool = true,
        crossfadeSeconds: Int = 0,
        allowHEAAC: Bool = false,
        playbackSpeed: Double = 1.0,
        loudnessNormalization: Bool = true,
        monoAudio: Bool = false,
        stereoBalance: Double = 0.0,
        eqEnabled: Bool = false,
        eqPreset: EQPreset = .flat,
        eqBands: [Double] = EQPreset.flat.defaultBands,
        fallbackToCacheOnFailure: Bool = true
    ) {
        self.quality = quality
        self.wifiQuality = wifiQuality ?? quality
        self.cellularQuality = cellularQuality
        self.offlineMode = offlineMode
        self.downloadOverWifiOnly = downloadOverWifiOnly
        self.crossfadeSeconds = crossfadeSeconds
        self.allowHEAAC = allowHEAAC
        self.playbackSpeed = min(2.0, max(0.5, playbackSpeed))
        self.loudnessNormalization = loudnessNormalization
        self.monoAudio = monoAudio
        self.stereoBalance = min(1.0, max(-1.0, stereoBalance))
        self.eqEnabled = eqEnabled
        self.eqPreset = eqPreset
        self.eqBands = EQPreset.clampedBands(eqBands)
        self.fallbackToCacheOnFailure = fallbackToCacheOnFailure
    }

    public static let `default` = DevicePrefs()
}
