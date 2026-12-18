#if os(macOS)
import AVFoundation
import Foundation
import Observation
import SwiftUI
import YTPCore
import YTPData
import YTPPlayback
import YTPYouTube

/// Dedicated macOS SwiftUI sidebar app sharing `YTPCore`, `YTPYouTube`, `YTPData`, and `YTPPlayback`.
@main
struct YTPMacApp: App {
    @State private var app = MacAppState()

    var body: some Scene {
        WindowGroup("YTP Music") {
            MacRootView(app: app)
                .frame(minWidth: 940, minHeight: 620)
                .preferredColorScheme(.dark)
        }
        .commands {
            CommandMenu("Playback") {
                Button(app.isPlaying ? "Pause" : "Play") {
                    app.togglePlayPause()
                }
                .keyboardShortcut(.space, modifiers: [])

                Button("Next Track") {
                    Task { await app.nextTrack() }
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command])

                Button("Previous Track") {
                    Task { await app.previousTrack() }
                }
                .keyboardShortcut(.leftArrow, modifiers: [.command])

                Divider()

                Button("Volume Up") {
                    app.adjustVolume(by: 0.1)
                }
                .keyboardShortcut(.upArrow, modifiers: [.command])

                Button("Volume Down") {
                    app.adjustVolume(by: -0.1)
                }
                .keyboardShortcut(.downArrow, modifiers: [.command])
            }
        }
    }
}

// MARK: - Sidebar Sections

enum MacSidebarItem: String, CaseIterable, Identifiable, Hashable {
    case home
    case search
    case library
    case playlists
    case history
    case stats
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "Home"
        case .search: return "Search"
        case .library: return "Library"
        case .playlists: return "Playlists"
        case .history: return "History"
        case .stats: return "Listening Stats"
        case .settings: return "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .home: return "house"
        case .search: return "magnifyingglass"
        case .library: return "books.vertical"
        case .playlists: return "music.note.list"
        case .history: return "clock.arrow.circlepath"
        case .stats: return "chart.bar.xaxis"
        case .settings: return "gearshape"
        }
    }
}

// MARK: - Shared macOS Application & Playback State

@MainActor
@Observable
final class MacAppState {
    let paths: AppPaths
    let changes = ChangeBroadcaster()
    let secrets: any SecretStore
    let http: any HTTPTransport
    let store: DataStore
    let youtube: YouTubeStack
    let audioCache: AudioCacheStore
    let data: DataServices

    var selection: MacSidebarItem? = .home
    var queue: [Track] = []
    var currentIndex: Int = 0
    var isPlaying: Bool = false
    var isLoadingTrack: Bool = false
    var position: Double = 0
    var duration: Double = 0
    var volume: Float = 0.85 {
        didSet { player.volume = volume }
    }
    var statusMessage: String?

    @ObservationIgnored private let player = AVPlayer()
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?

    var currentTrack: Track? {
        queue.indices.contains(currentIndex) ? queue[currentIndex] : nil
    }

    init() {
        let paths = AppPaths.standard()
        self.paths = paths
        let secrets = InMemorySecretStore()
        self.secrets = secrets
        let http = URLSessionTransport()
        self.http = http
        let clock = SystemClock()
        let random = SystemRandom()

        let store: DataStore
        do {
            try FileManager.default.createDirectory(at: paths.base, withIntermediateDirectories: true)
            store = try DataStore(url: paths.database, clock: clock)
        } catch {
            store = try! DataStore(url: nil, clock: clock)
        }
        self.store = store
        self.youtube = YouTubeStack(http: http, settings: store.settings, secrets: secrets,
                                    cache: store.responseCache, clock: clock, random: random, changes: changes)
        self.audioCache = AudioCacheStore(directory: paths.audioCache, legacyDirectory: paths.legacyAudioCache,
                                          settings: store.settings, clock: clock)
        self.data = DataServices(store: store, youtube: youtube.api, youtubeAuth: youtube.auth,
                                 audioCache: audioCache, http: http, secrets: secrets,
                                 clock: clock, random: random, changes: changes)
        player.volume = volume
        installObservers()
    }

