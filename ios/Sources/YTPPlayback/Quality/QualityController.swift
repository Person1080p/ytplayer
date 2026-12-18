import Foundation
import YTPCore

/// Network class used to invalidate the speed estimate when the interface changes.
public enum NetworkInterface: String, Codable, Sendable { case wifi, cellular, wired, other, unknown }

/// Automatic quality (spec-playback 2.3-2.5, port of web `quality.ts`): budget from the measured speed (EMA: drops
/// fast, rises slowly), stall feedback, 30-minute estimate expiry, manual budgets, Wi-Fi ↔ cellular invalidation.
public struct QualityController: Hashable, Sendable {
    public var pref: QualityPref
    public private(set) var estimateKbps: Double?
    public private(set) var estimatedAt: Date?
    /// The interface the device is on now.
    public private(set) var interface: NetworkInterface
    /// The interface the estimate was measured over (a Wi-Fi speed says nothing about cellular).
    public private(set) var estimateInterface: NetworkInterface?

    public static let steps = [48, 96, 128, 192, 320]
    public static let unlimitedAbove = 640
    public static let estimateMaxAge: TimeInterval = 30 * 60
    /// A chunk must be at least this big and take this long to count as a speed sample (spec-playback 2.4).
    public static let minSampleBytes = 300_000
    public static let minSampleSeconds = 0.2

    public init(pref: QualityPref = .auto, estimateKbps: Double? = nil, estimatedAt: Date? = nil, interface: NetworkInterface = .unknown) {
        self.pref = pref
        self.estimateKbps = estimateKbps
        self.estimatedAt = estimatedAt
        self.interface = interface
        self.estimateInterface = estimateKbps == nil ? nil : interface
    }

    /// kbps budget, nil = no limit.
    public func budget(now: Date) -> Int? {
        if pref != .auto { return pref.manualBudget }
        guard let measured = usableEstimate else { return nil }
        let half = measured / 2
        if half >= Double(Self.unlimitedAbove) { return nil }
        var b = Self.steps[0]
        for s in Self.steps where Double(s) <= half { b = s }
        return b
    }

    /// `netKbps` for the UI.
    public var netKbps: Int? { usableEstimate.map { Int($0.rounded()) } }

    private var usableEstimate: Double? {
        guard let e = estimateKbps else { return nil }
        if let ei = estimateInterface, ei != interface { return nil }
        return e
    }

    /// A measured download speed in kbps. Drops count fast, rises slowly.
    public mutating func reportSpeed(_ kbps: Double, now: Date) {
        guard kbps.isFinite, kbps > 0 else { return }
        sameConnection()
        if let est = estimateKbps {
            estimateKbps = kbps < est ? 0.6 * kbps + 0.4 * est : 0.3 * kbps + 0.7 * est
        } else {
            estimateKbps = kbps
        }
        estimatedAt = now
    }

    /// Playback stalled mid-song: at most ~70 % of the stream's rate got through.
    /// Returns true when switching the current song to a lower quality is worthwhile.
    public mutating func reportStall(streamKbps: Int?, now: Date) -> Bool {
        let kbps = streamKbps ?? 130
        sameConnection()
        let cap = Double(kbps) * 0.7
        estimateKbps = estimateKbps.map { min($0, cap) } ?? cap
        estimatedAt = now
        guard pref == .auto, let b = budget(now: now) else { return false }
        return b < kbps
    }

    public mutating func interfaceChanged(to interface: NetworkInterface) {
        self.interface = interface
    }

    /// Selects the quality preference for the active network interface: cellular quality on cellular, Wi-Fi quality otherwise.
    public static func effectivePref(for prefs: DevicePrefs, interface: NetworkInterface) -> QualityPref {
        interface == .cellular ? prefs.cellularQuality : prefs.wifiQuality
    }

    /// Before recording a measurement: forget one taken over another interface.
    private mutating func sameConnection() {
        if estimateInterface != interface {
            estimateKbps = nil
            estimateInterface = interface
        }
    }

    /// Speed of one completed chunk (time from first to last byte, TTFB excluded); nil when too small to count.
    public static func chunkSpeed(bytes: Int, seconds: Double) -> Double? {
        guard bytes >= minSampleBytes, seconds > minSampleSeconds else { return nil }
        return Double(bytes) * 8 / 1000 / seconds
    }

    /// Before anything is measured: Low Data Mode → 100; a 3G-class cellular link → 250; else nothing.
    public static func initialEstimate(constrained: Bool, slowCellular: Bool) -> Double? {
        if constrained { return 100 }
        if slowCellular { return 250 }
        return nil
    }

    /// Bitrate assumed for a source when the real one is unknown (`typicalKbps`, device values).
    public static func typicalKbps(_ source: AudioSource, budget: Int?) -> Int? {
        switch source {
        case .cache: return 130
        case .youtube: return 130
        case .plex, .jellyfin, .local: return nil
        }
    }

    // MARK: persistence (`device.speed_estimate` JSON {kbps, at, interface})

    struct Saved: Codable { var kbps: Int; var at: Int; var interface: NetworkInterface? }

    /// JSON of the last real measurement, nil when there is none.
    public func encodedEstimate() -> String? {
        guard let e = estimateKbps, let at = estimatedAt else { return nil }
        let saved = Saved(kbps: Int(e.rounded()), at: Int(at.timeIntervalSince1970), interface: estimateInterface)
        guard let data = try? JSONEncoder().encode(saved) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Restores a saved estimate if it is younger than 30 minutes and positive, else starts from `initial`
    /// (the network hint).
    public static func restore(pref: QualityPref, saved json: String?, now: Date, interface: NetworkInterface,
                               initial: Double? = nil) -> QualityController {
        var q = QualityController(pref: pref, interface: interface)
        if let json, let data = json.data(using: .utf8), let s = try? JSONDecoder().decode(Saved.self, from: data),
           s.kbps > 0, now.timeIntervalSince1970 - Double(s.at) < estimateMaxAge {
            q.estimateKbps = Double(s.kbps)
            q.estimatedAt = Date(timeIntervalSince1970: Double(s.at))
            q.estimateInterface = s.interface ?? interface
        } else if let initial {
            q.estimateKbps = initial
            q.estimateInterface = interface
        }
        return q
    }
}
