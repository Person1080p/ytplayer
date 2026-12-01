#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import YTPCore

// MARK: - Music folder (4.8.5)

struct FolderPanel: View {
    @Environment(AppModel.self) private var model
    @State private var confirmRemove = false
    @State private var error: String?

    var body: some View {
        let f = model.status.folder
        let dot: StatusDot.Kind = f.error != nil || f.state == .permission || f.state == .repick ? .warn : f.state == .ready ? .ok : .off
        Panel("Music folder", dot: dot) {
            MutedText("A folder of music on this iPhone or in iCloud Drive: the app reads the files in it and all its subfolders (tags, length, cover art) and keeps the list here. Songs that match play straight from the files. Or use the app's own folder: in Files, open On My iPhone, YTP Music, Music, and drop songs there.")
            if f.state != .none, let name = f.name {
                let detail = f.scanning ? " · scanning… \(f.scanned) file\(f.scanned == 1 ? "" : "s") looked at so far"
                    : " · \(f.tracks) track\(f.tracks == 1 ? "" : "s")" + (f.lastScanAt.map { " · last scanned \(Format.ago($0, now: Int(Date().timeIntervalSince1970), shortDays: true))" } ?? "")
                (Text(name).bold() + Text(detail)).font(.ytp(13)).foregroundStyle(Theme.text)
            }
            if let e = f.error ?? error { ErrorLine(e) }
            let app = AppEnvironment.shared.folder.appFolderMode()
            if app.active {
                SwitchRow(label: "Also use the saved YouTube songs (the Cache folder) as local music", isOn: Binding(
                    get: { app.includeCache },
                    set: { v in useAppFolder(includeCache: v) }))
            }
            FlowRow {
                if f.state == .none || !app.active {
                    Button("Use the app's folder") { useAppFolder(includeCache: false) }.buttonStyle(.pill(small: true))
                }
                switch f.state {
                case .none: Button("Choose folder…") { pickFolder() }.buttonStyle(.pill(.primary))
                case .repick: Button("Pick folder again…") { pickFolder() }.buttonStyle(.pill(.primary))
                case .permission: Button("Allow access") { pickFolder() }.buttonStyle(.pill(.primary))
                case .ready: Button("Choose another folder…") { pickFolder() }.buttonStyle(.pill())
                }
                if f.state == .ready {
                    Button("Rescan now") { Task { await AppEnvironment.shared.folder.rescan() } }.buttonStyle(.pill(small: true)).disabled(f.scanning)
                }
                if f.state != .none { Button("Remove") { confirmRemove = true }.buttonStyle(.pill(small: true)) }
            }
        }
        .confirmationDialog("Stop using this folder on this device? Its song list and your picks here are removed (the files stay).",
                            isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                Task {
                    await AppEnvironment.shared.folder.remove()
                    model.showToast("Music folder removed")
                    await model.refreshStatus()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func pickFolder() {
        FolderPickerPresenter.shared.present { result in
            switch result {
            case .success(let url):
                Task {
                    do {
                        try await AppEnvironment.shared.folder.pick(folder: url)
                        error = nil
                    } catch {
                        report(error)
                    }
                    await model.refreshStatus()
                }
            case .failure(let e):
                if e is CancellationError { return }
                report(e)
            }
        }
    }

    private func useAppFolder(includeCache: Bool) {
        Task {
            do {
                try await AppEnvironment.shared.folder.useAppFolder(includeCache: includeCache)
                error = nil
            } catch {
                report(error)
            }
            await model.refreshStatus()
        }
    }

    private func report(_ e: Error) {
        let message = LoadFailure.from(e)?.message ?? e.localizedDescription
        error = message
        model.showToast("Couldn't use that folder: \(message)")
    }
}


// MARK: - Playback (4.8.10)

struct PlaybackPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    private static let hours: [(Int, String)] = [(0, "Off"), (1, "1 hour"), (3, "3 hours"), (6, "6 hours"), (12, "12 hours"),
                                                 (24, "1 day"), (72, "3 days"), (168, "1 week"), (720, "30 days"), (-1, "Forever")]

    var body: some View {
        let prefs = model.prefs
        Panel("Playback") {
            SwitchRow(label: "Scrobble to Last.fm", isOn: Binding(get: { prefs.scrobble }, set: { v in model.updatePrefs { $0.scrobble = v } }))
            if model.youtubeOn {
                SwitchRow(label: "Add played tracks to my YouTube watch history (improves YouTube Music recommendations)",
                          isOn: Binding(get: { prefs.reportYoutube }, set: { v in model.updatePrefs { $0.reportYoutube = v } }))
            }
            SwitchRow(label: "♥ also loves / un-loves the song on Last.fm",
                      isOn: Binding(get: { prefs.loveOnLastfm }, set: { v in model.updatePrefs { $0.loveOnLastfm = v } }))
            labeled("Daily Last.fm loves sync") {
                Picker("Daily Last.fm loves sync", selection: Binding(get: { prefs.lastfmSync }, set: { v in model.updatePrefs { $0.lastfmSync = v } })) {
                    Text("Off").tag(Prefs.LastfmSync.off)
                    Text("Loved tracks → library").tag(Prefs.LastfmSync.pull)
                    Text("Two-way: library ↔ loved tracks").tag(Prefs.LastfmSync.both)
                }
            }
            cache(prefs)
            quality
            crossfade
        }
    }

    private func labeled<C: View>(_ title: String, @ViewBuilder _ picker: () -> C) -> some View {
        HStack {
            Text(title).font(.ytp(15)).foregroundStyle(Theme.text)
            Spacer(minLength: 8)
            picker().pickerStyle(.menu).tint(Theme.accent)
        }
    }

    @ViewBuilder private func cache(_ prefs: Prefs) -> some View {
        let stats = model.status.audioCache
        labeled("Keep copies of YouTube plays") {
            Picker("Keep copies of YouTube plays", selection: Binding(get: { prefs.audioCacheHours }, set: { v in model.updatePrefs { $0.audioCacheHours = v } })) {
                ForEach(Self.hours, id: \.0) { Text($0.1).tag($0.0) }
            }
        }
        MutedText("Once a song from YouTube has fully loaded at high quality, the app saves a tagged copy on this iPhone and plays that copy instead, shown as “Cached”. \(stats.files) saved now (\(Format.bytes(stats.bytes)))."
                  + (prefs.audioCacheHours == -1 ? " Copies are never deleted automatically, so the cache can grow; clear it below when you need the space." : ""), size: 12)
        Button("Clear cache") {
            Task {
                await AppEnvironment.shared.audioCache.clear()
                model.showToast("Cache cleared")
                await model.refreshStatus()
            }
        }.buttonStyle(.pill(small: true)).disabled(stats.files == 0)
    }

    @ViewBuilder private var quality: some View {
        let d = model.status.device
        labeled("Audio quality · this device only") {
            Picker("Audio quality", selection: Binding(get: { d.quality }, set: { v in model.updateDevice { $0.quality = v } })) {
                Text("Automatic · adjusts to your connection").tag(QualityPref.auto)
                Text("High · original quality (YouTube ~130 kbps, Plex file as-is)").tag(QualityPref.high)
                Text("Normal · about 96 kbps (YouTube ~66 kbps)").tag(QualityPref.normal)
                Text("Low · about 50–64 kbps, for very slow connections").tag(QualityPref.low)
            }
        }
        MutedText(qualityText(d), size: 12)
    }

    private func qualityText(_ d: DevicePrefs) -> String {
        let snap = player.snapshot
        var s = ""
        if let k = snap.netKbps {
            s += "Measured connection: about \(k >= 1000 ? String(format: "%.1f Mbps", Double(k) / 1000) : "\(k) kbps"). "
        } else { s += "The connection is measured as songs load. " }
        if d.quality == .auto {
            // iOS keeps the playing song as it is (as the web does on iPhone); the next songs get the lower quality.
            if let b = snap.qualityBudget { s += "New songs are limited to about \(b) kbps. A stall mid-song lowers it straight away for the songs that follow." }
            else { s += "Streaming at full quality. A stall mid-song lowers it straight away for the songs that follow." }
        }
        return s
    }

    @ViewBuilder private var crossfade: some View {
        let d = model.status.device
        VStack(alignment: .leading, spacing: 4) {
            Text("Crossfade between songs: " + (d.crossfadeSeconds == 0 ? "off" : "\(d.crossfadeSeconds) s") + " · this device only")
                .font(.ytp(15)).foregroundStyle(Theme.text)
            Slider(value: Binding(get: { Double(d.crossfadeSeconds) }, set: { v in model.updateDevice { $0.crossfadeSeconds = Int(v.rounded()) } }),
                   in: 0...12, step: 1).tint(Theme.accent)
            MutedText("The next song in the queue is loaded once the current one has finished downloading, so songs change without a pause, and the last \(max(d.crossfadeSeconds, 1)) s of each song fade into the next.", size: 12)
        }
    }
}
#endif