    private func installObservers() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                let sec = time.seconds
                if sec.isFinite && sec >= 0 { self.position = sec }
                if let dur = self.player.currentItem?.duration.seconds, dur.isFinite && dur > 0 {
                    self.duration = dur
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.nextTrack()
            }
        }
    }

    func play(tracks: [Track], startingAt index: Int = 0) async {
        guard !tracks.isEmpty else { return }
        queue = tracks
        currentIndex = min(max(0, index), tracks.count - 1)
        await loadAndPlayCurrent()
    }

    func togglePlayPause() {
        guard currentTrack != nil else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(seconds, max(1, duration)))
        position = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
    }

    func nextTrack() async {
        guard !queue.isEmpty else { return }
        if currentIndex + 1 < queue.count {
            currentIndex += 1
            await loadAndPlayCurrent()
        } else {
            player.pause()
            isPlaying = false
        }
    }

    func previousTrack() async {
        guard !queue.isEmpty else { return }
        if position > 4 || currentIndex == 0 {
            seek(to: 0)
        } else {
            currentIndex -= 1
            await loadAndPlayCurrent()
        }
    }

    func adjustVolume(by delta: Float) {
        volume = min(1, max(0, volume + delta))
    }

    private func loadAndPlayCurrent() async {
        guard let track = currentTrack else { return }
        isLoadingTrack = true
        statusMessage = nil
        position = 0
        duration = Double(track.duration ?? 0)
        defer { isLoadingTrack = false }

        do {
            let resolved = try await youtube.streams.resolve(videoId: track.videoId, options: .default)
            var options: [String: Any] = [:]
            if !resolved.headers.isEmpty {
                options["AVURLAssetHTTPHeaderFieldsKey"] = resolved.headers
            }
            let asset = AVURLAsset(url: resolved.url, options: options)
            let item = AVPlayerItem(asset: asset)
            player.replaceCurrentItem(with: item)
            player.play()
            isPlaying = true
            if let d = resolved.durationSeconds { duration = d }
        } catch {
            isPlaying = false
            statusMessage = "Couldn't play \(track.title): \(error.localizedDescription)"
        }
    }
}

// MARK: - Root Split View & Desktop Bottom Bar

private struct MacRootView: View {
    @Bindable var app: MacAppState

    var body: some View {
        NavigationSplitView {
            List(selection: $app.selection) {
                Section("Discover") {
                    row(.home)
                    row(.search)
                }
                Section("Your Music") {
                    row(.library)
                    row(.playlists)
                    row(.history)
                    row(.stats)
                }
                Section("App") {
                    row(.settings)
                }
            }
            .listStyle(.sidebar)
            .navigationTitle("YTP Music")
        } detail: {
            VStack(spacing: 0) {
                detailView(for: app.selection ?? .home)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                MacPlayerBar(app: app)
            }
        }
    }

    private func row(_ item: MacSidebarItem) -> some View {
        Label(item.title, systemImage: item.symbol).tag(item)
    }

    @ViewBuilder
    private func detailView(for item: MacSidebarItem) -> some View {
        switch item {
        case .home: MacHomeView(app: app)
        case .search: MacSearchView(app: app)
        case .library: MacLibraryView(app: app)
        case .playlists: MacPlaylistsView(app: app)
        case .history: MacHistoryView(app: app)
        case .stats: MacStatsView(app: app)
        case .settings: MacSettingsView(app: app)
        }
    }
}

private struct MacPlayerBar: View {
    @Bindable var app: MacAppState
    @State private var showQueue = false

