#if os(iOS)
import SwiftUI
import YTPCore
import YTPData
import YTPYouTube

// MARK: - YouTube Music (4.8.2)

struct YouTubePage: View {
    @Environment(AppModel.self) private var model
    @State private var refreshing = false
    @State private var confirmSignOut = false
    @State private var showPaste = false

    private var auth: YouTubeAuthState { model.status.ytmusic }
    private var health: SessionHealth { SessionHealth.from(auth) }
    private var now: Int { Int(Date().timeIntervalSince1970) }

    var body: some View {
        List {
            if !model.youtubeOn {
                SettingsGroup(footer: "YouTube is off in Audio sources, so the app doesn't use YouTube Music.") {
                    if auth.authenticated {
                        LabeledContent("Account", value: auth.accountName ?? auth.account ?? "Signed in")
                    }
                }
            } else if auth.authenticated {
                SettingsGroup("Account", footer: "Your sign-in is stored only on this device.",
                              info: "Search, radio and public playlists work without an account. Signing in adds your personalised home feed, liked songs import, and reporting plays to your YouTube history.") {
                    accountHeader
                    if model.status.profile.active == .fresh { SettingsNote("Not used right now: Fresh start is on.", .warn) }
                    if health == .expired {
                        SettingsNote("YouTube no longer accepts this sign-in.", .danger)
                        Button("Sign in again") { model.showSignIn = true }.fontWeight(.semibold)
                    } else {
                        if let at = auth.verifiedAt ?? auth.syncedAt {
                            SettingsNote("Last verified \(Format.ago(at, now: now))")
                        }
                        if health == .healthyQuiet, let e = auth.syncError {
                            if let at = auth.syncedAt { SettingsNote("Last refreshed \(Format.ago(at, now: now))") }
                            SettingsDetails { SettingsNote("Couldn't refresh the sign-in: \(e). The saved sign-in still works.") }
                        }
                    }
                }
                SettingsGroup("Actions") {
                    if health != .expired { Button("Sign in again") { model.showSignIn = true } }
                    Button("Paste new cookie") { showPaste.toggle() }
                    if showPaste {
                        CookiePasteForm { account in
                            showPaste = false
                            model.showToast("Signed in as \(account)")
                            Task { await model.refreshStatus() }
                        }.padding(.vertical, 6)
                    }
                    Button(refreshing ? "Refreshing…" : "Refresh now") { refresh() }.disabled(refreshing)
                }
                Section {
                    Button("Sign out", role: .destructive) { confirmSignOut = true }
                }
                .listRowBackground(Theme.bg2)
            } else {
                SettingsGroup("Account", footer: "Your sign-in is stored only on this device.",
                              info: "Search, radio and public playlists work without an account. Signing in adds your personalised home feed, liked songs import, and reporting plays to your YouTube history.") {
                    Button("Sign in with Google") { model.showSignIn = true }
                }
                SettingsGroup("Or paste a cookie") {
                    DisclosureGroup("Paste a cookie (e.g. from another computer)") {
                        CookiePasteForm { account in
                            model.showToast("Signed in as \(account)")
                            Task { await model.refreshStatus() }
                        }.padding(.vertical, 6)
                    }
                }
            }
        }
        .settingsPage("YouTube Music")
        .task {
            guard auth.authenticated, model.youtubeOn else { return }
            await AppEnvironment.shared.youtube.auth.refreshAccountInfo(force: false)
            await model.refreshStatus()
        }
        .confirmationDialog("Sign out of YouTube Music on this device?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { signOut() }
            Button("Cancel", role: .cancel) {}
        }
    }

