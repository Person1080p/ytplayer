#if os(iOS)
import SwiftUI
import YTPCore

/// Tab shell (spec-ui 1.2): five tabs, each with its own `NavigationStack`, mini player above the tab bar,
/// Now Playing cover, global sheets and the toast.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    /// Live Now Playing drag, shared by the mini player and the host; only the host re-renders per drag frame.
    @State private var nowPlayingPanel = NowPlayingPanel()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Landscape on iPhone: the bottom tab bar gives way to a side rail (it would eat a third of the height).
    @Environment(\.verticalSizeClass) private var vsc
    /// Regular horizontal size class (iPadOS): adaptive sidebar split view.
    @Environment(\.horizontalSizeClass) private var hsc

    var body: some View {
        @Bindable var model = model
        let rail = vsc == .compact
        Group {
            if hsc == .regular && vsc == .regular {
                AdaptiveNavigationShell(
                    whatsNewView: { AnyView(WhatsNewView(followedStore: AppEnvironment.shared.data.followedArtists)) },
                    historyView: { AnyView(HistoryView(statsService: AppEnvironment.shared.data.stats)) },
                    statsView: { AnyView(StatsRecapView(statsService: AppEnvironment.shared.data.stats)) }
                )
            } else {
                HStack(spacing: 0) {
                    if rail { SideRail().ignoresSafeArea(.keyboard).transition(.opacity) }
                    tabs(rail: rail)
                }
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .modifier(HardwareKeyboardShortcuts())
        .overlay { NowPlayingHost() }
        .environment(nowPlayingPanel)
        .overlay(alignment: .bottom) { ToastView() }
        .fullScreenCover(isPresented: $model.showSignIn) { GoogleSignInSheet() }
        .appSheets()
        .sheet(item: $model.safariURL) { url in SafariView(url: url).ignoresSafeArea() }
        .alert(
            "Start Song Radio?",
            isPresented: Binding(
                get: { model.pendingRadioConfirmation != nil },
                set: { if !$0 { model.pendingRadioConfirmation = nil } }
            ),
            presenting: model.pendingRadioConfirmation
        ) { track in
            Button("Cancel", role: .cancel) { model.pendingRadioConfirmation = nil }
            Button("OK") {
                model.pendingRadioConfirmation = nil
                Task { await player.playRadio(from: track) }
            }
        } message: { track in
            if player.queue.current?.track.videoId == track.videoId {
                Text("Your current song will keep playing, and the rest of your queue will be cleared and replaced with a song radio based on “\(track.title)”.")
            } else {
                Text("This will clear your current queue and start a song radio based on “\(track.title)”.")
            }
        }
    }

    private func tabs(rail: Bool) -> some View {
        TabView(selection: tabSelection) {
            tabRoot(.home) { HomeView() }
                .tabItem { Label("Home", systemImage: model.tab == .home ? "house.fill" : "house") }.tag(AppModel.Tab.home)
            tabRoot(.search) { SearchView() }
                .tabItem { Label("Search", systemImage: "magnifyingglass") }.tag(AppModel.Tab.search)
            tabRoot(.library) { LibraryView() }
                .tabItem { Label("Library", systemImage: "books.vertical") }.tag(AppModel.Tab.library)
            tabRoot(.playlists) { PlaylistsView() }
                .tabItem { Label("Playlists", systemImage: "music.note.list") }.tag(AppModel.Tab.playlists)
            tabRoot(.settings) { SettingsView() }
                .tabItem { Label("Settings", systemImage: "gearshape") }.tag(AppModel.Tab.settings)
        }
        .tint(Theme.accent)
        .modifier(SystemMiniPlayerAccessory(enabled: !rail))
        .ytpTabBarChrome()
    }

    private var tabSelection: Binding<AppModel.Tab> {
        Binding(get: { model.tab }, set: { new in
            if new == model.tab { model.popToRoot(new) }
            model.tab = new
        })
    }

    private func tabRoot<C: View>(_ tab: AppModel.Tab, @ViewBuilder content: () -> C) -> some View {
        NavigationStack(path: Binding(get: { model.paths[tab] ?? [] }, set: { model.paths[tab] = $0 })) {
            content()
                .modifier(ReadableWidth(enabled: tab != .home))
                .background(Theme.bg.ignoresSafeArea())
                .modifier(TabStatusBarBackdrop(enabled: tab == .search))   // Home applies its own; Library/Playlists/Settings have a large-title nav bar
                .modifier(MiniPlayerClearance())
                .routeDestinations()
        }
        .toolbar(vsc == .compact ? .hidden : .automatic, for: .tabBar)
        .modifier(TabCrossFade(selected: model.tab == tab))
        // Before iOS 26.1 the mini player floats above the tab bar. A `.safeAreaInset` on the NavigationStack did
        // not reach the scroll views on device (Home's last row and the artist bio stayed under the bar), so instead
        // every page, root and pushed, reserves the room itself via `MiniPlayerClearance`. On iOS 26.1+ it is the
        // system tab bar accessory (see `SystemMiniPlayerAccessory`), which the system makes room for.
        .overlay(alignment: .bottom) {
            if !MiniPlayerHost.usesSystemAccessory(compactHeight: vsc == .compact) { MiniPlayerBar(active: model.tab == tab) }
        }
        .animation(Motion.resolved(Motion.smooth, reduceMotion: reduceMotion), value: player.queue.current == nil)
        .id(model.profileGeneration)
    }
}

/// Hardware keyboard shortcuts for iPadOS (and external keyboards on iPhone).
/// Shortcuts without a Command modifier (`Space`, `Escape`) are only active while Now Playing is open
/// so they never interfere with text fields in Search or Settings.
private struct HardwareKeyboardShortcuts: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @AppStorage(LyricsPrefs.openKey) private var lyricsOpen = false

    func body(content: Content) -> some View {
        content.background {
            Group {
                Button("") { player.next() }
                    .keyboardShortcut(.rightArrow, modifiers: .command)
                Button("") { player.previous() }
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                Button("") {
                    withAnimation(NowPlayingPanel.toggleAnimation) { model.nowPlayingOpen = false }
                    model.tab = .search
                }
                .keyboardShortcut("f", modifiers: .command)

                if model.nowPlayingOpen {
                    Button("") {
                        withAnimation(NowPlayingPanel.toggleAnimation) { model.nowPlayingOpen = false }
                    }
                    .keyboardShortcut(".", modifiers: .command)
                    Button("") {
                        withAnimation(NowPlayingPanel.toggleAnimation) { model.nowPlayingOpen = false }
                    }
                    .keyboardShortcut(.escape, modifiers: [])
                    Button("") { lyricsOpen.toggle() }
                        .keyboardShortcut("l", modifiers: .command)
                    Button("") { lyricsOpen.toggle() }
                        .keyboardShortcut("l", modifiers: [.command, .shift])
                    Button("") { player.toggle() }
                        .keyboardShortcut(.space, modifiers: [])
                }
            }
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
    }
}

/// Landscape: lists keep a readable column instead of stretching over the whole width (centred, 700 pt at most).
struct ReadableWidth: ViewModifier {
    var enabled = true
    @Environment(\.verticalSizeClass) private var vsc
    func body(content: Content) -> some View {
        if enabled, vsc == .compact {
            content.frame(maxWidth: 700).frame(maxWidth: .infinity)
        } else {
            content
        }
    }
}

private extension Route {
    /// Pages with their own landscape layout (hero beside the list) or a grid that wants the full width.
    var isHero: Bool {
        switch self {
        case .collection, .artist, .artistByName, .browse: return true
        default: return false
        }
    }
}

/// Landscape navigation: a slim vertical glass rail with the five tabs, replacing the bottom tab bar.
private struct SideRail: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let items: [(AppModel.Tab, String, String, String)] = [
        (.home, "Home", "house", "house.fill"), (.search, "Search", "magnifyingglass", "magnifyingglass"),
        (.library, "Library", "books.vertical", "books.vertical.fill"),
        (.playlists, "Playlists", "music.note.list", "music.note.list"), (.settings, "Settings", "gearshape", "gearshape.fill"),
    ]

    var body: some View {
        GlassGroup(spacing: 8) {
            VStack(spacing: 2) {
                ForEach(Self.items, id: \.0) { tab, title, symbol, filled in
                    let selected = model.tab == tab
                    Button {
                        if selected { model.popToRoot(tab) }
                        model.tab = tab
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: selected ? filled : symbol).font(.system(size: 19, weight: .semibold))
                            Text(title).font(.ytp(10, .medium)).lineLimit(1).minimumScaleFactor(0.8)
                        }
                        .foregroundStyle(selected ? Theme.accent : Theme.muted)
                        .frame(width: 60, height: 50)
                        .background { if selected { Capsule().fill(Color.white.opacity(0.1)) } }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressScale)
                    .accessibilityLabel(title)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.vertical, 6).padding(.horizontal, 4)
            .glassSurface(Capsule(), interactive: false)
        }
        .motion(Motion.snappy, value: model.tab)
        .padding(.leading, 8).padding(.trailing, 2)
        .frame(maxHeight: .infinity)
    }
}

