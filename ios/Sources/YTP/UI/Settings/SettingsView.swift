#if os(iOS)
import SwiftUI
import YTPCore
import YTPData
import YTPYouTube

// MARK: - Shared settings kit

/// A grouped-list section with the dark row background, an optional ⓘ popover and one short footer line.
struct SettingsGroup<Content: View>: View {
    var title: String?
    var footer: String?
    var info: String?
    @ViewBuilder let content: Content

    init(_ title: String? = nil, footer: String? = nil, info: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title; self.footer = footer; self.info = info; self.content = content()
    }

    var body: some View {
        Section {
            content
        } header: {
            if title != nil || info != nil {
                HStack(spacing: 6) {
                    if let title { Text(title) }
                    if let info { InfoButton(text: info) }
                }
                .textCase(nil)
            }
        } footer: {
            if let footer { Text(footer) }
        }
        .listRowBackground(Theme.bg2)
    }
}

/// ⓘ button that opens a short explanation in a popover (a small sheet-like bubble on iPhone).
struct InfoButton: View {
    let text: String
    @State private var shown = false

    var body: some View {
        Button { shown = true } label: {
            Image(systemName: "info.circle").font(.system(size: 14)).foregroundStyle(Theme.muted)
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("More information")
        .popover(isPresented: $shown) {
            Text(text).font(.ytp(14)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                .padding(16).frame(width: 300, alignment: .leading)
                .presentationCompactAdaptation(.popover)
                .background(Theme.bg2)
        }
    }
}

/// Compact status / error line: caption size, secondary colour unless tinted.
struct SettingsNote: View {
    enum Tone { case plain, warn, danger }
    let text: String
    var tone: Tone = .plain
    init(_ text: String, _ tone: Tone = .plain) { self.text = text; self.tone = tone }
    var body: some View {
        Text(text).font(.footnote)
            .foregroundStyle(tone == .warn ? Theme.warn : tone == .danger ? Theme.danger : Theme.muted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Collapsible "Details" for diagnostics and long error text.
struct SettingsDetails<Content: View>: View {
    var title = "Details"
    @ViewBuilder let content: Content
    var body: some View {
        DisclosureGroup(title) {
            VStack(alignment: .leading, spacing: 4) { content }
        }
        .font(.footnote).foregroundStyle(Theme.muted)
    }
}

/// A row that shows a primary action in the accent colour or a destructive one in red.
struct SettingsButton: View {
    var title: String
    var role: ButtonRole?
    var disabled = false
    let action: () -> Void
    init(_ title: String, role: ButtonRole? = nil, disabled: Bool = false, action: @escaping () -> Void) {
        self.title = title; self.role = role; self.disabled = disabled; self.action = action
    }
    var body: some View {
        Button(role: role, action: action) { Text(title) }.disabled(disabled)
    }
}

@MainActor func dismissKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

extension View {
    /// Native grouped-form page in the app's dark palette. Dismisses the keyboard on scroll, on a tap outside the
    /// fields and with a Done button. The tab's NavigationStack already carries the mini-player safe-area inset,
    /// so the List scrolls clear of it.
    func settingsPage(_ title: String) -> some View {
        self.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .scrollContentBackground(.hidden).background(Theme.bg)
            .scrollDismissesKeyboard(.interactively)
            .tint(Theme.accent)
            // No tap gesture on the list: on iOS it swallows the taps meant for NavigationLink rows and buttons
            // (the round-4 build's rows were unclickable). Scrolling and the keyboard's Done button dismiss instead.
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { dismissKeyboard() }
                }
            }
    }

    /// Plain text-field look inside a form row.
    func formField(_ url: Bool = false) -> some View {
        self.textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(url ? .URL : .default)
    }
}

/// Root row: icon badge, title, short status value on the right, chevron.
struct SettingsNavRow: View {
    let icon: String
    var tint: Color = Theme.accent
    let title: String
    var value: String = ""
    var valueTone: SettingsNote.Tone = .plain
    let page: SettingsPage

    var body: some View {
        NavigationLink(value: Route.settings(page)) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background {
                        // Glass-tinted badge: the colour with a soft top highlight and a hairline rim.
                        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
                        shape.fill(tint)
                            .overlay(shape.fill(LinearGradient(colors: [.white.opacity(0.28), .clear], startPoint: .top, endPoint: .center)))
                            .overlay(shape.strokeBorder(.white.opacity(0.22), lineWidth: 0.75))
                    }
                Text(title).foregroundStyle(Theme.text).lineLimit(1)
                Spacer(minLength: 8)
                if !value.isEmpty {
                    Text(value).font(.subheadline).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(valueTone == .warn ? Theme.warn : valueTone == .danger ? Theme.danger : Theme.muted)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

enum SettingsPage: Hashable {
    case sources, artwork, youtube, plex, jellyfin, lastfm, scrobbling, listenbrainz, librefm, customScrobble, folder, playback, offline, contentFilters, server, backup, ytdlp, requestLog, playbackDiagnostics
}

struct SettingsPageView: View {
    let page: SettingsPage
    var body: some View {
        switch page {
        case .sources: SourcesPage()
        case .artwork: ArtworkSourcesPage()
        case .youtube: YouTubePage()
        case .plex: PlexPage()
        case .jellyfin: JellyfinPage()
        case .lastfm: LastFmPage()
        case .scrobbling: ScrobblingPage()
        case .listenbrainz: ListenBrainzPage(kind: .listenbrainz)
        case .librefm: LibreFmPage()
        case .customScrobble: ListenBrainzPage(kind: .custom)
        case .folder: OfflineSongsPage()
        case .playback: PlaybackPage()
        case .offline: OfflineSongsPage()
        case .contentFilters: ContentFiltersSheet(filterStore: AppEnvironment.shared.data.contentFilters)
        case .server: ServerSyncSection()
        case .backup: BackupSection()
        case .ytdlp: SettingsYtDlpSection()
        case .requestLog: RequestLogPanel()
        case .playbackDiagnostics: PlaybackDiagnosticsPanel()
        }
    }
}

// MARK: - Root

/// Settings root (spec-ui 4.8): an inset-grouped list of concise rows. Each pushes a form page.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var sync = SyncStatus()
    @State private var ytdlp = ""
    @State private var backup = BackupManager.shared
    @State private var confirmReset = false

    var body: some View {
        let st = model.status
        ScrollViewReader { proxy in
        List {
            SettingsGroup("Accounts & sources") {
                SettingsNavRow(icon: "arrow.up.arrow.down", tint: .gray, title: "Audio sources", value: sourcesValue, page: .sources)
                SettingsNavRow(icon: "photo.on.rectangle.angled", tint: .pink, title: "Artwork sources", value: "", page: .artwork)
                SettingsNavRow(icon: "play.rectangle.fill", tint: Theme.youtubeBadge, title: "YouTube Music", value: youtubeValue.text, valueTone: youtubeValue.tone, page: .youtube)
                SettingsNavRow(icon: "chevron.right.2", tint: Theme.plex, title: "Plex", value: st.plex.connected ? "Connected" : "Not connected", page: .plex)
                SettingsNavRow(icon: "server.rack", tint: Theme.jellyfinBadge, title: "Jellyfin", value: st.jellyfin.connected ? (st.jellyfin.user ?? "Connected") : "Not connected", page: .jellyfin)
                SettingsNavRow(icon: "dot.radiowaves.left.and.right", tint: Color(hex: 0xd51007), title: "Scrobbling", value: ScrobblingPage.summary(model), page: .scrobbling)
                Toggle(isOn: Binding(get: { model.prefs.deezer }, set: { v in model.updatePrefs { $0.deezer = v } })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Deezer").foregroundStyle(Theme.text)
                        Text("Show the Deezer favourites import in Library → Import")
                            .font(.footnote).foregroundStyle(Theme.muted)
                    }
                }
                .tint(Theme.accent)
            }
            SettingsGroup("Playback") {
                SettingsNavRow(icon: "slider.horizontal.3", tint: Theme.accent2, title: "Playback & quality", value: qualityValue, page: .playback)
                SettingsNavRow(icon: "folder.fill", tint: Theme.folderBadge, title: "Local music & cache",
                               value: localMusicValue.text, valueTone: localMusicValue.tone, page: .offline)
                SettingsNavRow(icon: "hand.raised.slash.fill", tint: .orange, title: "Hidden & blocked",
                               value: { let n = AppEnvironment.shared.data.contentFilters.allRules().count; return n == 0 ? "None" : "\(n)" }(),
                               page: .contentFilters)
            }
            SettingsGroup("Sync & backup") {
                SettingsNavRow(icon: "arrow.triangle.2.circlepath", tint: .blue, title: "Server & sync", value: syncValue.text, valueTone: syncValue.tone, page: .server)
                SettingsNavRow(icon: "externaldrive.fill", tint: .teal, title: "Backup & restore", value: backupValue.text, valueTone: backupValue.tone, page: .backup)
            }
            SettingsGroup("Advanced") {
                Toggle(isOn: Binding(get: { st.profile.active == .fresh }, set: { setFresh($0) })) {
                    Label { Text("Fresh start").foregroundStyle(Theme.text) } icon: { Image(systemName: "sparkles").foregroundStyle(Theme.accent) }
                }
                .tint(Theme.accent)
                .accessibilityHint("Listen as a brand-new user: no listening history, not signed in to YouTube, no scrobbling")
                if st.profile.freshPlays > 0 || st.profile.active == .fresh {
                    SettingsNote(freshHistorySummary(st.profile))
                    Button(role: .destructive) { confirmReset = true } label: {
                        Text("Reset Fresh start history")
                    }
                }
                SettingsNavRow(icon: "terminal.fill", tint: .gray, title: "yt-dlp", value: ytdlp, page: .ytdlp)
                SettingsNavRow(icon: "list.bullet.rectangle", tint: .gray, title: "YouTube request log", value: model.prefs.logYoutube ? "On" : "Off", page: .requestLog)
                SettingsNavRow(icon: "waveform.path.ecg", tint: .gray, title: "Playback diagnostics", value: "", page: .playbackDiagnostics)
            }
            SettingsGroup("About") {
                VersionRow().id("version")
            }
        }
        .listStyle(.insetGrouped)
        .settingsPage("Settings")
        .navigationBarTitleDisplayMode(.large)
        .onChange(of: model.settingsAnchor, initial: true) { _, anchor in
            guard let anchor else { return }
            switch anchor {
            case "sources": model.paths[.settings, default: []].append(.settings(.sources))
            case "jellyfin": model.paths[.settings, default: []].append(.settings(.jellyfin))
            case "music-folder": model.paths[.settings, default: []].append(.settings(.folder))
            case "spotify": model.tab = .playlists
            case "version":
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(150))
                    withAnimation { proxy.scrollTo("version", anchor: .bottom) }
                }
            default: break
            }
            model.settingsAnchor = nil
        }
        }
        .task {
            await model.refreshStatus()
            sync = await AppEnvironment.shared.sync.status()
            ytdlp = await YtDlpInfo.shortVersion()
        }
        .confirmationDialog("Forget everything the Fresh start profile has learned and start over?", isPresented: $confirmReset, titleVisibility: .visible) {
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

    // MARK: values

    private var sourcesValue: String {
        let on = model.prefs.sources.filter { $0.on }
        return on.isEmpty ? "All off" : on.map { $0.id.displayName }.prefix(2).joined(separator: " › ") + (on.count > 2 ? " …" : "")
    }

    private var youtubeValue: (text: String, tone: SettingsNote.Tone) {
        let a = model.status.ytmusic
        if !model.youtubeOn { return ("Off", .plain) }
        if a.authenticated { return a.expiredSince != nil ? ("Expired", .danger) : (a.account ?? "Signed in", .plain) }
        return ("Signed out", .plain)
    }

    private var lastFmValue: String {
        let l = model.status.lastfm
        return l.connected ? (l.username ?? "Connected") : l.configured ? "Not connected" : "Not set up"
    }

    private var localMusicValue: (text: String, tone: SettingsNote.Tone) {
        if model.status.device.offlineMode { return ("Offline", .plain) }
        let f = model.status.folder
        let c = model.status.audioCache
        switch f.state {
        case .permission, .repick:
            return ("Needs access", .warn)
        case .none, .ready:
            if f.scanning { return ("Scanning…", .plain) }
            let tracks = max(f.tracks, c.files)
            if tracks > 0 && c.bytes > 0 {
                return ("\(tracks) · \(Format.bytes(c.bytes))", .plain)
            }
            if f.tracks > 0 {
                return ("\(f.tracks) track\(f.tracks == 1 ? "" : "s")", .plain)
            }
            if c.files > 0 {
                return ("\(c.files) · \(Format.bytes(c.bytes))", .plain)
            }
            return ("None", .plain)
        }
    }

    private func freshHistorySummary(_ profile: ProfileInfo) -> String {
        var text = "Fresh start history: \(profile.freshPlays) play\(profile.freshPlays == 1 ? "" : "s")"
        if let since = profile.freshStartedAt {
            let formatted = Date(timeIntervalSince1970: TimeInterval(since)).formatted(date: .abbreviated, time: .omitted)
            text += " since \(formatted)"
        }
        return text + "."
    }

    private func qualityLabel(_ q: QualityPref) -> String {
        switch q {
        case .auto: return "Automatic"
        case .high: return "High"
        case .normal: return "Normal"
        case .low: return "Low"
        }
    }

    private var qualityValue: String {
        let d = model.status.device
        if d.wifiQuality == d.cellularQuality { return qualityLabel(d.wifiQuality) }
        return "\(qualityLabel(d.wifiQuality)) / \(qualityLabel(d.cellularQuality))"
    }

    private var syncValue: (text: String, tone: SettingsNote.Tone) {
        switch sync.reachability {
        case .notConfigured: return ("Not set up", .plain)
        case .checking: return ("Checking…", .plain)
        case .reachable: return ("Connected", .plain)
        default: return ("Can't reach", .warn)
        }
    }

    private var backupValue: (text: String, tone: SettingsNote.Tone) {
        if backup.errorMessage != nil { return ("Problem", .warn) }
        guard let l = backup.last else { return ("Never", .plain) }
        return (l.date.formatted(date: .abbreviated, time: .omitted), .plain)
    }

    private func setFresh(_ fresh: Bool) {
        Task {
            do {
                _ = try await AppEnvironment.shared.data.profiles.setActive(fresh ? .fresh : .main)
                model.showToast(fresh ? "Fresh start on — recommendations without your history" : "Back to your profile")
            } catch { model.showError(error) }
        }
    }
}

// MARK: - Audio sources (4.8.1)

struct SourcesPage: View {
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
            return st.plex.connected ? ("Connected", true) : ("Not connected", false)
        case .jellyfin:
            let j = st.jellyfin
            return j.connected ? ("Connected as \(j.user ?? "")", true) : ("Not connected", false)
        case .local:
            let f = st.folder
            switch f.state {
            case .none: return ("No folder", false)
            case .permission, .repick: return ("Pick the folder again", false)
            case .ready:
                if f.scanning { return ("Scanning… \(f.scanned) file\(f.scanned == 1 ? "" : "s")", false) }
                return ("\(f.tracks) track\(f.tracks == 1 ? "" : "s") in “\(f.name ?? "")”", f.tracks > 0)
            }
        case .youtube:
            let a = st.ytmusic
            return (a.authenticated ? (a.account.map { "Signed in as \($0)" } ?? "Signed in") : "Not signed in", true)
        }
    }

    var body: some View {
        let list = order
        let anyOn = list.contains { $0.on }
        let usable = list.contains { $0.on && state($0.id).ready }
        List {
            SettingsGroup("Order", footer: "Drag to reorder. The first source that has a song plays it.",
                          info: "For each song the app tries these from top to bottom and plays the first one that has it. YouTube includes your on-device copies of YouTube plays. With YouTube off the app uses only your libraries: no YouTube search, home feed or radio.") {
                ForEach(Array(list.enumerated()), id: \.element.id) { i, pref in
                    let st = state(pref.id)
                    HStack(spacing: 10) {
                        Text("\(i + 1)").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.muted).frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pref.id.displayName).foregroundStyle(pref.on ? Theme.text : Theme.muted)
                            Text((pref.on ? "" : "Off · ") + st.text).font(.footnote)
                                .foregroundStyle(pref.on && !st.ready ? Theme.warn : Theme.muted).lineLimit(2)
                        }
                        Spacer(minLength: 4)
                        Toggle("", isOn: Binding(get: { pref.on }, set: { v in set(pref.id, v) })).labelsHidden().tint(Theme.accent)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAction(named: "Move up") { move(i, -1) }
                    .accessibilityAction(named: "Move down") { move(i, 1) }
                }
                .onMove { from, to in
                    var l = order
                    l.move(fromOffsets: from, toOffset: to)
                    model.updatePrefs { $0.sources = l }
                }
            }
            if !anyOn || !usable || !model.youtubeOn {
                Section {
                    if !anyOn { SettingsNote("Everything is off, so nothing can play.", .warn) }
                    else if !usable { SettingsNote("None of the sources that are on is set up yet, so nothing can play.", .warn) }
                    if !model.youtubeOn { SettingsNote("YouTube is off: nothing is sent to YouTube.") }
                }
                .listRowBackground(Theme.bg2)
            }
        }
        .environment(\.editMode, .constant(.active))
        .settingsPage("Audio sources")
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

// MARK: - Version

struct VersionRow: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let v = model.status.version
        HStack(spacing: 0) {
            Text("Version \(v.version) (\(v.build))").foregroundStyle(Theme.muted)
            if let c = v.commit, let url = URL(string: "https://github.com/Person1080p/ytplayer/commit/\(c)") {
                Text(" · ").foregroundStyle(Theme.muted)
                Link(String(c.prefix(7)), destination: url).foregroundStyle(Theme.accent)
            }
            if let b = v.builtAt {
                Text(" · \(Date(timeIntervalSince1970: TimeInterval(b)).formatted(date: .abbreviated, time: .omitted))").foregroundStyle(Theme.muted)
            }
        }
        .font(.footnote).lineLimit(1).minimumScaleFactor(0.8)
    }
}

