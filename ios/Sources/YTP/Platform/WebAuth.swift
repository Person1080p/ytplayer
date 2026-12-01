#if os(iOS)
import AuthenticationServices
import UIKit

/// `ASWebAuthenticationSession` wrapper (Last.fm with callback scheme `ytp`, Plex PIN page without one).
@MainActor
final class WebAuth: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    /// Opens `url` and returns the callback URL. Throws `ASWebAuthenticationSessionError` (e.g. `.canceledLogin`).
    func authenticate(url: URL, callbackScheme: String?, ephemeral: Bool = false) async throws -> URL {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            let s = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { callback, error in
                if let callback { cont.resume(returning: callback) } else {
                    cont.resume(throwing: error ?? ASWebAuthenticationSessionError(.canceledLogin))
                }
            }
            s.presentationContextProvider = self
            s.prefersEphemeralWebBrowserSession = ephemeral
            session = s
            if !s.start() { cont.resume(throwing: ASWebAuthenticationSessionError(.presentationContextNotProvided)) }
        }
    }

    func cancel() {
        session?.cancel()
        session = nil
    }

    static func isCancel(_ error: Error) -> Bool {
        (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first ?? ASPresentationAnchor()
    }
}
#endif