/// Empty room at the bottom of a page for the floating mini player (its height plus its bottom padding and a gap),
/// only while something is loaded. Applied inside the NavigationStack to every root and pushed page. Nothing on
/// iOS 26.1+, where the mini player is the system tab bar accessory and the system insets the pages for it.
struct MiniPlayerClearance: ViewModifier {
    @Environment(PlayerEngine.self) private var player
    @Environment(\.verticalSizeClass) private var vsc
    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if player.queue.current != nil, !MiniPlayerHost.usesSystemAccessory(compactHeight: vsc == .compact) {
                Color.clear.frame(height: Metrics.miniHeight + 12)
            }
        }
    }
}

/// iOS 26.1+: the mini player as the system tab bar accessory, shown only while something is loaded.
private struct SystemMiniPlayerAccessory: ViewModifier {
    /// False in landscape, where the floating capsule replaces it.
    let enabled: Bool
    @Environment(PlayerEngine.self) private var player
    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: enabled && player.queue.current != nil) { MiniPlayerAccessory() }
        } else {
            content
        }
    }
}

/// The status-bar material band (see `statusBarBackdrop()`) on a tab's root screen.
private struct TabStatusBarBackdrop: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled { content.statusBarBackdrop() } else { content }
    }
}

/// The toast: a glass capsule above the mini player (or near the top while Now Playing is open, so it never covers
/// the transport controls). Springs up from below / down from above; a fade under Reduce Motion.
struct ToastView: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var vsc

    var body: some View {
        let top = model.nowPlayingOpen
        ZStack {
            if let toast = model.toast {
                Text(toast)
                    .font(.ytp(15, .semibold)).foregroundStyle(Theme.text).multilineTextAlignment(.center)
                    .padding(.vertical, 12).padding(.horizontal, 20)
                    .glassSurface(Capsule())
                    .frame(maxWidth: min(UIScreen.main.bounds.width, 560) * 0.9)
                    .padding(top ? .top : .bottom, top ? 58 : bottomInset)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: top ? -24 : 24))
                        .combined(with: .scale(scale: 0.9)))
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: top ? .top : .bottom)
        .allowsHitTesting(false)
        .animation(Motion.resolved(Motion.smooth, reduceMotion: reduceMotion), value: model.toast)
    }

    /// Above the tab bar and, while something is loaded, the mini player (the system accessory on iOS 26.1+).
    private var bottomInset: CGFloat {
        let landscape = vsc == .compact
        let tabBar: CGFloat = landscape ? 0 : 49
        guard player.queue.current != nil else { return tabBar + 18 }
        if MiniPlayerHost.usesSystemAccessory(compactHeight: landscape) { return tabBar + Metrics.accessoryHeight + 8 + 16 }
        return tabBar + Metrics.miniHeight + 6 + 16
    }
}