    var body: some View {
        HStack(spacing: 16) {
            // Left: Artwork & metadata
            HStack(spacing: 12) {
                MacCoverThumb(urlString: app.currentTrack?.thumbnail, size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.currentTrack?.title ?? "Not Playing")
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    Text(app.currentTrack?.artist ?? "Pick a song to listen")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(width: 210, alignment: .leading)
            }

            // Center: Controls + seek bar
            VStack(spacing: 4) {
                HStack(spacing: 18) {
                    Button { Task { await app.previousTrack() } } label: {
                        Image(systemName: "backward.fill")
                    }
                    .buttonStyle(.plain)

                    Button { app.togglePlayPause() } label: {
                        if app.isLoadingTrack {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: app.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 28))
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(app.currentTrack == nil)

                    Button { Task { await app.nextTrack() } } label: {
                        Image(systemName: "forward.fill")
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 8) {
                    Text(Format.time(app.position))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 42, alignment: .trailing)
                    Slider(
                        value: Binding(
                            get: { min(app.position, max(1, app.duration)) },
                            set: { app.seek(to: $0) }
                        ),
                        in: 0...max(1, app.duration)
                    )
                    Text(Format.time(app.duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 42, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity)

            // Right: Volume & queue popover
            HStack(spacing: 10) {
                Image(systemName: app.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .foregroundStyle(.secondary)
                Slider(value: $app.volume, in: 0...1)
                    .frame(width: 96)
                Button { showQueue.toggle() } label: {
                    Image(systemName: "list.bullet")
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showQueue) {
                    List(Array(app.queue.enumerated()), id: \.offset) { idx, track in
                        Button {
                            Task { await app.play(tracks: app.queue, startingAt: idx) }
                        } label: {
                            HStack {
                                Text(track.title)
                                    .fontWeight(idx == app.currentIndex ? .bold : .regular)
                                    .foregroundStyle(idx == app.currentIndex ? Color.accentColor : .primary)
                                Spacer()
                                Text(track.artist).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .frame(width: 320, height: 360)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }
}

// MARK: - macOS Content Views

private struct MacHomeView: View {
    let app: MacAppState
    @State private var shelves: [Shelf] = []
    @State private var loading = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("Home").font(.largeTitle.bold())
                if let err = app.statusMessage {
                    Text(err).foregroundStyle(.red).font(.callout)
                }
                if loading {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                } else {
                    ForEach(Array(shelves.enumerated()), id: \.offset) { _, shelf in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(shelf.title).font(.title2.bold())
                            let tracks = shelf.items.compactMap(\.track)
                            ForEach(Array(tracks.prefix(8).enumerated()), id: \.offset) { idx, track in
                                MacTrackRow(track: track, isActive: app.currentTrack?.videoId == track.videoId) {
                                    Task { await app.play(tracks: tracks, startingAt: idx) }
                                }
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
        .task {
            shelves = (try? await app.data.music.home(refresh: false).shelves) ?? []
            loading = false
        }
    }
}

private struct MacSearchView: View {
    let app: MacAppState
    @State private var query = ""
    @State private var songs: [Track] = []
    @State private var searching = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                TextField("Search songs, artists, albums…", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { runSearch() }
                Button("Search") { runSearch() }
                    .buttonStyle(.borderedProminent)
            }
            if searching {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(Array(songs.enumerated()), id: \.offset) { idx, track in
                    MacTrackRow(track: track, isActive: app.currentTrack?.videoId == track.videoId) {
                        Task { await app.play(tracks: songs, startingAt: idx) }
                    }
                }
            }
        }
        .padding(24)
    }

    private func runSearch() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searching = true
        Task {
            songs = (try? await app.data.music.searchAll(q, filter: nil).songs) ?? []
            searching = false
        }
    }
}

private struct MacLibraryView: View {
    let app: MacAppState
    @State private var tracks: [Track] = []

    var body: some View {
        List(Array(tracks.enumerated()), id: \.offset) { idx, track in
            MacTrackRow(track: track, isActive: app.currentTrack?.videoId == track.videoId) {
                Task { await app.play(tracks: tracks, startingAt: idx) }
            }
        }
        .navigationTitle("Library")
        .task {
            let entries = (try? await app.data.library.liked(LikedFilter())) ?? []
            tracks = entries.compactMap(\.track)
        }
    }
}

private struct MacPlaylistsView: View {
    let app: MacAppState
    @State private var playlists: [PlaylistSummary] = []

    var body: some View {
        List(playlists) { pl in
            Button {
                Task {
                    if let full = try? await app.data.playlists.playlist(id: pl.id) {
                        await app.play(tracks: full.tracks, startingAt: 0)
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    MacCoverThumb(urlString: pl.thumbnail, size: 40)
                    VStack(alignment: .leading) {
                        Text(pl.name).font(.headline)
                        Text("\(pl.count) songs").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
        }
        .navigationTitle("Playlists")
        .task {
            playlists = (try? await app.data.playlists.list()) ?? []
        }
    }
}

private struct MacHistoryView: View {
    let app: MacAppState
    @State private var entries: [HistoryEntry] = []

    var body: some View {
        let tracks = entries.map(\.track)
        List(Array(tracks.enumerated()), id: \.offset) { idx, track in
            MacTrackRow(track: track, isActive: app.currentTrack?.videoId == track.videoId) {
                Task { await app.play(tracks: tracks, startingAt: idx) }
            }
        }
        .navigationTitle("History")
        .task {
            entries = (try? await app.data.history.history()) ?? []
        }
    }
}

private struct MacStatsView: View {
    let app: MacAppState
    @State private var entries: [HistoryEntry] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Listening Stats").font(.largeTitle.bold())
                let plays = entries.count
                let minutes = entries.compactMap(\.track.duration).reduce(0, +) / 60
                let artists = Set(entries.map { Format.firstArtist($0.track.artist).lowercased() }).count
                HStack(spacing: 16) {
                    GroupBox("Recent Plays") { Text("\(plays)").font(.title.bold()) }
                    GroupBox("Minutes Listened") { Text("\(minutes)").font(.title.bold()) }
                    GroupBox("Unique Artists") { Text("\(artists)").font(.title.bold()) }
                }
            }
            .padding(24)
        }
        .task {
            entries = (try? await app.data.history.history()) ?? []
        }
    }
}

private struct MacSettingsView: View {
    let app: MacAppState
    @State private var serverURL = ""
    @State private var savedNote = ""

    var body: some View {
        Form {
            Section("YTP Sync Server") {
                TextField("http://ytplay.local:8090", text: $serverURL)
                Button("Save Server URL") {
                    let s = ServerSettings(settings: app.store.settings, secrets: app.secrets)
                    s.urls = serverURL.isEmpty ? [] : [serverURL]
                    savedNote = "Saved"
                }
                if !savedNote.isEmpty {
                    Text(savedNote).foregroundStyle(.green)
                }
            }
            Section("Keyboard Shortcuts") {
                LabeledContent("Play / Pause", value: "Space")
                LabeledContent("Next / Previous", value: "⌘→ / ⌘←")
                LabeledContent("Volume Up / Down", value: "⌘↑ / ⌘↓")
            }
        }
        .formStyle(.grouped)
        .padding(20)
        .onAppear {
            let s = ServerSettings(settings: app.store.settings, secrets: app.secrets)
            serverURL = s.urls.first ?? ""
        }
    }
}

private struct MacTrackRow: View {
    let track: Track
    let isActive: Bool
    let onPlay: () -> Void

    var body: some View {
        Button(action: onPlay) {
            HStack(spacing: 12) {
                MacCoverThumb(urlString: track.thumbnail, size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.system(size: 14, weight: isActive ? .bold : .medium))
                        .foregroundStyle(isActive ? Color.accentColor : .primary)
                        .lineLimit(1)
                    Text(track.artist)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text(Format.time(track.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct MacCoverThumb: View {
    let urlString: String?
    let size: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.08))
            if let urlString, let url = URL(string: urlString), url.scheme?.hasPrefix("http") == true {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Image(systemName: "music.note").foregroundStyle(.secondary)
                }
            } else {
                Image(systemName: "music.note").foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}
#endif
