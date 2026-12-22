#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// Top-level sidebar destinations for the iPadOS `NavigationSplitView` shell.
enum SidebarDestination: String, CaseIterable, Identifiable, Hashable {
    case home
    case search
    case library
    case playlists
    case whatsNew
    case history
    case stats
    case social
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "Home"
        case .search: return "Search"
        case .library: return "Library"
        case .playlists: return "Playlists"
        case .whatsNew: return "What's New"
        case .history: return "History"
        case .stats: return "Listening Stats"
        case .social: return "Jam & Collab"
        case .settings: return "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .home: return "house"
        case .search: return "magnifyingglass"
        case .library: return "books.vertical"
        case .playlists: return "music.note.list"
        case .whatsNew: return "sparkles"
        case .history: return "clock.arrow.circlepath"
        case .stats: return "chart.bar.xaxis"
        case .social: return "person.2.wave.2"
        case .settings: return "gearshape"
        }
    }

    /// Maps back to `AppModel.Tab` for shared navigation stacks and deep links.
    var appTab: AppModel.Tab {
        switch self {
        case .home, .whatsNew, .social: return .home
        case .search: return .search
        case .library, .history, .stats: return .library
        case .playlists: return .playlists
        case .settings: return .settings
        }
    }
}

/// Adaptive iPadOS shell (used when `horizontalSizeClass == .regular`) with a rich macOS/iPadOS-style
/// sidebar and a persistent wide Now Playing bar at the bottom.
///
/// The coordinator can optionally supply dedicated views for `.whatsNew`, `.history`, and `.stats`;
/// when omitted, built-in fallback views backed by `AppEnvironment.shared.data` are rendered.
struct AdaptiveNavigationShell: View {
    var whatsNewView: (() -> AnyView)?
    var historyView: (() -> AnyView)?
    var statsView: (() -> AnyView)?

    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @State private var selection: SidebarDestination? = .home
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    init(whatsNewView: (() -> AnyView)? = nil,
         historyView: (() -> AnyView)? = nil,
         statsView: (() -> AnyView)? = nil) {
        self.whatsNewView = whatsNewView
        self.historyView = historyView
        self.statsView = statsView
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
        } detail: {
            detailPane
        }
        .navigationSplitViewStyle(.balanced)
        .tint(Theme.accent)
        .background(Theme.bg.ignoresSafeArea())
        .onChange(of: selection) { _, newValue in
            guard let newValue else { return }
            model.tab = newValue.appTab
        }
        .onChange(of: model.tab) { _, newTab in
            if let current = selection, current.appTab == newTab { return }
            switch newTab {
            case .home: selection = .home
            case .search: selection = .search
            case .library: selection = .library
            case .playlists: selection = .playlists
            case .settings: selection = .settings
            }
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List(selection: $selection) {
            Section("Discover") {
                sidebarRow(.home)
                sidebarRow(.search)
                sidebarRow(.whatsNew)
            }
            Section("Your Music") {
                sidebarRow(.library)
                sidebarRow(.playlists)
                sidebarRow(.history)
                sidebarRow(.stats)
            }
            Section("Social & Devices") {
                sidebarRow(.social)
                Button {
                    model.openConnectDevices()
                } label: {
                    Label("Connected Devices", systemImage: "hifispeaker.2")
                        .foregroundStyle(Theme.text)
                }
            }
            Section("App") {
                sidebarRow(.settings)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(Theme.tabBar)
        .navigationTitle("YTP Music")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider().overlay(Theme.line)
                HStack {
                    ProfileToggle(compact: true)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .background(Theme.tabBar)
        }
    }

    private func sidebarRow(_ dest: SidebarDestination) -> some View {
        Label(dest.title, systemImage: dest.symbol)
            .tag(dest)
    }

    // MARK: - Detail Pane

    private var detailPane: some View {
        let dest = selection ?? .home
        let tab = dest.appTab
        return NavigationStack(path: Binding(get: { model.paths[tab] ?? [] }, set: { model.paths[tab] = $0 })) {
            destinationContent(dest)
                .background(Theme.bg.ignoresSafeArea())
                .routeDestinations()
        }
        .id("\(dest.rawValue)-\(model.profileGeneration)")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if player.queue.current != nil {
                IPadNowPlayingBar(
                    onOpenConnect: { model.openConnectDevices() },
                    onShareLyrics: { track in model.openLyricsShare(track) }
                )
            }
        }
    }

    @ViewBuilder
    private func destinationContent(_ dest: SidebarDestination) -> some View {
        switch dest {
        case .home:
            HomeView()
        case .search:
            SearchView()
        case .library:
            LibraryView()
        case .playlists:
            PlaylistsView()
        case .whatsNew:
            if let custom = whatsNewView {
                custom()
            } else {
                FallbackWhatsNewView()
            }
        case .history:
            if let custom = historyView {
                custom()
            } else {
                FallbackHistoryView()
            }
        case .stats:
            if let custom = statsView {
                custom()
            } else {
                FallbackStatsView()
            }
        case .social:
            SocialHubView()
        case .settings:
            SettingsView()
        }
    }
}

// MARK: - Persistent Wide iPad Bottom Player Bar

private struct IPadNowPlayingBar: View {
    let onOpenConnect: () -> Void
    let onShareLyrics: (Track) -> Void

