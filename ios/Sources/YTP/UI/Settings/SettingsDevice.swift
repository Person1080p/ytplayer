#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import YTPCore
import YTPData

// MARK: - Music folder (4.8.5)

struct FolderPage: View {
    @Environment(AppModel.self) private var model
    @State private var confirmRemove = false
    @State private var error: String?

    var body: some View {
        let f = model.status.folder
        let app = AppEnvironment.shared.folder.appFolderMode()
        List {
            SettingsGroup("Folder", footer: f.state == .none ? "Pick a folder, or use the app's own folder." : nil,
                          info: "A folder of music on this iPhone or in iCloud Drive: the app reads the files in it and all its subfolders (tags, length, cover art) and keeps the list here. Songs that match play straight from the files. Or use the app's own folder: in Files, open On My iPhone, YTP Music, Music, and drop songs there.") {
                if f.state != .none, let name = f.name {
                    LabeledContent("Folder", value: name)
                    SettingsNote(f.scanning ? "Scanning… \(f.scanned) file\(f.scanned == 1 ? "" : "s") looked at so far"
                                 : "\(f.tracks) track\(f.tracks == 1 ? "" : "s")" + (f.lastScanAt.map { " · last scanned \(Format.ago($0, now: Int(Date().timeIntervalSince1970), shortDays: true))" } ?? ""))
                }
                if let e = f.error ?? error { SettingsNote(e, .danger) }
                if app.active {
                    Toggle("Include saved YouTube songs (Cache folder)", isOn: Binding(
                        get: { app.includeCache },
                        set: { v in useAppFolder(includeCache: v) }))
                        .tint(Theme.accent)
                }
            }
            SettingsGroup {
                switch f.state {
                case .none: Button("Choose folder…") { pickFolder() }
                case .repick: Button("Pick folder again…") { pickFolder() }
                case .permission: Button("Allow access") { pickFolder() }
                case .ready: Button("Choose another folder…") { pickFolder() }
                }
                if f.state == .none || !app.active {
                    Button("Use the app's folder") { useAppFolder(includeCache: false) }
                }
                if f.state == .ready {
                    Button("Rescan now") { Task { await AppEnvironment.shared.folder.rescan() } }.disabled(f.scanning)
                }
            }
            if f.state != .none {
                Section {
                    Button("Remove folder", role: .destructive) { confirmRemove = true }
                }
                .listRowBackground(Theme.bg2)
            }
        }
        .settingsPage("Music folder")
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

// MARK: - Playback & quality (4.8.10)

struct PlaybackPage: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        let prefs = model.prefs
        let d = model.status.device
        List {
            SettingsGroup("Listening", footer: "Per-service toggles for loves, daily sync, playlists, and recommendations are in Settings → Scrobbling.") {
                Toggle("Scrobble", isOn: Binding(get: { prefs.scrobble }, set: { v in model.updatePrefs { $0.scrobble = v } }))
                if model.youtubeOn {
                    Toggle("Add plays to YouTube history", isOn: Binding(get: { prefs.reportYoutube }, set: { v in model.updatePrefs { $0.reportYoutube = v } }))
                }
                SettingsNavRow(icon: "dot.radiowaves.left.and.right", tint: Color(hex: 0xd51007), title: "Scrobbling services",
                               value: ScrobblingPage.summary(model), page: .scrobbling)
            }
            .tint(Theme.accent)
            SettingsGroup("Audio · this device", footer: qualityText(d),
                          info: "Automatic adjusts to your connection. High is the original quality (YouTube ~130 kbps, Plex file as-is). Normal is about 96 kbps (YouTube ~66 kbps). Low is about 48–64 kbps, for very slow connections.") {
                Picker("Wi-Fi quality", selection: Binding(
                    get: { d.wifiQuality },
                    set: { v in model.updateDevice { $0.wifiQuality = v; $0.quality = v } }
                )) {
                    Text("Automatic").tag(QualityPref.auto)
                    Text("High").tag(QualityPref.high)
                    Text("Normal").tag(QualityPref.normal)
                    Text("Low").tag(QualityPref.low)
                }
                Picker("Cellular quality", selection: Binding(
                    get: { d.cellularQuality },
                    set: { v in model.updateDevice { $0.cellularQuality = v } }
                )) {
                    Text("Automatic").tag(QualityPref.auto)
                    Text("High").tag(QualityPref.high)
                    Text("Normal").tag(QualityPref.normal)
                    Text("Low").tag(QualityPref.low)
                }
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("Crossfade", value: d.crossfadeSeconds == 0 ? "Off" : "\(d.crossfadeSeconds) s")
                    Slider(value: Binding(get: { Double(d.crossfadeSeconds) }, set: { v in model.updateDevice { $0.crossfadeSeconds = Int(v.rounded()) } }),
                           in: 0...12, step: 1).tint(Theme.accent)
                }
                Button {
                    model.openAudioEffects()
                } label: {
                    HStack {
                        Label("Equalizer, speed & loudness", systemImage: "slider.vertical.3")
                            .foregroundStyle(Theme.text)
                        Spacer()
                        Text(d.eqEnabled ? d.eqPreset.displayName : String(format: "%.2g×", d.playbackSpeed))
                            .font(.subheadline).foregroundStyle(Theme.muted)
                    }
                }
                Button {
                    model.openSleepTimer()
                } label: {
                    HStack {
                        Label("Sleep timer", systemImage: "moon.zzz")
                            .foregroundStyle(Theme.text)
                        Spacer()
                        Text(player.sleepTimer.remainingText ?? "Off")
                            .font(.subheadline).foregroundStyle(Theme.muted)
                    }
                }
            }
            LyricsSettingsSection()
        }
        .settingsPage("Playback & quality")
    }

    private func qualityText(_ d: DevicePrefs) -> String {
        let snap = player.snapshot
        var s = ""
        if let k = snap.netKbps {
            s += "Connection: about \(k >= 1000 ? String(format: "%.1f Mbps", Double(k) / 1000) : "\(k) kbps"). "
        } else { s += "The connection is measured as songs load. " }
        if d.wifiQuality == .auto || d.cellularQuality == .auto {
            // iOS keeps the playing song as it is (as the web does on iPhone); the next songs get the lower quality.
            if let b = snap.qualityBudget { s += "New songs are limited to about \(b) kbps." }
            else { s += "Streaming at full quality." }
        }
        return s
    }
}

