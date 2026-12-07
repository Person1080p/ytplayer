#if os(iOS)
import AVFoundation
import Foundation
import UIKit
import YTPCore
import YTPPlayback

/// AVFoundation-side helpers for the playback diagnostics ring buffer (`PlaybackDiagnostics`): short, token-free
/// descriptions of sources, item states, errors and the player's control status.
@MainActor
enum PlaybackTrace {
    static func record(_ kind: String, _ text: String) {
        PlaybackDiagnostics.shared.record(kind, text)
    }

    static func describe(_ source: PlayableSource) -> String {
        switch source {
        case .cachedFile(let url, _): return "cache file \(url.lastPathComponent.suffix(24))"
        case .localFile(let url, _): return "folder file …/\(url.lastPathComponent)"
        case .library(let stream, let item):
            let form = stream.isTranscode ? (stream.url.path.hasSuffix(".m3u8") ? "transcode HLS" : "transcode") : "direct"
            return "\(item.source.rawValue) \(form) \(item.codec ?? "?") \(stream.kbps.map { "\($0) kbps " } ?? "")\(PlaybackDiagnostics.describe(stream.url))"
        case .youtube(let r):
            return "youtube \(r.client.rawValue) itag \(r.itag)\(r.isLive ? " live" : "") \(r.url.host ?? "?")"
        }
    }

    static func describe(_ error: Error?) -> String {
        guard let error else { return "no error" }
        let ns = error as NSError
        var s = "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
        if let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            s += " (underlying \(under.domain) \(under.code))"
        }
        return s
    }

    /// The last entry of the item's error log (HTTP status, CoreMedia domain), when there is one.
    static func errorLog(_ item: AVPlayerItem) -> String {
        guard let e = item.errorLog()?.events.last else { return "" }
        return " · errorLog \(e.errorDomain) \(e.errorStatusCode)\(e.errorComment.map { " \($0)" } ?? "")"
    }

    static func status(_ item: AVPlayerItem?) -> String {
        guard let item else { return "none" }
        switch item.status {
        case .readyToPlay: return "ready"
        case .failed: return "failed"
        case .unknown: return "unknown"
        @unknown default: return "?"
        }
    }

    static func control(_ player: AVPlayer) -> String {
        switch player.timeControlStatus {
        case .playing: return "playing"
        case .paused: return "paused"
        case .waitingToPlayAtSpecifiedRate:
            let r = player.reasonForWaitingToPlay
            let reason: String
            switch r {
            case .toMinimizeStalls?: reason = "toMinimizeStalls"
            case .evaluatingBufferingRate?: reason = "evaluatingBufferingRate"
            case .noItemToPlay?: reason = "noItemToPlay"
            case nil: reason = "-"
            default: reason = r?.rawValue ?? "?"
            }
            return "waiting(\(reason))"
        @unknown default: return "?"
        }
    }

    static var appState: String {
        switch UIApplication.shared.applicationState {
        case .active: return "fg"
        case .inactive: return "inactive"
        case .background: return "bg"
        @unknown default: return "?"
        }
    }
}
#endif