    /// Avatar + name + handle, with how the sign-in was made as a caption.
    private var accountHeader: some View {
        let name = auth.accountName ?? auth.account ?? "YouTube account"
        return HStack(spacing: 12) {
            AsyncImage(url: auth.accountPhoto.flatMap { URL(string: $0) }) { img in
                img.resizable().scaledToFill()
            } placeholder: {
                Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(Theme.muted)
            }
            .frame(width: 44, height: 44).clipShape(Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.headline).foregroundStyle(Theme.text).lineLimit(1)
                if let h = auth.accountHandle { Text(h).font(.subheadline).foregroundStyle(Theme.muted).lineLimit(1) }
                Text(auth.source == "webview" ? "via Google sign-in" : "via pasted cookie").font(.caption).foregroundStyle(Theme.muted)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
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

struct PlexPage: View {
    @Environment(AppModel.self) private var model
    @State private var waiting = false
    @State private var servers: [PlexServer] = []
    @State private var error: String?
    @State private var manualURL = ""
    @State private var manualToken = ""
    @State private var showServers = false
    @State private var auth = WebAuth()
    @State private var pollTask: Task<Void, Never>?
    @State private var confirmDisconnect = false

    var body: some View {
        let info = model.status.plex
        let manualReady = !manualURL.trimmingCharacters(in: .whitespaces).isEmpty && !manualToken.trimmingCharacters(in: .whitespaces).isEmpty
        List {
            SettingsGroup("Server", footer: "Songs also in your Plex library can play from Plex.",
                          info: "When a track also exists in your Plex music library, it can play from Plex (lossless if your files are), in the order set in Audio sources.") {
                if info.connected {
                    LabeledContent("Connected", value: info.url ?? "")
                    if info.loggedIn { Button("Change server") { Task { await loadServers() } } }
                } else if !waiting && servers.isEmpty {
                    Button("Sign in with Plex") { Task { await signIn() } }
                }
                if waiting { SettingsNote("Waiting for approval… If no window opened, open plex.tv.") }
                if let error { SettingsNote(error, .danger) }
            }
            if showServers || (!servers.isEmpty && !info.connected) {
                ForEach(servers, id: \.clientIdentifier) { s in
                    SettingsGroup(s.name + (s.owned ? "" : " (shared)")) {
                        ForEach(s.connections, id: \.uri) { c in
                            let kind = c.relay ? "Relay" : c.local ? "Local" : "Remote"
                            let shown = c.uri.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
                            Button("\(kind) · \(String(shown.prefix(48)))") { connect(c.uri, s.accessToken) }
                        }
                    }
                }
            }
            SettingsGroup("Manual connection") {
                TextField("http://192.168.1.10:32400", text: $manualURL).formField(true)
                TextField("X-Plex-Token", text: $manualToken).formField()
                Button("Connect") { connect(manualURL.trimmingCharacters(in: .whitespaces), manualToken.trimmingCharacters(in: .whitespaces)) }
                    .disabled(!manualReady)
            }
            if info.connected {
                Section {
                    Button("Disconnect", role: .destructive) { confirmDisconnect = true }
                }
                .listRowBackground(Theme.bg2)
            }
        }
        .settingsPage("Plex")
        .onDisappear { pollTask?.cancel() }
        .confirmationDialog("Disconnect from Plex?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { Task { await AppEnvironment.shared.data.plex.disconnect(); await model.refreshStatus() } }
            Button("Cancel", role: .cancel) {}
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

struct JellyfinPage: View {
    @Environment(AppModel.self) private var model
    @State private var url = ""
    @State private var user = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?
    @State private var confirmDisconnect = false

    var body: some View {
        let info = model.status.jellyfin
        List {
            if info.connected {
                SettingsGroup("Connected", info: "Like Plex: when a song is also in your Jellyfin music library, it can play from there (lossless if your files are).") {
                    LabeledContent("Server", value: info.serverName ?? "Jellyfin")
                    LabeledContent("User", value: info.user ?? "")
                    LabeledContent("Address", value: info.url ?? "")
                }
                Section {
                    Button("Disconnect", role: .destructive) { confirmDisconnect = true }
                }
                .listRowBackground(Theme.bg2)
            } else {
                SettingsGroup("Sign in", footer: "The sign-in is stored only on this device.",
                              info: "Like Plex: when a song is also in your Jellyfin music library, it can play from there (lossless if your files are).") {
                    TextField("Server URL, e.g. http://192.168.1.10:8096", text: $url).formField(true)
                    TextField("Username", text: $user).formField()
                    SecureField("Password", text: $password)
                    if let error { SettingsNote(error, .danger) }
                    Button(busy ? "Connecting…" : "Connect") { connect() }
                        .disabled(busy || url.trimmingCharacters(in: .whitespaces).isEmpty || user.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .settingsPage("Jellyfin")
        .confirmationDialog("Disconnect from Jellyfin?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { Task { await AppEnvironment.shared.data.jellyfin.disconnect(); await model.refreshStatus() } }
            Button("Cancel", role: .cancel) {}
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

struct LastFmPage: View {
    @Environment(AppModel.self) private var model
    @State private var key = ""
    @State private var secret = ""
    @State private var busy = false
    @State private var auth = WebAuth()
    @State private var confirmDisconnect = false

    var body: some View {
        let info = model.status.lastfm
        List {
            if !info.configured {
                SettingsGroup("API account", footer: "Create one at last.fm/api/account/create with callback ytp://lastfm.",
                              info: "Scrobbles what you listen to and adds Last.fm's similar tracks to recommendations and autoplay. Create an API account at last.fm/api/account/create (callback URL: ytp://lastfm), then paste the key and secret.") {
                    TextField("API key", text: $key).formField()
                    SecureField("Shared secret", text: $secret)
                    Button("Save") { save() }
                        .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty || secret.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } else if !info.connected {
                SettingsGroup(info: "Scrobbles what you listen to and adds Last.fm's similar tracks to recommendations and autoplay.") {
                    Button(busy ? "Connecting…" : "Connect Last.fm") { connect() }.disabled(busy)
                }
            } else {
                SettingsGroup("Account",
                              info: "Scrobbles what you listen to and adds Last.fm's similar tracks to recommendations and autoplay.") {
                    LabeledContent("Scrobbling as", value: info.username ?? "")
                }
                ScrobbleFeaturesSection(targetId: ScrobbleTargetID.lastfm, displayName: "Last.fm")
                Section {
                    Button("Disconnect", role: .destructive) { confirmDisconnect = true }
                }
                .listRowBackground(Theme.bg2)
            }
        }
        .settingsPage("Last.fm")
        .confirmationDialog("Disconnect from Last.fm?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { Task { await AppEnvironment.shared.data.lastfm.disconnect(); await model.refreshStatus() } }
            Button("Cancel", role: .cancel) {}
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