/// Lyrics (device prefs, `UserDefaults`): the Now Playing button and synced vs plain.
private struct LyricsSettingsSection: View {
    @AppStorage(LyricsPrefs.showButtonKey) private var showButton = true
    @AppStorage(LyricsPrefs.preferSyncedKey) private var preferSynced = true

    var body: some View {
        SettingsGroup("Lyrics", footer: "Lyrics come from LRCLIB, then YouTube Music. They are fetched only when the lyrics view is open.") {
            Toggle("Show lyrics button", isOn: $showButton)
            Toggle("Prefer synced lyrics", isOn: $preferSynced)
        }
        .tint(Theme.accent)
    }
}

// MARK: - Offline songs (cache retention, server downloads, uploads)

struct OfflineSongsPage: View {
    @Environment(AppModel.self) private var model
    @State private var status = SyncStatus()
    @State private var progress: CacheDownloadProgress?
    @State private var download = false
    @State private var upload = false
    @State private var capMB = 2000
    @State private var loaded = false
    @State private var confirmClear = false
    @State private var confirmRemove = false

    private static let hours: [(Int, String)] = [(0, "Off"), (1, "1 hour"), (3, "3 hours"), (6, "6 hours"), (12, "12 hours"),
                                                 (24, "1 day"), (72, "3 days"), (168, "1 week"), (720, "30 days"), (-1, "Forever")]

    private var env: AppEnvironment { AppEnvironment.shared }
    private var kv: any KeyValueStore { env.store.settings }

