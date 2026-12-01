import Foundation
import YTPCore

/// Maps `/player` playability and error strings to the app's classes (spec-playback 3.2.4, spec-server 6.8
/// `missing.rs` phrase lists).
public enum PlayabilityClassifier {
    public enum Outcome: Hashable, Sendable {
        case ok
        /// Private / removed / blocked: mark missing, don't try other clients.
        case videoGone(String)
        /// "Sign in to confirm you're not a bot" for this client: try the next client (and a visitor id).
        case botCheck(String)
        /// "try again later" / 429: YouTube is limiting this device. Stop the ladder, trip the gate.
        case rateLimited(String)
        /// Age-gated.
        case loginRequired(String)
        /// Upcoming / offline livestream.
        case notLive(String)
        /// Anything else not OK: try the next client.
        case unplayable(String)
    }

    public static let rateLimitedMessage = "YouTube is limiting requests from this device"
    public static let videoGoneMessage = "This video isn't available on YouTube any more. Pick another with ⋯ → Change audio source."
    public static let ageRestrictedMessage = "This video is age-restricted"

    static let rateLimitedPhrases = ["try again later", "429", "too many requests", "rate-limit", "rate limit", "sign in to confirm"]
    static let gonePhrases = [
        "video unavailable", "private video", "this video is not available", "has been removed",
        "account associated with this video has been terminated", "copyright claim", "not available in your country",
        "members-only", "join this channel", "this video has been removed", "no longer available", "video is unavailable",
        "is not a valid url", "incomplete youtube id",
    ]

    /// `missing::rate_limited`.
    public static func isRateLimited(_ error: String) -> Bool {
        let e = error.lowercased()
        return rateLimitedPhrases.contains { e.contains($0) }
    }

    /// `missing::video_gone`: never true when the text reads as rate limiting.
    public static func isVideoGone(_ error: String) -> Bool {
        let e = error.lowercased()
        if isRateLimited(e) { return false }
        return gonePhrases.contains { e.contains($0) }
    }

    public static func classify(status: String?, reason: String?) -> Outcome {
        let status = status ?? "ERROR"
        let reason = reason ?? ""
        let r = reason.lowercased()
        switch status {
        case "OK":
            return .ok
        case "LOGIN_REQUIRED", "AGE_VERIFICATION_REQUIRED", "AGE_CHECK_REQUIRED", "CONTENT_CHECK_REQUIRED":
            if r.contains("confirm you") || r.contains("not a bot") { return .botCheck(reason) }
            if isRateLimited(r) { return .rateLimited(reason) }
            if r.contains("private video") || isVideoGone(r) { return .videoGone(reason) }
            return .loginRequired(reason)
        case "LIVE_STREAM_OFFLINE":
            return .notLive(reason)
        default:
            if isRateLimited(r) { return .rateLimited(reason) }
            if isVideoGone(r) { return .videoGone(reason) }
            return .unplayable(reason)
        }
    }

    /// Classifies a whole `/player` response.
    public static func classify(_ v: JSONValue) -> Outcome {
        let ps = v["playabilityStatus"]
        return classify(status: ps?["status"]?.stringValue, reason: ps?["reason"]?.stringValue)
    }
}