extension View {
    /// Pushed destinations shared by every tab.
    func routeDestinations() -> some View {
        navigationDestination(for: Route.self) { route in
            Group {
                switch route {
                case .collection(let id, let title): CollectionView(id: id, title: title)
                case .artist(let id): ArtistView(id: id)
                case .artistByName(let name): ArtistByNameView(name: name)
                case .browse(let id, let params, let title): BrowseGridView(id: id, params: params, title: title)
                case .playlists: PlaylistsView()
                case .playlist(let id): PlaylistDetailView(id: id)
                case .spotify(let id): SpotifyPlaylistView(id: id)
                case .scrobblePlaylist(let id): ScrobblePlaylistView(id: id)
                case .stats: StatsRecapView(statsService: AppEnvironment.shared.data.stats)
                case .history: HistoryView(statsService: AppEnvironment.shared.data.stats)
                case .whatsNew: WhatsNewView(followedStore: AppEnvironment.shared.data.followedArtists)
                case .contentFilters: ContentFiltersSheet(filterStore: AppEnvironment.shared.data.contentFilters)
                case .socialHub: SocialHubView()
                case .settings(let page): SettingsPageView(page: page)
                }
            }
            .modifier(ReadableWidth(enabled: !route.isHero))
            .background(Theme.bg.ignoresSafeArea())
            .modifier(MiniPlayerClearance())
        }
    }

