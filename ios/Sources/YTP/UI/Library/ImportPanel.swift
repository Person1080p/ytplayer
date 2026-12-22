#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// "Import liked tracks" (spec-ui 4.3) as an inset-grouped Form: one row per source, then paste, then running jobs.
struct ImportPanel: View {
    var jobs: [ImportJob] = []
    let onStarted: () -> Void
    @Environment(AppModel.self) private var model

    @State private var text = ""
    @State private var file: DocumentPicker.PickedFile?
    @State private var picking = false
    @State private var deezerId = ""
    @State private var deezerToken = ""
    @State private var confirmSyncTarget: ScrobbleTargetStatus?
    @State private var scrobbleTargets: [ScrobbleTargetStatus] = []
    @State private var busy = false
    @State private var showInfo = false

    private var hub: ScrobbleHub { AppEnvironment.shared.data.scrobble }
    private var yt: Bool { model.youtubeOn }
    private var hasInput: Bool { file != nil || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        Form {
            Section {
                if yt { ytRow }
                scrobbleServiceRows
                if model.prefs.deezer { deezerRows }
            } header: {
                Text("Services")
            } footer: {
                Text(yt ? "Songs are matched to YouTube Music, or to your libraries when they play."
                        : "YouTube is off, so songs are matched to your libraries when they play.")
            }
            Section {
                linkRow("doc.text", "Import a file", "CSV, JSON, M3U, plist, zip backup") { picking = true }
                linkRow("music.note.list", "Spotify playlist CSV", "Exportify or Chosic export") { picking = true }
                HStack(spacing: 12) {
                    if let exportifyURL = URL(string: "https://exportify.net") {
                        Link(destination: exportifyURL) {
                            Label("Exportify", systemImage: "arrow.up.right.square")
                                .font(.ytp(13, .medium))
                        }
                        .buttonStyle(.borderless)
                    }
                    if let chosicURL = URL(string: "https://www.chosic.com/spotify-playlist-exporter/") {
                        Link(destination: chosicURL) {
                            Label("Chosic exporter", systemImage: "arrow.up.right.square")
                                .font(.ytp(13, .medium))
                        }
                        .buttonStyle(.borderless)
                    }
                }
                if let file {
                    HStack {
                        Label("\(file.name) · \(max(1, file.size / 1024)) KB", systemImage: "paperclip").font(.ytp(14)).lineLimit(1)
                        Spacer()
                        Button { self.file = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted) }
                            .buttonStyle(.plain).accessibilityLabel("Clear file")
                    }
                } else {
                    TextField("Or paste “Artist - Title” lines", text: $text, axis: .vertical).lineLimit(3...8)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Button("Import") { importInput(lazy: true) }.disabled(!hasInput || busy)
                    .accessibilityHint("Adds the songs right away; each is found on YouTube the first time it plays")
                if yt {
                    Button("Complete import") { importInput(lazy: false) }.disabled(!hasInput || busy)
                        .accessibilityHint("Looks up every song on YouTube now (at the matching speed), so unmatched ones show straight away")
                }
            } header: {
                Text("Files and lists")
            } footer: {
                if yt {
                    Text("For a Spotify playlist, export it as CSV from [Exportify](https://exportify.net) or [Chosic's playlist exporter](https://www.chosic.com/spotify-playlist-exporter/). Import adds songs now and matches each on first play. Complete import looks them all up now.")
                } else {
                    Text("For a Spotify playlist, export it as CSV from [Exportify](https://exportify.net) or [Chosic's playlist exporter](https://www.chosic.com/spotify-playlist-exporter/). Songs are added right away.")
                }
            }
            if yt {
                Section {
                    Picker("Matching speed", selection: Binding(get: { model.prefs.importPace }, set: { v in model.updatePrefs { $0.importPace = v } })) {
                        Text("Original").tag(Prefs.ImportPace.original)
                        Text("Normal").tag(Prefs.ImportPace.normal)
                        Text("Slow").tag(Prefs.ImportPace.slow)
                        Text("Very slow").tag(Prefs.ImportPace.verySlow)
                    }.pickerStyle(.menu)
                } footer: {
                    Text(paceDetail + " Slower means fewer refusals from YouTube.")
                }
            }
            if !jobs.isEmpty {
                Section("Running") {
                    ForEach(jobs) { JobCard(job: $0).listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12)) }
                }
            }
        }
        .tint(Theme.accent)
        .foregroundStyle(Theme.text)
        .sheetListBackground()
        .scrollDismissesKeyboard(.interactively)
        .fileImporter(isPresented: $picking, allowedContentTypes: DocumentPicker.importTypes) { result in
            if case .success(let url) = result {
                do { file = try DocumentPicker.read(url) } catch { model.showError(error) }
            }
        }
        .confirmationDialog(
            confirmSyncTarget.map { "Two-way sync with \($0.name)" } ?? "Two-way sync",
            isPresented: Binding(get: { confirmSyncTarget != nil }, set: { if !$0 { confirmSyncTarget = nil } }),
            titleVisibility: .visible
        ) {
            if let t = confirmSyncTarget {
                Button("Sync both ways") {
                    confirmSyncTarget = nil
                    start("\(t.name) sync") { try await $0.syncScrobbleLoves(targetId: t.id) }
                }
            }
            Button("Cancel", role: .cancel) { confirmSyncTarget = nil }
        } message: {
            let name = confirmSyncTarget?.name ?? "this service"
            Text("Two-way sync: every library song not yet loved on \(name) gets loved, and loved tracks not in the library are added.\n\nAfter this first sync, removing a song on one side removes it on the other.")
        }
        .onAppear {
            if deezerId.isEmpty { deezerId = model.status.deezerUserId ?? "" }
            scrobbleTargets = hub.status()
        }
        .onChange(of: model.scrobbleTick) { _, _ in scrobbleTargets = hub.status() }
    }

    private var paceDetail: String {
        switch model.prefs.importPace {
        case .original: return "Original: no spacing, no retries (fastest; refused songs are marked to retry)."
        case .normal: return "Normal: about 4 s per song (~3 h for 2,700)."
        case .slow: return "Slow: about 8 s per song (~6 h for 2,700)."
        case .verySlow: return "Very slow: about 16 s per song (~12 h for 2,700)."
        }
    }

    /// Icon + title + one-line subtitle + trailing content; the whole row is aligned the same everywhere.
    private func sourceRow<T: View>(_ symbol: String, _ title: String, _ subtitle: String, @ViewBuilder trailing: () -> T) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 32, height: 32).background(RoundedRectangle(cornerRadius: 8).fill(Theme.accent))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.ytp(15, .medium)).foregroundStyle(Theme.text).lineLimit(1)
                Text(subtitle).font(.ytp(13)).foregroundStyle(Theme.muted).lineLimit(1)
            }
            Spacer(minLength: 8)
            trailing()
        }
    }

    private func linkRow(_ symbol: String, _ title: String, _ subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            sourceRow(symbol, title, subtitle) { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.muted) }
        }.buttonStyle(.plain)
    }

    private var ytRow: some View {
        let signedIn = model.status.ytmusic.authenticated
        return sourceRow("play.rectangle.fill", "YouTube Music likes", signedIn ? "Signed in" : "Sign in in Settings") {
            Button("Import") { start("YouTube Music import") { try await $0.importYouTubeMusic() } }
                .buttonStyle(.pill(.primary, small: true)).disabled(!signedIn || busy)
        }
    }

    @ViewBuilder private var scrobbleServiceRows: some View {
        ForEach(scrobbleTargets) { t in
            let sub = t.connected
                ? (t.username.flatMap { $0.isEmpty ? nil : "Connected as \($0)" } ?? "Connected")
                : "Connect \(t.name) in Settings → Scrobbling"
            sourceRow(scrobbleIcon(t.id), t.name, sub) {
                Menu("Import") {
                    Button("Import loved tracks") { start("\(t.name) loved tracks") { try await $0.importScrobbleLoves(targetId: t.id) } }
                    Button("Import top tracks") { start("\(t.name) top tracks") { try await $0.importScrobbleTracks(targetId: t.id, recent: false) } }
                    Button("Import recent listens") { start("\(t.name) recent listens") { try await $0.importScrobbleTracks(targetId: t.id, recent: true) } }
                    Divider()
                    Button("Sync loves both ways…") { confirmSyncTarget = t }
                }.buttonStyle(.pill(.primary, small: true)).disabled(!t.connected || busy)
            }
            if t.connected {
                Picker("\(t.name) daily sync", selection: Binding(
                    get: { t.syncMode },
                    set: { v in hub.setSyncMode(t.id, v); scrobbleTargets = hub.status() }
                )) {
                    Text("Don't sync").tag(Prefs.LastfmSync.off)
                    Text("Add new loves").tag(Prefs.LastfmSync.pull)
                    Text("Two-way").tag(Prefs.LastfmSync.both)
                }.pickerStyle(.menu)
            }
        }
    }

    private func scrobbleIcon(_ id: String) -> String {
        switch id {
        case ScrobbleTargetID.listenbrainz: return "waveform"
        case ScrobbleTargetID.librefm: return "dot.radiowaves.right"
        case ScrobbleTargetID.custom: return "server.rack"
        default: return "heart.fill"
        }
    }

    @ViewBuilder private var deezerRows: some View {
        let id = deezerId.trimmingCharacters(in: .whitespaces), tok = deezerToken.trimmingCharacters(in: .whitespaces)
        sourceRow("waveform", "Deezer", "Public profile ID or URL") {
            Button("Import") { start("Deezer import") { try await $0.importDeezer(userId: id, accessToken: tok.isEmpty ? nil : tok) } }
                .buttonStyle(.pill(.primary, small: true)).disabled(id.isEmpty || busy)
        }
        TextField("e.g. 123456789", text: $deezerId).textInputAutocapitalization(.never).autocorrectionDisabled()
        TextField("Access token (optional)", text: $deezerToken).textInputAutocapitalization(.never).autocorrectionDisabled()
    }

    private func importInput(lazy: Bool) {
        let label = (file?.name ?? "Pasted list") + (lazy ? "" : " (complete)")
        let f = file, t = text
        start(label + " import", clear: true) { svc in
            if let f { return try await svc.importFile(f.data, name: f.name, provider: ImportProvider.file, lazy: lazy) }
            return try await svc.importText(t, provider: ImportProvider.file, lazy: lazy)
        }
    }

    private func start(_ label: String, clear: Bool = false, _ job: @escaping @Sendable (any ImportService) async throws -> Int) {
        busy = true
        Task {
            do {
                _ = try await job(AppEnvironment.shared.data.imports)
                model.showToast("\(label) started")
                if clear { file = nil; text = "" }
                onStarted()
            } catch { model.showError(error) }
            busy = false
        }
    }
}
#endif
