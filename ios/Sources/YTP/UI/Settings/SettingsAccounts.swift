#if os(iOS)
import SwiftUI
import YTPCore

// MARK: - YouTube Music (4.8.2)

struct YouTubePanel: View {
    @Environment(AppModel.self) private var model
    @State private var refreshing = false
    @State private var pasteOpen = false

    private var auth: YouTubeAuthState { model.status.ytmusic }

    var body: some View {
        Panel("YouTube Music", dot: !model.youtubeOn ? .off : auth.authenticated ? .ok : .warn) {
            if !model.youtubeOn {
                MutedText("YouTube is turned off in Audio sources above, so the app doesn't use YouTube Music: search, the home feed and radio come from your libraries.")
                if auth.authenticated {
                    (Text("Signed in as ") + Text(auth.account ?? "").bold() + Text(" (not used while off).")).font(.ytp(13)).foregroundStyle(Theme.muted)
                    Button("Sign out") { signOut() }.buttonStyle(.pill(.danger, small: true))
                }
            } else {
                MutedText("Search, radio and public playlists work without an account. Signing in adds your personalised home feed, liked songs import, and reporting plays to your YouTube history.")
                if auth.authenticated { signedIn } else { signedOut }
                MutedText("Your sign-in is stored only on this device.", size: 12)
            }
        }
    }

    @ViewBuilder private var signedIn: some View {
        if model.status.profile.active == .fresh {
            Text("Not used right now — Fresh start is on, so YouTube sees a brand-new anonymous listener.").font(.ytp(13)).foregroundStyle(Theme.warn)
        }
        let checked = auth.syncedAt.map { " · checked \(Format.ago($0, now: Int(Date().timeIntervalSince1970)))" } ?? ""
        let origin = auth.source == "webview" ? " · kept fresh from the sign-in web view\(checked)" : " · from a pasted cookie"
        (Text("Signed in as ") + Text(auth.account ?? "").bold() + Text(origin)).font(.ytp(13)).foregroundStyle(Theme.text)
        if auth.expiredSince != nil {
            Text("The sign-in has expired. Sign in again.").font(.ytp(13)).foregroundStyle(Theme.danger)
        }
        if let e = auth.syncError, !e.isEmpty { Text("Couldn't refresh the sign-in (\(e)). That's fine while it keeps working: the saved sign-in is still used.").font(.ytp(12)).foregroundStyle(Theme.muted) }
        FlowRow {
            if auth.expiredSince != nil {
                Button("Sign in with Google") { model.showSignIn = true }.buttonStyle(.pill(.primary, small: true))
            }
            if auth.source == "webview" {
                Button(refreshing ? "Refreshing…" : "Refresh sign-in") { refresh() }.buttonStyle(.pill(small: true)).disabled(refreshing)
            }
            Button("Sign out") { signOut() }.buttonStyle(.pill(.danger, small: true))
        }
    }

    @ViewBuilder private var signedOut: some View {
        Button("Sign in with Google") { model.showSignIn = true }.buttonStyle(.pill(.primary))
        DisclosureGroup("Or paste a cookie instead (e.g. from another computer)", isExpanded: $pasteOpen) {
            CookiePasteForm { account in
                model.showToast("Signed in as \(account)")
                Task { await model.refreshStatus() }
            }.padding(.top, 8)
        }
        .font(.ytp(14)).foregroundStyle(Theme.muted).tint(Theme.accent)
    }

    private func refresh() {
        refreshing = true
        Task {
            let replaced = await CookieRefresher.shared.refresh()
            model.showToast(replaced ? "Sign-in refreshed" : "Sign-in is up to date")
            await model.refreshStatus()
            refreshing = false
        }
    }

    private func signOut() {
        Task {
            await AppEnvironment.shared.youtube.auth.signOut()
            await CookieJar.clearWebData()
            await model.refreshStatus()
        }
    }
}

// MARK: - Plex (4.8.3)

struct PlexPanel: View {
    @Environment(AppModel.self) private var model
    @State private var waiting = false
    @State private var servers: [PlexServer] = []
    @State private var error: String?
    @State private var manualOpen = false
    @State private var manualURL = ""
    @State private var manualToken = ""
    @State private var showServers = false
    @State private var auth = WebAuth()
    @State private var pollTask: Task<Void, Never>?

