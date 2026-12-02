#if os(iOS)
import SwiftUI
import YTPCore
import YTPYouTube

/// Settings (spec-ui 4.8): KEEP/ADAPT panels in the iOS order. DROP: Tailscale, This device, yt-dlp (the playback
/// engine has no updatable extractor), the request log is not built.
struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    PageTitle("Settings")
                    SourcesPanel().id("sources")
                    YouTubePanel()
                    PlexPanel()
                    JellyfinPanel().id("jellyfin")
                    FolderPanel().id("music-folder")
                    LastFmPanel()
                    SpotifyInfoPanel().id("spotify")
                    DeezerPanel()
                    FreshPanel()
                    PlaybackPanel()
                    SettingsYtDlpSection()
                    ServerSyncSection()
                    BackupSection()
                    RequestLogPanel()
                    VersionPanel().id("version")
                }
                .padding(.horizontal, Metrics.page).padding(.bottom, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: model.settingsAnchor, initial: true) { _, anchor in
                guard let anchor else { return }
                Task {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    withAnimation { proxy.scrollTo(anchor, anchor: .top) }
                    model.settingsAnchor = nil
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .task { await model.refreshStatus() }
    }
}

// MARK: - Audio sources (4.8.1)

struct SourcesPanel: View {
    @Environment(AppModel.self) private var model

    private var order: [SourcePref] {
        var seen = Set<SourceId>()
        var out = model.prefs.sources.filter { seen.insert($0.id).inserted }
        for d in SourceId.allCases where !seen.contains(d) { out.append(SourcePref(id: d, on: true)) }
        return out
    }

    private func state(_ s: SourceId) -> (text: String, ready: Bool) {
        let st = model.status
        switch s {
        case .plex:
            return st.plex.connected ? ("Connected · \(st.plex.url ?? "")", true) : ("Not connected (see Plex below)", false)
        case .jellyfin:
            let j = st.jellyfin
            return j.connected ? ("Connected to \(j.serverName ?? j.url ?? "Jellyfin") as \(j.user ?? "")", true) : ("Not connected (see Jellyfin below)", false)
        case .local:
            let f = st.folder
            switch f.state {
            case .none: return ("No folder on this device (see Music folder below)", false)
            case .permission: return ("Needs a click to read the folder again (see Music folder below)", false)
            case .repick: return ("Pick the folder again for this visit (see Music folder below)", false)
            case .ready:
                if f.scanning { return ("Scanning… \(f.scanned) file\(f.scanned == 1 ? "" : "s") so far", false) }
                return ("\(f.tracks) track\(f.tracks == 1 ? "" : "s") in “\(f.name ?? "")” on this device", f.tracks > 0)
            }
        case .youtube:
            let a = st.ytmusic
            return (a.authenticated ? (a.account.map { "Signed in as \($0)" } ?? "Signed in") : "Not signed in (anonymous)", true)
        }
    }

    var body: some View {
        let list = order
        let anyOn = list.contains { $0.on }
        let usable = list.contains { $0.on && state($0.id).ready }
        Panel("Audio sources", dot: usable ? .ok : .warn) {
            MutedText("For each song the app tries these from top to bottom and plays the first one that has it. YouTube includes your on-device copies of YouTube plays. With YouTube off the app uses only your libraries: no YouTube search, home feed or radio — those come from your libraries instead.", size: 13)
            ForEach(Array(list.enumerated()), id: \.element.id) { i, pref in
                let st = state(pref.id)
                HStack(spacing: 10) {
                    Text("\(i + 1)").font(.ytp(13, .semibold)).foregroundStyle(Theme.muted).frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pref.id.displayName).font(.ytp(15, .semibold)).foregroundStyle(pref.on ? Theme.text : Theme.muted)
                        Text((pref.on ? "" : "Off · ") + st.text).font(.ytp(12))
                            .foregroundStyle(pref.on && !st.ready ? Theme.warn : Theme.muted)
                    }
                    Spacer(minLength: 4)
                    VStack(spacing: 0) {
                        Button { move(i, -1) } label: { Image(systemName: "chevron.up").frame(width: 32, height: 20) }.disabled(i == 0)
                        Button { move(i, 1) } label: { Image(systemName: "chevron.down").frame(width: 32, height: 20) }.disabled(i == list.count - 1)
                    }
                    .buttonStyle(.plain).foregroundStyle(Theme.muted).font(.system(size: 13, weight: .bold))
                    Toggle("", isOn: Binding(get: { pref.on }, set: { v in set(pref.id, v) })).labelsHidden().tint(Theme.accent)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAction(named: "Move up") { move(i, -1) }
                .accessibilityAction(named: "Move down") { move(i, 1) }
            }
            if !anyOn { Text("Everything is off, so nothing can play.").font(.ytp(13)).foregroundStyle(Theme.warn) }
            else if !usable { Text("None of the sources that are on is set up yet, so nothing can play.").font(.ytp(13)).foregroundStyle(Theme.warn) }
            if !model.youtubeOn { MutedText("YouTube is off: nothing is sent to YouTube, and songs only play when one of your libraries has them.") }
        }
    }

    private func move(_ i: Int, _ d: Int) {
        var l = order
        guard l.indices.contains(i + d) else { return }
        l.swapAt(i, i + d)
        model.updatePrefs { $0.sources = l }
    }

    private func set(_ id: SourceId, _ on: Bool) {
        var l = order
        if let i = l.firstIndex(where: { $0.id == id }) { l[i].on = on }
        model.updatePrefs { $0.sources = l }
    }
}

