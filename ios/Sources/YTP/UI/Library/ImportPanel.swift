#if os(iOS)
import SwiftUI
import YTPCore

/// "Import liked tracks" (spec-ui 4.3).
struct ImportPanel: View {
    let onStarted: () -> Void
    @Environment(AppModel.self) private var model

    @State private var text = ""
    @State private var file: DocumentPicker.PickedFile?
    @State private var picking = false
    @State private var deezerId = ""
    @State private var deezerToken = ""
    @State private var confirmSync = false
    @State private var busy = false

    private var yt: Bool { model.youtubeOn }
    private var hasInput: Bool { file != nil || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        Panel("Import liked tracks") {
            MutedText(yt ? "Tracks from other services are matched to YouTube Music automatically. Copies in your libraries (Plex, Jellyfin, music folder) are used for playback when available."
                         : "YouTube is off, so imported songs are matched to your libraries (Plex, Jellyfin, music folder) when they play.", size: 14)
            if yt { paceRow }
            if yt { ytRow }
            lastfmRow
            if model.prefs.deezer { deezerRow }
            fileRow
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: DocumentPicker.importTypes) { result in
            if case .success(let url) = result {
                do { file = try DocumentPicker.read(url) } catch { model.showError(error) }
            }
        }
        .confirmationDialog("Two-way sync", isPresented: $confirmSync, titleVisibility: .visible) {
            Button("Sync both ways") { start("Last.fm sync") { try await $0.syncLastfmLoves() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Two-way sync: every library song not yet loved on Last.fm gets loved, and loved tracks not in the library are added.\n\nAfter this first sync, removing a song on one side removes it on the other.")
        }
        .onAppear { if deezerId.isEmpty { deezerId = model.status.deezerUserId ?? "" } }
    }

    private func divider() -> some View { Divider().overlay(Theme.line) }

    private var paceRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            divider()
            MutedText("Matching speed — slower means fewer refusals from YouTube (it pauses and retries when they happen)", size: 13)
            Picker("Matching speed", selection: Binding(get: { model.prefs.importPace }, set: { v in model.updatePrefs { $0.importPace = v } })) {
                Text("Original · no spacing, no retries (fastest; refused songs are marked to retry)").tag(Prefs.ImportPace.original)
                Text("Normal · about 4 s per song (~3 h for 2,700)").tag(Prefs.ImportPace.normal)
                Text("Slow · about 8 s per song (~6 h for 2,700)").tag(Prefs.ImportPace.slow)
                Text("Very slow · about 16 s per song (~12 h for 2,700)").tag(Prefs.ImportPace.verySlow)
            }
            .pickerStyle(.menu).tint(Theme.accent).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var ytRow: some View {
        let signedIn = model.status.ytmusic.authenticated
        return VStack(alignment: .leading, spacing: 6) {
            divider()
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("YouTube Music").font(.ytp(15, .semibold)).foregroundStyle(Theme.text)
                    MutedText(signedIn ? "Signed in" : "Sign in in Settings")
                }
                Spacer()
                Button("Import") { start("YouTube Music import") { try await $0.importYouTubeMusic() } }
                    .buttonStyle(.pill(.primary, small: true)).disabled(!signedIn || busy)
            }
        }
    }

    private var lastfmRow: some View {
        let info = model.status.lastfm
        return VStack(alignment: .leading, spacing: 8) {
            divider()
            Text("Last.fm loved tracks").font(.ytp(15, .semibold)).foregroundStyle(Theme.text)
            MutedText(info.connected ? "Connected as \(info.username ?? "")" : "Connect Last.fm in Settings first")
            FlowRow {
                Button("Import") { start("Last.fm import") { try await $0.importLastfmLoves() } }
                    .buttonStyle(.pill(small: true)).disabled(!info.connected || busy)
                    .accessibilityHint("Add loved tracks to the library (one way)")
                Button("Sync both ways") { confirmSync = true }.buttonStyle(.pill(.primary, small: true)).disabled(!info.connected || busy)
            }
            if info.connected {
                HStack {
                    Text("Every day").font(.ytp(14)).foregroundStyle(Theme.muted)
                    Picker("Every day", selection: Binding(get: { model.prefs.lastfmSync }, set: { v in model.updatePrefs { $0.lastfmSync = v } })) {
                        Text("Don't sync").tag(Prefs.LastfmSync.off)
                        Text("Add new loves to the library (un-loves removed)").tag(Prefs.LastfmSync.pull)
                        Text("Two-way: library ↔ loved tracks").tag(Prefs.LastfmSync.both)
                    }.pickerStyle(.menu).tint(Theme.accent)
                }
            }
        }
    }

    private var deezerRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            divider()
            Text("Deezer").font(.ytp(15, .semibold)).foregroundStyle(Theme.text)
            MutedText("Profile ID or URL (profile must be public, or supply an access token)")
            TextField("e.g. 123456789", text: $deezerId).ytpField().textInputAutocapitalization(.never).autocorrectionDisabled()
            TextField("access token (optional)", text: $deezerToken).ytpField().textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Import") {
                let id = deezerId.trimmingCharacters(in: .whitespaces), tok = deezerToken.trimmingCharacters(in: .whitespaces)
                start("Deezer import") { try await $0.importDeezer(userId: id, accessToken: tok.isEmpty ? nil : tok) }
            }.buttonStyle(.pill(.primary, small: true)).disabled(deezerId.trimmingCharacters(in: .whitespaces).isEmpty || busy)
        }
    }

    private var fileRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            divider()
            Text("Other files / paste").font(.ytp(15, .semibold)).foregroundStyle(Theme.text)
            MutedText("CSV (Exportify, TuneMyMusic, Soundiiz…), JSON, M3U/M3U8, plist, zip backups, YouTube links — or paste “Artist - Title” lines. For a Spotify playlist, export it as CSV from Exportify or Chosic's playlist exporter.")
            if let file {
                HStack {
                    Text("\(file.name) · \(max(1, file.size / 1024)) KB").font(.ytp(14)).foregroundStyle(Theme.text).lineLimit(1)
                    Spacer()
                    IconButton(symbol: "xmark", label: "Clear file", size: 13, tint: Theme.muted) { self.file = nil }
                }.ytpField()
            } else {
                TextField("Daft Punk - Get Lucky", text: $text, axis: .vertical).lineLimit(4...8).ytpField()
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            FlowRow {
                Button("Choose file…") { picking = true }.buttonStyle(.pill(small: true))
                Button("Import") { importInput(lazy: true) }.buttonStyle(.pill(.primary, small: true)).disabled(!hasInput || busy)
                    .accessibilityHint("Adds the songs right away; each is found on YouTube the first time it plays")
                if yt {
                    Button("Complete import") { importInput(lazy: false) }.buttonStyle(.pill(small: true)).disabled(!hasInput || busy)
                        .accessibilityHint("Looks up every song on YouTube now (at the matching speed above), so unmatched ones show straight away")
                }
            }
            if yt { MutedText("Import adds the songs straight away, and each is matched on YouTube the first time it plays. Complete import looks every song up now instead.", size: 12) }
        }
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