    var body: some View {
        let info = model.status.plex
        Panel("Plex / Plexamp", dot: info.connected ? .ok : .off) {
            MutedText("When a track also exists in your Plex music library, it can play from Plex (lossless if your files are), in the order set in Audio sources.")
            if info.connected {
                Text(info.url ?? "").font(.ytp(13)).foregroundStyle(Theme.text)
                FlowRow {
                    if info.loggedIn { Button("Change server") { Task { await loadServers() } }.buttonStyle(.pill(small: true)) }
                    Button("Disconnect") { Task { await AppEnvironment.shared.data.plex.disconnect(); await model.refreshStatus() } }
                        .buttonStyle(.pill(.danger, small: true))
                }
            } else if !waiting && servers.isEmpty {
                Button("Sign in with Plex") { Task { await signIn() } }.buttonStyle(.pill(.primary))
            }
            if waiting { MutedText("Waiting for approval… If no window opened, open plex.tv.") }
            if let error { ErrorLine(error) }
            if showServers || (!servers.isEmpty && !info.connected) { serverList }
            DisclosureGroup("Manual connection", isExpanded: $manualOpen) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("http://192.168.1.10:32400", text: $manualURL).ytpField().keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("X-Plex-Token", text: $manualToken).ytpField().textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Connect") { connect(manualURL.trimmingCharacters(in: .whitespaces), manualToken.trimmingCharacters(in: .whitespaces)) }
                        .buttonStyle(.pill(.primary)).disabled(manualURL.trimmingCharacters(in: .whitespaces).isEmpty || manualToken.trimmingCharacters(in: .whitespaces).isEmpty)
                }.padding(.top, 8)
            }
            .font(.ytp(14)).foregroundStyle(Theme.muted).tint(Theme.accent)
        }
        .onDisappear { pollTask?.cancel() }
    }

    private var serverList: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(servers, id: \.clientIdentifier) { s in
                VStack(alignment: .leading, spacing: 6) {
                    Text(s.name + (s.owned ? "" : " (shared)")).font(.ytp(15, .semibold)).foregroundStyle(Theme.text)
                    ForEach(s.connections, id: \.uri) { c in
                        let kind = c.relay ? "Relay" : c.local ? "Local" : "Remote"
                        let shown = c.uri.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
                        Button("\(kind) · \(String(shown.prefix(48)))") { connect(c.uri, s.accessToken) }.buttonStyle(.pill(small: true))
                    }
                }
            }
        }
    }

    private func signIn() async {
        error = nil
        let plex = AppEnvironment.shared.data.plex
        do {
            let pin = try await plex.startPin()
            guard let url = URL(string: pin.authUrl) else { return }
            waiting = true
            pollTask?.cancel()
            pollTask = Task {
                // The session ends when the user closes it or the poll sees the approval.
                Task { _ = try? await auth.authenticate(url: url, callbackScheme: nil) }
                var authorized = false
                for _ in 0..<150 where !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if (try? await plex.checkPin(id: pin.id)) == true { authorized = true; break }
                }
                auth.cancel()
                waiting = false
                if authorized { await loadServers() }
            }
        } catch { self.error = LoadFailure.from(error)?.message }
    }

    private func loadServers() async {
        do {
            servers = try await AppEnvironment.shared.data.plex.servers()
            showServers = true
            await model.refreshStatus()
        } catch { self.error = LoadFailure.from(error)?.message }
    }

    private func connect(_ url: String, _ token: String) {
        Task {
            do {
                try await AppEnvironment.shared.data.plex.setServer(url: url, token: token)
                model.showToast("Plex server connected")
                servers = []
                showServers = false
                await model.refreshStatus()
            } catch { self.error = LoadFailure.from(error)?.message }
        }
    }
}

// MARK: - Jellyfin (4.8.4)

