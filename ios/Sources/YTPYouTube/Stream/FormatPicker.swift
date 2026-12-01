import Foundation
import YTPCore

/// One `streamingData.adaptiveFormats[]` / `formats[]` entry.
public struct StreamFormat: Hashable, Sendable {
    public var itag: Int
    public var mimeType: String
    public var url: String?
    public var hasSignatureCipher: Bool
    public var bitrate: Int?
    public var averageBitrate: Int?
    public var contentLength: Int64?
    public var approxDurationMs: Int?
    public var audioQuality: String?
    public var initRange: ClosedRange<Int64>?
    public var indexRange: ClosedRange<Int64>?
    public var loudnessDb: Double?

    public init(itag: Int, mimeType: String, url: String? = nil, hasSignatureCipher: Bool = false, bitrate: Int? = nil,
                averageBitrate: Int? = nil, contentLength: Int64? = nil, approxDurationMs: Int? = nil,
                audioQuality: String? = nil, initRange: ClosedRange<Int64>? = nil, indexRange: ClosedRange<Int64>? = nil,
                loudnessDb: Double? = nil) {
        self.itag = itag; self.mimeType = mimeType; self.url = url; self.hasSignatureCipher = hasSignatureCipher
        self.bitrate = bitrate; self.averageBitrate = averageBitrate; self.contentLength = contentLength
        self.approxDurationMs = approxDurationMs; self.audioQuality = audioQuality; self.initRange = initRange
        self.indexRange = indexRange; self.loudnessDb = loudnessDb
    }

    /// Parses a format object (numbers may arrive as strings: `contentLength`, `approxDurationMs`).
    public init?(json f: JSONValue) {
        guard let itag = f["itag"]?.intValue, let mime = f["mimeType"]?.stringValue else { return nil }
        func range(_ key: String) -> ClosedRange<Int64>? {
            guard let s = f[key]?["start"]?.doubleValue, let e = f[key]?["end"]?.doubleValue, e >= s else { return nil }
            return Int64(s)...Int64(e)
        }
        self.init(itag: itag, mimeType: mime, url: f["url"]?.stringValue,
                  hasSignatureCipher: f["signatureCipher"] != nil || f["cipher"] != nil,
                  bitrate: f["bitrate"]?.intValue, averageBitrate: f["averageBitrate"]?.intValue,
                  contentLength: f["contentLength"]?.doubleValue.map { Int64($0) },
                  approxDurationMs: f["approxDurationMs"]?.intValue, audioQuality: f["audioQuality"]?.stringValue,
                  initRange: range("initRange"), indexRange: range("indexRange"), loudnessDb: f["loudnessDb"]?.doubleValue)
    }

    /// `audio/mp4` with an `mp4a` codec.
    public var isAAC: Bool { mimeType.hasPrefix("audio/mp4") && mimeType.contains("mp4a") }
    public var kbps: Int? { (averageBitrate ?? bitrate).map { Int((Double($0) / 1000).rounded()) } }
}

/// itag preference per budget (spec-playback 2.2): 141 (budget nil/>=256) > 140 > other AAC by bitrate > 139;
/// 139 first for Medium/Low only when `allowHEAAC`; never webm/opus/video, except progressive itag 18 as the
/// last resort when no AAC format exists. Formats without a plain `url` (cipher only) are ignored.
public enum FormatPicker {
    public static func pick(_ formats: [StreamFormat], budgetKbps: Int?, allowHEAAC: Bool) -> StreamFormat? {
        let usable = formats.filter { $0.url != nil }
        let aac = usable.filter(\.isAAC)
        func itag(_ n: Int) -> StreamFormat? { aac.first { $0.itag == n } }
        let others = aac.filter { ![139, 140, 141].contains($0.itag) }.sorted { ($0.bitrate ?? 0) > ($1.bitrate ?? 0) }
        var order: [StreamFormat?] = []
        switch AudioLevel.forBudget(budgetKbps) {
        case .high:
            if budgetKbps == nil || (budgetKbps ?? 0) >= 256 { order.append(itag(141)) }
            order.append(itag(140))
            order += others.map(Optional.some)
            order.append(itag(139))
        case .medium, .low:
            if allowHEAAC { order.append(itag(139)) }
            order.append(itag(140))
            order += others.map(Optional.some)
            if !allowHEAAC { order.append(itag(139)) }
        }
        if let f = order.compactMap({ $0 }).first { return f }
        return usable.first { $0.itag == 18 }
    }
}