    @Environment(PlayerEngine.self) private var player
    @Environment(AppModel.self) private var model
    @Environment(NowPlayingPanel.self) private var panel
    @State private var scrubbing: Double?

    var body: some View {
        if let item = player.queue.current {
            let track = item.track
            let snap = player.snapshot
            let liked = model.likedIDs.contains(track.videoId)
            let position = scrubbing ?? snap.position
            let duration = max(snap.duration, Double(track.duration ?? 0))

            HStack(spacing: 18) {
                // Track info + artwork (tap opens full Now Playing)
                HStack(spacing: 12) {
                    CoverView(src: track.thumbnail, size: 52, videoId: track.videoId, radius: 8, crossfade: true, track: track)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                            panel.miniCover = frame
                        }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.ytp(15, .semibold))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                        Text(track.artist)
                            .font(.ytp(13))
                            .foregroundStyle(Theme.muted)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: 220, alignment: .leading)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(NowPlayingPanel.toggleAnimation) { model.nowPlayingOpen = true }
                }

                Button {
                    Haptics.light()
                    Task { await model.setLiked(track, liked: !liked) }
                } label: {
                    Image(systemName: liked ? "heart.fill" : "heart")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(liked ? Theme.accent : Theme.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(liked ? "Unlike" : "Like")

                // Transport + progress bar
                VStack(spacing: 4) {
                    HStack(spacing: 16) {
                        let repeatMode = player.queue.repeatMode
                        let repeatLabel = repeatMode == .off ? "Repeat: Off" : repeatMode == .all ? "Repeat: All" : "Repeat: One"
                        IconButton(symbol: "backward.fill", label: "Previous", size: 16) { player.previous() }
                        Button {
                            Haptics.light()
                            player.toggle()
                        } label: {
                            Image(systemName: snap.playing ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 36))
                                .foregroundStyle(Theme.text)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(snap.playing ? "Pause" : "Play")
                        IconButton(symbol: "forward.fill", label: "Next", size: 16) { player.next() }
                        IconButton(
                            symbol: repeatMode == .one ? "repeat.1" : "repeat",
                            label: repeatLabel,
                            size: 15,
                            tint: repeatMode == .off ? Theme.muted : Theme.accent
                        ) {
                            Haptics.light()
                            player.cycleRepeat()
                        }
                        .help(repeatLabel)
                    }

                    HStack(spacing: 8) {
                        Text(Format.time(position))
                            .font(.ytp(11).monospacedDigit())
                            .foregroundStyle(Theme.muted)
                            .frame(width: 40, alignment: .trailing)

                        Slider(
                            value: Binding(
                                get: { min(max(0, position), max(1, duration)) },
                                set: { scrubbing = $0 }
                            ),
                            in: 0...max(1, duration),
                            onEditingChanged: { editing in
                                if !editing, let target = scrubbing {
                                    player.seek(to: target)
                                    scrubbing = nil
                                }
                            }
                        )
                        .tint(Theme.accent)

                        Text(Format.time(duration))
                            .font(.ytp(11).monospacedDigit())
                            .foregroundStyle(Theme.muted)
                            .frame(width: 40, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity)

                // Utility buttons: Lyrics Card, Connect Devices, Queue, Expand
                HStack(spacing: 4) {
                    IconButton(symbol: "text.quote", label: "Share Lyrics Card", size: 16, tint: Theme.muted) {
                        onShareLyrics(track)
                    }
                    IconButton(symbol: "hifispeaker.2", label: "Connect Devices", size: 16, tint: Theme.muted) {
                        onOpenConnect()
                    }
                    IconButton(symbol: "list.bullet", label: "Queue", size: 16, tint: Theme.muted) {
                        model.openQueue()
                    }
                    IconButton(symbol: "arrow.up.left.and.arrow.down.right", label: "Expand Now Playing", size: 15, tint: Theme.muted) {
                        withAnimation(NowPlayingPanel.toggleAnimation) { model.nowPlayingOpen = true }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .glassSurface(RoundedRectangle(cornerRadius: 18, style: .continuous), interactive: false)
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
    }
}

// MARK: - Built-in Fallback Views for Optional Sidebar Items

private struct FallbackHistoryView: View {
    @Environment(PlayerEngine.self) private var player
    @State private var items: [HistoryEntry] = []
    @State private var loading = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                PageTitle("Recently Played")
                if loading {
                    Spinner()
                } else if items.isEmpty {
                    Notice("Tracks you listen to will appear here.")
                } else {
                    let tracks = items.map(\.track)
                    TrackList(tracks: tracks) { idx in
                        Task { await player.play(tracks: tracks, startingAt: idx) }
                    }
                }
            }
            .padding(.horizontal, Metrics.page)
        }
        .navigationTitle("History")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            items = (try? await AppEnvironment.shared.data.history.history()) ?? []
            loading = false
        }
    }
}

private struct FallbackStatsView: View {
    @State private var entries: [HistoryEntry] = []
    @State private var loading = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PageTitle("Listening Stats")
                if loading {
                    Spinner()
                } else {
                    let totalPlays = entries.count
                    let totalSeconds = entries.compactMap(\.track.duration).reduce(0, +)
                    let uniqueArtists = Set(entries.map { Format.firstArtist($0.track.artist).lowercased() }).count

                    HStack(spacing: 12) {
                        statCard(title: "Recent Plays", value: "\(totalPlays)")
                        statCard(title: "Minutes", value: "\(totalSeconds / 60)")
                        statCard(title: "Artists", value: "\(uniqueArtists)")
                    }

                    let grouped = Dictionary(grouping: entries) { Format.firstArtist($0.track.artist) }
                        .map { (artist: $0.key, count: $0.value.count) }
                        .sorted { $0.count > $1.count }
                        .prefix(10)

                    if !grouped.isEmpty {
                        Panel("Top Artists") {
                            ForEach(Array(grouped.enumerated()), id: \.offset) { idx, row in
                                HStack {
                                    Text("\(idx + 1).").font(.ytp(14, .bold)).foregroundStyle(Theme.muted).frame(width: 24, alignment: .leading)
                                    Text(row.artist).font(.ytp(15, .semibold)).foregroundStyle(Theme.text)
                                    Spacer()
                                    Text("\(row.count) plays").font(.ytp(13)).foregroundStyle(Theme.muted)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, Metrics.page)
        }
        .navigationTitle("Listening Stats")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            entries = (try? await AppEnvironment.shared.data.history.history()) ?? []
            loading = false
        }
    }

    private func statCard(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.ytp(26, .bold)).foregroundStyle(Theme.accent)
            Text(title).font(.ytp(12, .medium)).foregroundStyle(Theme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.bg2))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line, lineWidth: 1))
    }
}

private struct FallbackWhatsNewView: View {
    @Environment(PlayerEngine.self) private var player
    @State private var shelves: [Shelf] = []
    @State private var loading = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PageTitle("What's New")
                if loading {
                    Spinner()
                } else if shelves.isEmpty {
                    Notice("Discover fresh releases and personalized mixes here once YouTube Music or your library is loaded.")
                } else {
                    ForEach(Array(shelves.enumerated()), id: \.offset) { _, shelf in
                        VStack(alignment: .leading, spacing: 8) {
                            SectionTitle(shelf.title)
                            let tracks = shelf.items.compactMap(\.track)
                            if !tracks.isEmpty {
                                TrackList(tracks: tracks) { idx in
                                    Task { await player.play(tracks: tracks, startingAt: idx) }
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, Metrics.page)
        }
        .navigationTitle("What's New")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            shelves = (try? await AppEnvironment.shared.data.music.discover()) ?? []
            loading = false
        }
    }
}
#endif