struct JellyfinPanel: View {
    @Environment(AppModel.self) private var model
    @State private var url = ""
    @State private var user = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        let info = model.status.jellyfin
        Panel("Jellyfin", dot: info.connected ? .ok : .off) {
            MutedText("Like Plex: when a song is also in your Jellyfin music library, it can play from there (lossless if your files are).")
            if info.connected {
                (Text(info.serverName ?? "Jellyfin").bold() + Text(" as \(info.user ?? "") · \(info.url ?? "")")).font(.ytp(13)).foregroundStyle(Theme.text)
                Button("Disconnect") { Task { await AppEnvironment.shared.data.jellyfin.disconnect(); await model.refreshStatus() } }
                    .buttonStyle(.pill(.danger, small: true))
            } else {
                TextField("Server URL, e.g. http://192.168.1.10:8096", text: $url).ytpField().keyboardType(.URL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Username", text: $user).ytpField().textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $password).ytpField()
                if let error { ErrorLine(error) }
                Button(busy ? "Connecting…" : "Connect") { connect() }.buttonStyle(.pill(.primary))
                    .disabled(busy || url.trimmingCharacters(in: .whitespaces).isEmpty || user.trimmingCharacters(in: .whitespaces).isEmpty)
                MutedText("The sign-in is stored only on this device.", size: 12)
            }
        }
    }

    private func connect() {
        busy = true
        error = nil
        Task {
            do {
                let info = try await AppEnvironment.shared.data.jellyfin.connect(url: url.trimmingCharacters(in: .whitespaces),
                                                                                  username: user.trimmingCharacters(in: .whitespaces), password: password)
                model.showToast("Connected to \(info.serverName ?? "Jellyfin")")
                password = ""
                await model.refreshStatus()
            } catch { self.error = LoadFailure.from(error)?.message }
            busy = false
        }
    }
}

// MARK: - Last.fm (4.8.6)

struct LastFmPanel: View {
    @Environment(AppModel.self) private var model
    @State private var key = ""
    @State private var secret = ""
    @State private var busy = false
    @State private var auth = WebAuth()

    var body: some View {
        let info = model.status.lastfm
        Panel("Last.fm", dot: info.connected ? .ok : .off) {
            MutedText("Scrobbles what you listen to and adds Last.fm's similar tracks to recommendations and autoplay.")
            if !info.configured {
                MutedText("Create an API account at last.fm/api/account/create (callback URL: ytp://lastfm), then paste the key and secret.")
                TextField("API key", text: $key).ytpField().textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Shared secret", text: $secret).ytpField()
                Button("Save") { save() }.buttonStyle(.pill(.primary))
                    .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty || secret.trimmingCharacters(in: .whitespaces).isEmpty)
            } else if !info.connected {
                Button(busy ? "Connecting…" : "Connect Last.fm") { connect() }.buttonStyle(.pill(.primary)).disabled(busy)
            } else {
                (Text("Scrobbling as ") + Text(info.username ?? "").bold()).font(.ytp(14)).foregroundStyle(Theme.text)
                Button("Disconnect") { Task { await AppEnvironment.shared.data.lastfm.disconnect(); await model.refreshStatus() } }
                    .buttonStyle(.pill(small: true))
            }
        }
    }

    private func save() {
        Task {
            do {
                try await AppEnvironment.shared.data.lastfm.setKeys(apiKey: key.trimmingCharacters(in: .whitespaces), apiSecret: secret.trimmingCharacters(in: .whitespaces))
                key = ""; secret = ""
                await model.refreshStatus()
            } catch { model.showError(error) }
        }
    }

    private func connect() {
        busy = true
        Task {
            let lastfm = AppEnvironment.shared.data.lastfm
            do {
                let url = try await lastfm.authURL(callback: "ytp://lastfm")
                let callback = try await auth.authenticate(url: url, callbackScheme: "ytp")
                guard let token = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "token" })?.value else {
                    model.showToast("Login failed: Last.fm didn't return a token")
                    busy = false
                    return
                }
                let name = try await lastfm.completeAuth(token: token)
                model.showToast("Last.fm connected as \(name)")
                await model.refreshStatus()
            } catch {
                if !WebAuth.isCancel(error) { model.showToast("Login failed: \(YTPError.wrap(error).message)") }
            }
            busy = false
        }
    }
}
#endif
