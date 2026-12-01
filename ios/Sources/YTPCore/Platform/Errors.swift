import Foundation

/// The one error type that crosses module boundaries. `message` is shown to the user (toast / red text),
/// so it carries the exact copy from the specs. Mirrors the server's error.rs mapping
/// (BadRequest 400, NotFound 404, NotConfigured 412) plus the YouTube/network classes the device needs.
public enum YTPError: Error, Hashable, Sendable {
    /// Invalid input ("name required", "That isn't a Spotify playlist link …").
    case badRequest(String)
    case notFound(String)
    /// A source/account is off or not set up ("YouTube is turned off in Settings → Audio sources", "Connect Plex in Settings first").
    case notConfigured(String)
    /// YouTube refused (429, "Sorry", "sign in to confirm you're not a bot"). Never retried with another client.
    case rateLimited(String)
    /// The video is gone (private, removed, region-blocked). Marks the song missing.
    case videoGone(String)
    /// Age-gated / login required.
    case loginRequired(String)
    /// googlevideo answered 403/410 on the stream URL (PO token needed or expired): try the next client / re-resolve.
    case urlRejected(String)
    /// Temporarily unavailable or not built yet.
    case unavailable(String)
    /// Transport failure / timeout / offline.
    case network(String)
    case http(status: Int, message: String)
    case decoding(String)
    case cancelled

    public var message: String {
        switch self {
        case .badRequest(let m), .notFound(let m), .notConfigured(let m), .rateLimited(let m), .videoGone(let m),
             .loginRequired(let m), .urlRejected(let m), .unavailable(let m), .network(let m), .decoding(let m):
            return m
        case .http(let status, let m):
            return m.isEmpty ? "HTTP \(status)" : m
        case .cancelled:
            return "Cancelled"
        }
    }

    /// "Not connected" in the web = offline here: screens show a calm empty state instead of red text.
    public var isOffline: Bool {
        if case .network = self { return true }
        return false
    }

    /// Placeholder error thrown by skeleton stubs until the owning agent implements the call.
    public static func notImplemented(_ what: String) -> YTPError {
        .unavailable("\(what) isn't available yet")
    }

    /// Wraps any error (URLError, DecodingError, CancellationError …) into a YTPError.
    public static func wrap(_ error: Error) -> YTPError {
        if let e = error as? YTPError { return e }
        if error is CancellationError { return .cancelled }
        if let u = error as? URLError {
            if u.code == .cancelled { return .cancelled }
            return .network(u.localizedDescription)
        }
        if error is DecodingError { return .decoding(String(describing: error)) }
        return .unavailable(String(describing: error))
    }
}

extension YTPError: LocalizedError {
    public var errorDescription: String? { message }
}