// MARK: - Spotify / Deezer / Fresh start / Version

struct SpotifyInfoPanel: View {
    var body: some View {
        Panel("Spotify playlists") {
            MutedText("Spotify playlists imported on the Playlists page show their first 100 songs from Spotify's public page. For longer ones, “Sync now” on the playlist copies its link and opens Chosic's playlist exporter: paste the link there, download the CSV and open it with YTP (Share → YTP, or “Or choose the CSV” on the playlist) to fill in the rest.")
        }
    }
}

struct DeezerPanel: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Panel("Deezer", dot: model.prefs.deezer ? .ok : .off) {
            SwitchRow(label: "Show the Deezer favourites import in Library → Import",
                      isOn: Binding(get: { model.prefs.deezer }, set: { v in model.updatePrefs { $0.deezer = v } }))
        }
    }
}

struct FreshPanel: View {
    @Environment(AppModel.self) private var model
    @State private var confirm = false

    var body: some View {
        let p = model.status.profile
        Panel("Fresh start", dot: p.active == .fresh ? .ok : .off) {
            MutedText("Listen as a brand-new user with no history — handy for discovering music outside your usual taste, or for guests. While it's on, YouTube Music sees an anonymous new listener (not your Google account), the app keeps a separate play history and queue that its recommendations learn from, and nothing is scrobbled to Last.fm or added to your YouTube history. Your library, playlists and settings stay the same.")
            ProfileToggle()
            if p.freshPlays > 0 || p.active == .fresh {
                let since = p.freshStartedAt.map { " since " + Date(timeIntervalSince1970: TimeInterval($0)).formatted(date: .abbreviated, time: .omitted) } ?? ""
                MutedText("Fresh start history: \(p.freshPlays) play\(p.freshPlays == 1 ? "" : "s")\(since).")
                Button("Reset to brand new") { confirm = true }.buttonStyle(.pill(small: true))
            }
        }
        .confirmationDialog("Forget everything the Fresh start profile has learned and start over?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Reset to brand new", role: .destructive) {
                Task {
                    do {
                        _ = try await AppEnvironment.shared.data.profiles.resetFresh()
                        model.showToast("Fresh start profile reset — brand new again")
                        await model.refreshStatus()
                    } catch { model.showError(error) }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct VersionPanel: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let v = model.status.version
        Panel("Version") {
            HStack(spacing: 0) {
                Text("App version \(v.version) (\(v.build))").foregroundStyle(Theme.muted)
                if let c = v.commit {
                    Text(" · commit ").foregroundStyle(Theme.muted)
                    if let url = URL(string: "https://github.com/Person1080p/ytplayer/commit/\(c)") {
                        Link(String(c.prefix(7)), destination: url).foregroundStyle(Theme.accent)
                    }
                }
                if let b = v.builtAt {
                    Text(" · built \(Date(timeIntervalSince1970: TimeInterval(b)).formatted(date: .abbreviated, time: .omitted))").foregroundStyle(Theme.muted)
                }
            }.font(.ytp(13))
        }
    }
}

/// Optional read-only YouTube request log (checklist 92): newest first, in memory, no cookies or headers.
struct RequestLogPanel: View {
    @Environment(AppModel.self) private var model
    @State private var entries: [YtLogEntry] = []

    var body: some View {
        let prefs = model.prefs
        Panel("YouTube request log") {
            SwitchRow(label: "Record YouTube requests (kept in memory only)",
                      isOn: Binding(get: { prefs.logYoutube }, set: { v in model.updatePrefs { $0.logYoutube = v } }))
            if prefs.logYoutube {
                FlowRow {
                    Button("Refresh") { reload() }.buttonStyle(.pill(small: true))
                    Button("Clear") { AppEnvironment.shared.youtube.requestLog.clear(); reload() }.buttonStyle(.pill(small: true))
                }
                if entries.isEmpty {
                    MutedText("No requests recorded yet.")
                } else {
                    ForEach(Array(entries.enumerated()), id: \.offset) { _, e in
                        let status = e.status.map { " \($0)" } ?? ""
                        Text("\(e.kind)/\(e.endpoint) \(e.detail) · \(e.outcome)\(status) · \(e.ms) ms" + (e.error.map { " · \($0)" } ?? ""))
                            .font(.ytp(12)).foregroundStyle(Theme.text)
                    }
                }
            }
        }
        .onAppear { reload() }
    }

    private func reload() { entries = Array(AppEnvironment.shared.youtube.requestLog.recent(40).reversed()) }
}

#endif