    var body: some View {
        let prefs = model.prefs
        let stats = model.status.audioCache
        List {
            SettingsDownloadsSection()
            SettingsGroup("YouTube copies",
                          footer: "\(stats.files) saved (\(Format.bytes(stats.bytes)))" + (prefs.audioCacheHours == -1 ? " · never deleted automatically" : ""),
                          info: "Once a song from YouTube has fully loaded at high quality, the app saves a tagged copy on this iPhone and plays that copy instead, shown as “Cached”. With Forever the cache can grow; clear it when you need the space.") {
                Picker("Keep copies", selection: Binding(get: { prefs.audioCacheHours }, set: { v in model.updatePrefs { $0.audioCacheHours = v } })) {
                    ForEach(Self.hours, id: \.0) { Text($0.1).tag($0.0) }
                }
            }
            SettingsGroup("From your server",
                          footer: status.cache.pinnedFiles > 0 ? "Downloaded: \(status.cache.pinnedFiles) song\(status.cache.pinnedFiles == 1 ? "" : "s"), \(Format.bytes(status.cache.pinnedBytes))" : nil,
                          info: "Wi-Fi only. Downloads the songs your server has cached so they play offline, up to the size limit. Uploads send songs cached on this iPhone to the server." + serverHoursNote) {
                Toggle("Download the server's songs", isOn: Binding(get: { download }, set: { v in download = v; kv.set(SettingsKey.syncCacheDownload, bool: v); poke() }))
                Picker("Size limit", selection: Binding(get: { capMB }, set: { v in capMB = v; kv.set(SettingsKey.syncCacheCapMB, int: v); poke() })) {
                    ForEach(ServerSettings.capChoicesMB, id: \.self) { Text(capLabel($0)).tag($0) }
                }
                if download, let p = progress, p.targetFiles > 0 {
                    SettingsNote(progressText(p) + (status.syncing && p.haveFiles < p.targetFiles && !p.pausedForSpace ? " · downloading…" : ""))
                    if p.pausedForSpace {
                        SettingsNote("Paused: low on space (keeps \(Format.bytes(ServerSettings.freeSpaceFloorBytes)) free).", .warn)
                    }
                }
                let blocked = status.cache.uploadsBlockedReason
                Toggle("Upload songs cached here", isOn: Binding(get: { upload }, set: { v in upload = v; kv.set(SettingsKey.syncCacheUpload, bool: v); poke() }))
                    .disabled(blocked != nil)
                if let r = blocked { SettingsNote("The server doesn't accept uploads (\(r)).") }
            }
            .tint(Theme.accent)
            if status.cache.pinnedFiles > 0 || stats.files > 0 {
                Section {
                    if status.cache.pinnedFiles > 0 {
                        Button("Remove downloaded songs", role: .destructive) { confirmRemove = true }
                    }
                    Button("Clear cache", role: .destructive) { confirmClear = true }.disabled(stats.files == 0)
                }
                .listRowBackground(Theme.bg2)
            }
        }
        .settingsPage("Offline songs")
        .task { await load() }
        .confirmationDialog("Clear the saved YouTube copies on this iPhone?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear cache", role: .destructive) {
                Task {
                    await env.audioCache.clear()
                    model.showToast("Cache cleared")
                    await model.refreshStatus()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Remove the songs downloaded from your server?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove downloaded songs", role: .destructive) {
                Task { await env.audioCache.removePinned(nil); status = await env.sync.status() }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var serverHoursNote: String {
        if let h = status.cache.serverCacheHours, h != -1 { return " The server keeps cached songs for \(h) h; set it to Forever in the web app to build an offline library." }
        return ""
    }

    private func capLabel(_ mb: Int) -> String {
        if mb == ServerSettings.unlimitedCapMB { return "No limit" }
        return mb >= 1000 ? "Up to \(mb / 1000) GB" : "Up to \(mb) MB"
    }

    private func progressText(_ p: CacheDownloadProgress) -> String {
        "Downloaded \(p.haveFiles) of \(p.targetFiles) song\(p.targetFiles == 1 ? "" : "s") (\(Format.bytes(p.haveBytes)) of \(Format.bytes(p.targetBytes)))"
            + (p.targetFiles < p.serverFiles ? " · the server has \(p.serverFiles)" : "")
    }

    private func poke() { Task { await env.sync.configurationChanged() } }

    private func load() async {
        if !loaded {
            let s = ServerSettings(settings: kv, secrets: env.secrets)
            download = s.cacheDownload; upload = s.cacheUpload; capMB = s.cacheCapMB
            loaded = true
        }
        status = await env.sync.status()
        progress = await env.sync.cacheProgress()
        for await c in env.changes.changes() {
            switch c {
            case .sync(let s): status = s; progress = await env.sync.cacheProgress()
            case .audioCache: progress = await env.sync.cacheProgress(); status = await env.sync.status()
            default: break
            }
        }
    }
}
#endif
