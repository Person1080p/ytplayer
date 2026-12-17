#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// Settings → Scrobbling: every target with its own toggle and account page. The global "Scrobble" switch is in
/// Playback & quality; Fresh start disables all of them.
struct ScrobblingPage: View {
    @Environment(AppModel.self) private var model
    @State private var rows: [ScrobbleTargetStatus] = []

    private var hub: ScrobbleHub { AppEnvironment.shared.data.scrobble }

    var body: some View {
        List {
            ForEach(rows) { r in
                SettingsGroup(r.name, footer: footer(r)) {
                    Toggle("Send scrobbles", isOn: Binding(get: { r.enabled }, set: { v in hub.setEnabled(r.id, v); reload() }))
                        .disabled(!r.connected)
                    if r.connected {
                        Toggle("♥ Sync loves", isOn: Binding(get: { r.loveEnabled }, set: { v in hub.setLoveEnabled(r.id, v); reload() }))
                        Toggle("Playlists", isOn: Binding(get: { r.playlistsEnabled }, set: { v in hub.setPlaylistsEnabled(r.id, v); reload() }))
                        Toggle("Recommendations & Home", isOn: Binding(get: { r.recommendationsEnabled }, set: { v in hub.setRecommendationsEnabled(r.id, v); reload() }))
                    }
                    SettingsNavRow(icon: icon(r.id), tint: tint(r.id), title: r.connected ? "Account & sync" : "Set up",
                                   value: r.connected ? (r.username ?? "Connected") : "Not connected", page: page(r.id))
                }
            }
            if !model.prefs.scrobble {
                SettingsGroup(footer: "Scrobbling is switched off in Playback & quality.") { EmptyView() }
            }
        }
        .settingsPage("Scrobbling")
        .onAppear(perform: reload)
        .onChange(of: model.scrobbleTick) { _, _ in reload() }
        .tint(Theme.accent)
    }

    private func reload() { rows = hub.status() }

    private func footer(_ r: ScrobbleTargetStatus) -> String? {
        r.queued > 0 ? "\(r.queued) waiting to be sent" : nil
    }

    private func page(_ id: String) -> SettingsPage {
        switch id {
        case ScrobbleTargetID.listenbrainz: return .listenbrainz
        case ScrobbleTargetID.librefm: return .librefm
        case ScrobbleTargetID.custom: return .customScrobble
        default: return .lastfm
        }
    }

    private func icon(_ id: String) -> String {
        switch id {
        case ScrobbleTargetID.listenbrainz: return "waveform"
        case ScrobbleTargetID.librefm: return "dot.radiowaves.right"
        case ScrobbleTargetID.custom: return "server.rack"
        default: return "dot.radiowaves.left.and.right"
        }
    }

    private func tint(_ id: String) -> Color {
        switch id {
        case ScrobbleTargetID.listenbrainz: return Color(hex: 0x353070)
        case ScrobbleTargetID.librefm: return Color(hex: 0x2e7d32)
        case ScrobbleTargetID.custom: return .gray
        default: return Color(hex: 0xd51007)
        }
    }
}

extension ScrobblingPage {
    /// Root row status, e.g. "Last.fm, ListenBrainz".
    static func summary(_ model: AppModel) -> String {
        _ = model.status.lastfm      // refreshed whenever a scrobble page changes something
        return AppEnvironment.shared.data.scrobble.summary()
    }
}

/// ListenBrainz and the custom ListenBrainz-compatible server: a token (and, for custom, the base URL).
struct ListenBrainzPage: View {
    enum Kind { case listenbrainz, custom }
    let kind: Kind
    @Environment(AppModel.self) private var model
    @State private var url = ""
    @State private var token = ""
    @State private var busy = false
    @State private var connected = false
    @State private var username = ""
    @State private var confirmDisconnect = false

