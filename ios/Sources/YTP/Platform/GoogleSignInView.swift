#if os(iOS)
import SwiftUI
import WebKit
import YTPCore

/// WebKit cookie jar access shared by the sign-in sheet and the hidden refresher (ARCHITECTURE 9).
enum CookieJar {
    static let signInURL = URL(string: "https://accounts.google.com/ServiceLogin?service=youtube&passive=true&continue=https%3A%2F%2Fmusic.youtube.com%2F")!
    static let musicURL = URL(string: "https://music.youtube.com/")!
    static let mobileSafariUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
    static let desktopSafariUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"

    static func map(_ cookies: [HTTPCookie]) -> [BrowserCookie] {
        cookies.map {
            BrowserCookie(name: $0.name, value: $0.value, domain: $0.domain, path: $0.path, expiresAt: $0.expiresDate, secure: $0.isSecure)
        }
    }

    @MainActor static func current() async -> [BrowserCookie] {
        map(await WKWebsiteDataStore.default().httpCookieStore.allCookies())
    }

    /// Sign-out: drop every cookie and site data the web view kept.
    @MainActor static func clearWebData() async {
        let store = WKWebsiteDataStore.default()
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }
}

/// The in-app Google login: a `WKWebView` on the default data store, a Safari user agent (Google blocks embedded
/// ones), cookies handed to `YouTubeAuthService` once the page reaches `music.youtube.com`.
struct GoogleSignInSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model
    @State private var busy = false
    @State private var error: String?
    @State private var desktop = false
    @State private var showPaste = false
    @State private var reload = 0

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                Theme.bg.ignoresSafeArea()
                if showPaste {
                    ScrollView { CookiePasteForm(onSignedIn: finish).padding(Metrics.page) }
                } else {
                    SignInWebView(userAgent: desktop ? CookieJar.desktopSafariUA : CookieJar.mobileSafariUA,
                                  reloadToken: reload) { cookies in
                        Task { await attempt(cookies) }
                    }
                    .ignoresSafeArea(edges: .bottom)
                }
                if busy || error != nil {
                    VStack(spacing: 6) {
                        if busy { HStack(spacing: 8) { ProgressView().tint(Theme.text); Text("Looking for your sign-in…").font(.ytp(14)).foregroundStyle(Theme.text) } }
                        if let error { ErrorLine(error) }
                    }
                    .padding(12).frame(maxWidth: .infinity).background(Theme.bg2.opacity(0.97))
                }
            }
            .navigationTitle("Sign in with Google")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Theme.bg2, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.tint(Theme.accent) }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("I've signed in — finish") { Task { await attempt(await CookieJar.current()) } }
                        Button(desktop ? "Use the phone view" : "Try the desktop view") { desktop.toggle(); reload += 1 }
                        Button(showPaste ? "Back to Google" : "Paste a cookie instead") { showPaste.toggle() }
                    } label: { Image(systemName: "ellipsis.circle").foregroundStyle(Theme.accent) }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func attempt(_ cookies: [BrowserCookie]) async {
        guard !busy else { return }
        let auth = AppEnvironment.shared.youtube.auth
        // Landing on music.youtube.com while still signed out has no SAPISID cookie yet: keep the page open.
        guard auth.cookieHeader(from: cookies) != nil else { return }
        busy = true
        error = nil
        do {
            let account = try await auth.signIn(cookies: cookies)
            finish(account: account)
        } catch {
            if let f = LoadFailure.from(error) { self.error = f.message }
        }
        busy = false
    }

    private func finish(account: String) {
        model.showToast("Signed in as \(account)")
        Task { await model.refreshStatus() }
        dismiss()
    }
}

/// "Or paste a cookie instead": a pasted `Cookie:` header, verified before it is saved.
struct CookiePasteForm: View {
    let onSignedIn: (String) -> Void
    @State private var text = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MutedText("In a desktop browser signed in to music.youtube.com, open the developer tools, find any request to music.youtube.com and copy the whole Cookie header value. It must contain SAPISID or __Secure-3PAPISID.")
            TextField("VISITOR_INFO1_LIVE=…; SAPISID=…; __Secure-3PAPISID=…", text: $text, axis: .vertical)
                .lineLimit(3...6)
                .font(.system(size: 13, design: .monospaced))
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .ytpField()
            if let error { ErrorLine(error) }
            Button(busy ? "Checking…" : "Save cookie") { save() }
                .buttonStyle(.pill(.primary))
                .disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func save() {
        busy = true
        error = nil
        let header = text.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                let account = try await AppEnvironment.shared.youtube.auth.signIn(cookieHeader: header)
                onSignedIn(account)
            } catch {
                if let f = LoadFailure.from(error) { self.error = f.message }
            }
            busy = false
        }
    }
}

struct SignInWebView: UIViewRepresentable {
    let userAgent: String
    let reloadToken: Int
    let onMusicReached: ([BrowserCookie]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onMusicReached: onMusicReached) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let web = WKWebView(frame: .zero, configuration: config)
        web.customUserAgent = userAgent
        web.navigationDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        web.isOpaque = false
        web.backgroundColor = UIColor(Theme.bg)
        web.scrollView.backgroundColor = UIColor(Theme.bg)
        context.coordinator.token = reloadToken
        web.load(URLRequest(url: CookieJar.signInURL))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.onMusicReached = onMusicReached
        if context.coordinator.token != reloadToken {
            context.coordinator.token = reloadToken
            web.customUserAgent = userAgent
            web.load(URLRequest(url: CookieJar.signInURL))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var onMusicReached: ([BrowserCookie]) -> Void
        var token = 0
        init(onMusicReached: @escaping ([BrowserCookie]) -> Void) { self.onMusicReached = onMusicReached }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let host = webView.url?.host?.lowercased(), host.hasSuffix("music.youtube.com") else { return }
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                let mapped = CookieJar.map(cookies)
                DispatchQueue.main.async { self?.onMusicReached(mapped) }
            }
        }
    }
}
#endif