/// Optional read-only YouTube request log (checklist 92): newest first, in memory, no cookies or headers.
struct RequestLogPanel: View {
    @Environment(AppModel.self) private var model
    @State private var entries: [Line] = []
    @State private var summary = YouTubeRequestLog.Summary()
    @State private var exportURL: URL?

    struct Line: Identifiable {
        let id: String
        let time: String
        let headline: String
        let meta: String
        let error: String?
        let isProblem: Bool
    }

    var body: some View {
        let prefs = model.prefs
        let showData = prefs.logYoutube || !entries.isEmpty
        List {
            SettingsGroup(footer: "Records YouTube requests, duration, and caller in memory only. No cookies or headers.") {
                Toggle("Record YouTube requests", isOn: Binding(get: { prefs.logYoutube }, set: { v in
                    model.updatePrefs { $0.logYoutube = v }
                    reload()
                }))
                .tint(Theme.accent)
                if showData, let url = exportURL {
                    ShareLink(item: url, preview: SharePreview("YTP YouTube request log", image: Image(systemName: "doc.text"))) {
                        Label("Export .log file", systemImage: "square.and.arrow.up")
                    }
                }
            }
            if showData {
                SettingsGroup("Overview") {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                        windowStatCard("Last minute", summary.lastMinute)
                        windowStatCard("Last 10 min", summary.last10Minutes)
                        windowStatCard("Last hour", summary.lastHour)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Busiest minute").font(.caption).foregroundStyle(Theme.muted)
                            Text("\(summary.peakPerMinute)").font(.title2.weight(.bold)).foregroundStyle(Theme.text).monospacedDigit()
                            Text("requests").font(.caption2).foregroundStyle(Theme.muted)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.bg3.opacity(0.6)))
                    }
                    .padding(.vertical, 4)
                }