    private var hub: ScrobbleHub { AppEnvironment.shared.data.scrobble }
    private var target: ListenBrainzTarget { kind == .custom ? hub.custom : hub.listenBrainz }
    private var canConnect: Bool {
        !busy && !token.trimmingCharacters(in: .whitespaces).isEmpty && (kind == .listenbrainz || !url.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    var body: some View {
        List {
            if connected {
                SettingsGroup("Account") {
                    LabeledContent("Connected as", value: username.isEmpty ? "Connected" : username)
                    if kind == .custom { LabeledContent("Server", value: AppEnvironment.shared.data.store.settings.string(SettingsKey.customScrobbleURL) ?? "") }
                    Button(busy ? "Checking…" : "Validate") { validate() }.disabled(busy)
                }
                ScrobbleFeaturesSection(targetId: target.id, displayName: target.displayName)
                Section {
                    Button("Disconnect", role: .destructive) { confirmDisconnect = true }
                }
                .listRowBackground(Theme.bg2)
            } else {
                SettingsGroup(kind == .custom ? "Server" : "Token",
                              footer: kind == .custom ? "Maloja: https://host/apis/listenbrainz. Koito and multi-scrobbler: their ListenBrainz URL." : nil) {
                    if kind == .custom { TextField("Base URL", text: $url).formField(true) }
                    SecureField(kind == .custom ? "Token" : "User token", text: $token)
                    if kind == .listenbrainz, let link = URL(string: "https://listenbrainz.org/settings/") {
                        Link("Get your token", destination: link)
                    }
                    Button(busy ? "Checking…" : "Validate and connect") { connect() }.disabled(!canConnect)
                }
            }
        }
        .settingsPage(kind == .custom ? "Custom server" : "ListenBrainz")
        .onAppear(perform: reload)
        .confirmationDialog("Disconnect?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) {
                target.disconnect()
                if kind == .custom { AppEnvironment.shared.data.store.settings.deleteAll(withPrefix: SettingsKey.customScrobbleURL) }
                hub.discardQueue(target.id)
                reload()
                Task { await model.refreshStatus() }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func reload() {
        connected = target.isConnected
        username = target.username ?? ""
    }

    private func connect() {
        busy = true
        Task {
            do {
                if kind == .custom {
                    let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard ListenBrainzTarget.normalizeBase(u) != nil else { throw YTPError.badRequest("Enter a full http(s) URL") }
                    AppEnvironment.shared.data.store.settings.set(SettingsKey.customScrobbleURL, ListenBrainzTarget.normalizeBase(u) ?? u)
                }
                let name = try await target.connect(token: token)
                token = ""
                model.showToast(name.isEmpty ? "Connected" : "Connected as \(name)")
            } catch { model.showError(error) }
            busy = false
            reload()
            await model.refreshStatus()
        }
    }

    private func validate() {
        busy = true
        Task {
            do {
                let name = try await target.validate()
                model.showToast(name.isEmpty ? "Token is valid" : "Token is valid for \(name)")
            } catch { model.showError(error) }
            busy = false
            reload()
        }
    }
}

/// Libre.fm: user name and password exchange for a session key once; the password is never stored.
struct LibreFmPage: View {
    @Environment(AppModel.self) private var model
    @State private var user = ""
    @State private var password = ""
    @State private var busy = false
    @State private var connected = false
    @State private var username = ""
    @State private var confirmDisconnect = false

    private var hub: ScrobbleHub { AppEnvironment.shared.data.scrobble }

    var body: some View {
        List {
            if connected {
                SettingsGroup("Account") { LabeledContent("Scrobbling as", value: username) }
                ScrobbleFeaturesSection(targetId: ScrobbleTargetID.librefm, displayName: "Libre.fm")
                Section {
                    Button("Disconnect", role: .destructive) { confirmDisconnect = true }
                }
                .listRowBackground(Theme.bg2)
            } else {
                SettingsGroup("Sign in", footer: "The password is only used to get a session and is not kept.") {
                    TextField("User name", text: $user).formField()
                    SecureField("Password", text: $password)
                    Button(busy ? "Connecting…" : "Connect") { connect() }
                        .disabled(busy || user.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty)
                }
            }
        }
        .settingsPage("Libre.fm")
        .onAppear(perform: reload)
        .confirmationDialog("Disconnect from Libre.fm?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) {
                hub.libreFm.disconnect()
                hub.discardQueue(ScrobbleTargetID.librefm)
                reload()
                Task { await model.refreshStatus() }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func reload() {
        connected = hub.libreFm.isConnected
        username = hub.libreFm.username ?? ""
    }

    private func connect() {
        busy = true
        let u = user, p = password
        password = ""
        Task {
            do {
                let name = try await hub.libreFm.connect(username: u, password: p)
                model.showToast("Libre.fm connected as \(name)")
            } catch { model.showError(error) }
            busy = false
            reload()
            await model.refreshStatus()
        }
    }
}

/// Shared first-class feature toggles and library-import actions embedded on every connected scrobble service page
/// (Last.fm, ListenBrainz, Libre.fm, and Custom server).
struct ScrobbleFeaturesSection: View {
    let targetId: String
    let displayName: String
    @Environment(AppModel.self) private var model
    @State private var scrobbleOn = true
    @State private var loveOn = true
    @State private var syncMode: Prefs.LastfmSync = .off
    @State private var playlistsOn = true
    @State private var recsOn = true
    @State private var busy = false
    @State private var confirmSync = false
    @State private var browsePlaylists = false

    private var hub: ScrobbleHub { AppEnvironment.shared.data.scrobble }

    var body: some View {
        SettingsGroup("Features", footer: "Controls what \(displayName) is used for across scrobbling, library sync, playlists, and Home picks.") {
            Toggle("Send scrobbles", isOn: Binding(get: { scrobbleOn }, set: { v in scrobbleOn = v; hub.setEnabled(targetId, v) }))
            Toggle("♥ also loves on \(displayName)", isOn: Binding(get: { loveOn }, set: { v in loveOn = v; hub.setLoveEnabled(targetId, v) }))
            Picker("Daily loves sync", selection: Binding(get: { syncMode }, set: { v in syncMode = v; hub.setSyncMode(targetId, v) })) {
                Text("Off").tag(Prefs.LastfmSync.off)
                Text("Loved tracks → library").tag(Prefs.LastfmSync.pull)
                Text("Two-way").tag(Prefs.LastfmSync.both)
            }
            Toggle("Playlists", isOn: Binding(get: { playlistsOn }, set: { v in playlistsOn = v; hub.setPlaylistsEnabled(targetId, v) }))
            Toggle("Recommendations & Home", isOn: Binding(get: { recsOn }, set: { v in recsOn = v; hub.setRecommendationsEnabled(targetId, v) }))
        }
        .tint(Theme.accent)
        SettingsGroup("Library & playlists") {
            Button("Import loved tracks") {
                runImport("\(displayName) loved tracks") { try await $0.importScrobbleLoves(targetId: targetId) }
            }.disabled(busy)
            Button("Sync loves both ways…") { confirmSync = true }.disabled(busy)
            Button("Import top tracks") {
                runImport("\(displayName) top tracks") { try await $0.importScrobbleTracks(targetId: targetId, recent: false) }
            }.disabled(busy)
            Button("Import recent listens") {
                runImport("\(displayName) recent listens") { try await $0.importScrobbleTracks(targetId: targetId, recent: true) }
            }.disabled(busy)
            if playlistsOn {
                Button("Browse & import playlists…") { browsePlaylists = true }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: model.scrobbleTick) { _, _ in reload() }
        .confirmationDialog("Two-way sync with \(displayName)", isPresented: $confirmSync, titleVisibility: .visible) {
            Button("Sync both ways") {
                runImport("\(displayName) sync") { try await $0.syncScrobbleLoves(targetId: targetId) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every library song not yet loved on \(displayName) gets loved, and loved tracks not in the library are added.\n\nAfter this first sync, removing a song on one side removes it on the other.")
        }
        .sheet(isPresented: $browsePlaylists) {
            ScrobblePlaylistBrowserSheet(serviceId: targetId) { imported in
                model.push(.scrobblePlaylist(id: imported.id))
            }
            .presentationDetents([.large]).presentationDragIndicator(.visible)
            .ytpSheetBackground(Theme.bg).preferredColorScheme(.dark)
        }
    }

    private func reload() {
        guard let st = hub.status().first(where: { $0.id == targetId }) else { return }
        scrobbleOn = st.enabled
        loveOn = st.loveEnabled
        syncMode = st.syncMode
        playlistsOn = st.playlistsEnabled
        recsOn = st.recommendationsEnabled
    }

    private func runImport(_ label: String, _ job: @escaping @Sendable (any ImportService) async throws -> Int) {
        busy = true
        Task {
            do {
                _ = try await job(AppEnvironment.shared.data.imports)
                model.showToast("\(label) import started")
            } catch { model.showError(error) }
            busy = false
        }
    }
}
#endif