    /// The global track menu / picker / audio source / queue sheets (spec-ui 1.4, 4.10): one presenter for all of
    /// them. Presented from the root, above the Now Playing overlay (a sheet sits above the window's content).
    func appSheets() -> some View { modifier(AppSheets()) }
}

private struct AppSheets: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.sheet(item: Binding(
            get: { model.sheet },
            set: { model.sheet = $0 }
        )) { sheet in
            switch sheet {
            case .queue:
                QueueSheet()
                    .modifier(ReadableWidth())
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .ytpSheetBackground(Theme.bg)
                    .preferredColorScheme(.dark)
            case .artwork(let t):
                ArtworkPickerSheet(track: t)
                    .modifier(ReadableWidth())
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .ytpSheetBackground(Theme.bg2)
                    .preferredColorScheme(.dark)
            case .lyricsShare(let t):
                LyricsShareSheet(track: t)
                    .modifier(ReadableWidth())
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .ytpSheetBackground(Theme.bg)
                    .preferredColorScheme(.dark)
            case .audioEffects:
                AudioEffectsSheet()
                    .modifier(ReadableWidth())
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .ytpSheetBackground(Theme.bg2)
                    .preferredColorScheme(.dark)
            case .sleepTimer:
                SleepTimerSheet(timer: AppEnvironment.shared.player.sleepTimer)
                    .modifier(ReadableWidth())
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .ytpSheetBackground(Theme.bg2)
                    .preferredColorScheme(.dark)
            case .connectDevices:
                ConnectDevicesSheet()
                    .modifier(ReadableWidth())
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .ytpSheetBackground(Theme.bg2)
                    .preferredColorScheme(.dark)
            default:
                Group {
                    switch sheet {
                    case .trackMenu(let t): TrackMenuSheet(track: t)
                    case .playlistPicker(let tracks): PlaylistPickerSheet(tracks: tracks)
                    case .audioSource(let t): AudioSourceSheet(track: t)
                    case .trackInfo(let t): TrackInfoSheet(track: t)
                    case .artwork, .queue, .lyricsShare, .audioEffects, .sleepTimer, .connectDevices: EmptyView()
                    }
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .ytpSheetBackground(Theme.bg2)
                .preferredColorScheme(.dark)
            }
        }
    }
}
#endif
