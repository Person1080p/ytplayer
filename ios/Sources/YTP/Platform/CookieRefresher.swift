#if os(iOS)
import Foundation
import WebKit
import YTPCore
import YTPYouTube

/// Keeps the saved sign-in fresh (ARCHITECTURE 9.5): loads music.youtube.com in a hidden `WKWebView` on the same
/// data store, re-reads the cookies and hands them to `auth.refresh`. At most every 6 h unless forced.
@MainActor
final class CookieRefresher: NSObject, WKNavigationDelegate {
    static let shared = CookieRefresher()
    private static let lastKey = "ytp.cookieRefreshAt"
    private static let interval: TimeInterval = 6 * 3600

    private var web: WKWebView?
    private var continuation: CheckedContinuation<Void, Never>?
    private var running = false

    /// Launch / foreground entry point: only when YouTube is on and signed in, and not more often than every 6 h.
    func refreshIfDue(model: AppModel) async {
        let last = UserDefaults.standard.double(forKey: Self.lastKey)
        guard Date().timeIntervalSince1970 - last > Self.interval else { return }
        // The page load is a burst of music.youtube.com requests outside the governor: not while YouTube is resting.
        if await AppEnvironment.shared.youtube.governor.isCoolingDown() { return }
        await model.refreshStatus()
        guard model.youtubeOn, model.status.ytmusic.authenticated else { return }
        _ = await refresh()
        await AppEnvironment.shared.youtube.auth.refreshAccountInfo(force: false)
    }

    /// A pasted cookie never went through the web view, so its cookie store is empty: seed it with the saved cookies
    /// (youtube.com / google.com, secure) so music.youtube.com loads signed in and rotates `__Secure-3PSIDTS`.
    static func seedIfNeeded() async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        let jar = CookieJar.map(await store.allCookies())
        guard CookieSeed.needsSeeding(jar: jar),
              let header = await AppEnvironment.shared.youtube.auth.storedCookieHeader() else { return }
        let expires = Date().addingTimeInterval(400 * 86_400)
        for e in CookieSeed.entries(fromHeader: header) {
            var props: [HTTPCookiePropertyKey: Any] = [.name: e.name, .value: e.value, .domain: e.domain, .path: "/", .expires: expires]
            if e.secure { props[.secure] = "TRUE" }
            if e.httpOnly { props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            if let c = HTTPCookie(properties: props) { await store.setCookie(c) }
        }
    }

    /// Returns true when the saved cookie was replaced. Errors are recorded by the auth service.
    @discardableResult
    func refresh() async -> Bool {
        guard !running else { return false }
        running = true
        defer { running = false }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastKey)

        await Self.seedIfNeeded()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: config)
        view.customUserAgent = CookieJar.mobileSafariUA
        view.navigationDelegate = self
        web = view
        view.load(URLRequest(url: CookieJar.musicURL))
        await waitForLoad()
        view.stopLoading()
        web = nil
        let cookies = await CookieJar.current()
        guard !cookies.isEmpty else { return false }
        do { return try await AppEnvironment.shared.youtube.auth.refresh(cookies: cookies) } catch {
            Log.warn("cookie refresh failed: \(YTPError.wrap(error).message)")
            return false
        }
    }

    private func waitForLoad() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            continuation = cont
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                self?.finishWait()
            }
        }
    }

    private func finishWait() {
        continuation?.resume()
        continuation = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishWait() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finishWait() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finishWait() }
}
#endif