                if !summary.byOrigin.isEmpty {
                    countSection("By caller (last hour)", rows: summary.byOrigin)
                }
                if !summary.byEndpoint.isEmpty {
                    countSection("By request (last hour)", rows: summary.byEndpoint)
                }
                if !summary.repeated.isEmpty {
                    countSection("Repeated 3+ times (last hour)", rows: summary.repeated)
                }

                SettingsGroup("Recent requests (\(entries.count))") {
                    if entries.isEmpty {
                        SettingsNote("No requests recorded yet.")
                    } else {
                        ForEach(entries) { e in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(e.time).font(.caption2.monospacedDigit()).foregroundStyle(Theme.muted)
                                    Text(e.headline).font(.caption.weight(.medium))
                                        .foregroundStyle(e.isProblem ? Theme.danger : Theme.text)
                                        .lineLimit(2)
                                }
                                Text(e.meta).font(.caption2).foregroundStyle(Theme.muted)
                                if let err = e.error, !err.isEmpty {
                                    Text(err).font(.caption2).foregroundStyle(Theme.danger)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
        }
        .settingsPage("YouTube request log")
        .toolbar {
            if showData {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                        if let url = exportURL {
                            ShareLink(item: url, preview: SharePreview("YTP YouTube request log", image: Image(systemName: "doc.text"))) {
                                Label("Export .log", systemImage: "square.and.arrow.up")
                            }
                        }
                        Button(role: .destructive) {
                            AppEnvironment.shared.youtube.requestLog.clear()
                            reload()
                        } label: { Label("Clear", systemImage: "trash") }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
        }
        .onAppear { reload() }
    }

    private func windowStatCard(_ title: String, _ w: YouTubeRequestLog.Stats) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(Theme.muted)
            Text("\(w.requests)").font(.title2.weight(.bold)).foregroundStyle(Theme.text).monospacedDigit()
            if w.requests > 0 {
                Text("avg \(w.avgMs) ms · max \(String(format: "%.1f", Double(w.maxMs) / 1000)) s")
                    .font(.caption2).foregroundStyle(Theme.muted)
            }
            if w.cached > 0 {
                Text("\(w.cached) cached").font(.caption2).foregroundStyle(Theme.muted)
            }
            let issues = [
                w.timedOut > 0 ? "\(w.timedOut) timed out" : nil,
                w.rateLimited > 0 ? "\(w.rateLimited) rate-limited" : nil,
                w.failed > 0 ? "\(w.failed) failed" : nil,
            ].compactMap { $0 }
            if !issues.isEmpty {
                Text(issues.joined(separator: " · "))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Theme.danger)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.bg3.opacity(0.6)))
    }

    private func countSection(_ title: String, rows: [YouTubeRequestLog.CountRow]) -> some View {
        SettingsGroup(title) {
            ForEach(rows) { row in
                HStack(spacing: 8) {
                    Text(row.key).font(.caption).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text("\(row.count)").font(.caption.weight(.semibold)).foregroundStyle(Theme.accent).monospacedDigit()
                }
            }
        }
    }

    private func reload() {
        let log = AppEnvironment.shared.youtube.requestLog
        summary = log.summary()
        var seen: [String: Int] = [:]
        entries = log.recent(100).reversed().map { e in
            let status = e.status.map { " \($0)" } ?? ""
            let key = "\(e.ts)|\(e.kind)|\(e.endpoint)|\(e.detail)|\(e.attempt)"
            let n = seen[key, default: 0]
            seen[key] = n + 1
            let time = Date(timeIntervalSince1970: TimeInterval(e.ts)).formatted(date: .omitted, time: .standard)
            let headline = "\(e.kind)/\(e.endpoint)" + (e.detail.isEmpty ? "" : " \(e.detail)")
            var meta = "\(e.outcome)\(status) · \(e.ms) ms"
            if e.attempt > 1 { meta += " · try \(e.attempt)" }
            if !e.origin.isEmpty { meta += " · \(e.origin)" }
            let okOutcomes: Set<String> = ["ok", "hit", "stale", "waited"]
            return Line(id: "\(key)|\(n)", time: time, headline: headline, meta: meta, error: e.error,
                        isProblem: !okOutcomes.contains(e.outcome))
        }
        exportURL = writeExport(log.formattedLogText())
    }

    private func writeExport(_ text: String) -> URL? {
        let stamp = Int(Date().timeIntervalSince1970)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("youtube-\(stamp).log")
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}

#endif
