#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import YTPCore
import YTPData

// MARK: - Music folder (4.8.5 — unified into Local music & cache)

struct FolderPage: View {
    var body: some View {
        OfflineSongsPage()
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
                Toggle(isOn: Binding(
                    get: { d.fallbackToCacheOnFailure },
                    set: { v in model.updateDevice { $0.fallbackToCacheOnFailure = v } }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Shuffle local cache if YouTube fails")
                            .foregroundStyle(Theme.text)
                        Text("After 3 failed YouTube requests, keep music playing from your local cache instead of stopping")
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                    }
                }
                .tint(Theme.accent)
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

// MARK: - Local music & cache (unified local folder, downloads, YouTube cache, server sync)

struct OfflineSongsPage: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @State private var status = SyncStatus()
    @State private var progress: CacheDownloadProgress?
    @State private var download = false
    @State private var upload = false
    @State private var capMB = 2000
    @State private var loaded = false
    @State private var confirmClear = false
    @State private var confirmRemove = false
    @State private var folderError: String?

    private static let hours: [(Int, String)] = [(0, "Off"), (1, "1 hour"), (3, "3 hours"), (6, "6 hours"), (12, "12 hours"),
                                                 (24, "1 day"), (72, "3 days"), (168, "1 week"), (720, "30 days"), (-1, "Forever")]

    private var env: AppEnvironment { AppEnvironment.shared }
    private var kv: any KeyValueStore { env.store.settings }

    var body: some View {
        let prefs = model.prefs
        let stats = model.status.audioCache
        let f = model.status.folder
        let isCustom = env.folder.isUsingCustomFolder()
        List {
            SettingsGroup(
                "Local music & cache",
                footer: isCustom ? nil : "In Files, open On My iPhone → YTP Music → Cache (or Music) to drop in your own audio files.",
                info: "Local music files you drop in (On My iPhone → YTP Music → Cache or a custom folder) and cached YouTube songs share one unified local library. Clearing the cache only removes cached YouTube copies — never your own local files."
            ) {
                LabeledContent("Folder", value: isCustom ? (f.name ?? "Custom folder") : "YTP Music (App folder)")
                SettingsNote(
                    f.scanning
                        ? "Scanning… \(f.scanned) file\(f.scanned == 1 ? "" : "s") looked at so far"
                        : "\(f.tracks) track\(f.tracks == 1 ? "" : "s")"
                            + (f.lastScanAt.map { " · last scanned \(Format.ago($0, now: Int(Date().timeIntervalSince1970), shortDays: true))" } ?? "")
                )
                if let e = f.error ?? folderError {
                    SettingsNote(e, .danger)
                }
                Button {
                    Task { _ = await player.playLocalCacheShuffle() }
                } label: {
                    Label("Shuffle play local cache", systemImage: "shuffle")
                }
                switch f.state {
                case .repick:
                    Button("Pick folder again…") { pickFolder() }
                case .permission:
                    Button("Allow access") { pickFolder() }
                case .none, .ready:
                    Button("Choose custom folder…") { pickFolder() }
                }
                if isCustom {
                    Button("Use app folder (default)") { useDefaultAppFolder() }
                }
                Button("Rescan local files") {
                    Task { await env.folder.rescan() }
                }
                .disabled(f.scanning)
            }
            SettingsDownloadsSection()
            SettingsGroup("YouTube cache",
                          footer: "\(stats.files) cached YouTube \(stats.files == 1 ? "song" : "songs") (\(Format.bytes(stats.bytes)))" + (prefs.audioCacheHours == -1 ? " · never deleted automatically" : ""),
                          info: "Once a song from YouTube has fully loaded at high quality, the app saves a tagged copy on this iPhone and plays that copy instead, shown as “Cached”. Cache retention and “Clear YouTube cache” only remove cached YouTube copies and leave your own local music files without a YouTube ID untouched.") {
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
                        Button("Remove server-synced songs", role: .destructive) { confirmRemove = true }
                    }
                    Button("Clear YouTube cache", role: .destructive) { confirmClear = true }.disabled(stats.files == 0)
                }
                .listRowBackground(Theme.bg2)
            }
        }
        .settingsPage("Local music & cache")
        .task { await load() }
        .confirmationDialog("Clear cached YouTube songs on this iPhone? Your own local music files and explicit downloads will be kept.", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear YouTube cache", role: .destructive) {
                Task {
                    await env.audioCache.clear()
                    model.showToast("YouTube cache cleared")
                    await model.refreshStatus()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Remove the songs downloaded from your server?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove server-synced songs", role: .destructive) {
                Task { await env.audioCache.removePinned(nil); status = await env.sync.status() }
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
                        try await env.folder.pick(folder: url)
                        folderError = nil
                    } catch {
                        reportFolderError(error)
                    }
                    await model.refreshStatus()
                }
            case .failure(let e):
                if e is CancellationError { return }
                reportFolderError(e)
            }
        }
    }

    private func useDefaultAppFolder() {
        Task {
            do {
                try await env.folder.useDefaultAppFolder()
                folderError = nil
                model.showToast("Using YTP Music app folder")
            } catch {
                reportFolderError(error)
            }
            await model.refreshStatus()
        }
    }

    private func reportFolderError(_ e: Error) {
        let message = LoadFailure.from(e)?.message ?? e.localizedDescription
        folderError = message
        model.showToast("Couldn't use that folder: \(message)")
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
