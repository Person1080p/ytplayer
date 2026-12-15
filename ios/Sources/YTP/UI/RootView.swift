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

    var body: some View {
        @Bindable var model = model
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
        .modifier(SystemMiniPlayerAccessory())
        .ytpTabBarChrome()
        .background(Theme.bg.ignoresSafeArea())
        .overlay { NowPlayingHost() }
        .environment(nowPlayingPanel)
        .overlay(alignment: .bottom) { ToastView() }
        .fullScreenCover(isPresented: $model.showSignIn) { GoogleSignInSheet() }
        .appSheets()
        .sheet(item: $model.safariURL) { url in SafariView(url: url).ignoresSafeArea() }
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
                .background(Theme.bg.ignoresSafeArea())
                .modifier(TabStatusBarBackdrop(enabled: tab == .search))   // Home applies its own; Library/Playlists/Settings have a large-title nav bar
                .modifier(MiniPlayerClearance())
                .routeDestinations()
        }
        .modifier(TabCrossFade(selected: model.tab == tab))
        // Before iOS 26.1 the mini player floats above the tab bar. A `.safeAreaInset` on the NavigationStack did
        // not reach the scroll views on device (Home's last row and the artist bio stayed under the bar), so instead
        // every page, root and pushed, reserves the room itself via `MiniPlayerClearance`. On iOS 26.1+ it is the
        // system tab bar accessory (see `SystemMiniPlayerAccessory`), which the system makes room for.
        .overlay(alignment: .bottom) {
            if !MiniPlayerHost.usesSystemAccessory { MiniPlayerBar(active: model.tab == tab) }
        }
        .animation(Motion.resolved(Motion.smooth, reduceMotion: reduceMotion), value: player.queue.current == nil)
        .id(model.profileGeneration)
    }
}

/// Empty room at the bottom of a page for the floating mini player (its height plus its bottom padding and a gap),
/// only while something is loaded. Applied inside the NavigationStack to every root and pushed page. Nothing on
/// iOS 26.1+, where the mini player is the system tab bar accessory and the system insets the pages for it.
struct MiniPlayerClearance: ViewModifier {
    @Environment(PlayerEngine.self) private var player
    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if player.queue.current != nil, !MiniPlayerHost.usesSystemAccessory {
                Color.clear.frame(height: Metrics.miniHeight + 12)
            }
        }
    }
}

/// iOS 26.1+: the mini player as the system tab bar accessory, shown only while something is loaded.
private struct SystemMiniPlayerAccessory: ViewModifier {
    @Environment(PlayerEngine.self) private var player
    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: player.queue.current != nil) { MiniPlayerAccessory() }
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

    var body: some View {
        let top = model.nowPlayingOpen
        ZStack {
            if let toast = model.toast {
                Text(toast)
                    .font(.ytp(15, .semibold)).foregroundStyle(Theme.text).multilineTextAlignment(.center)
                    .padding(.vertical, 12).padding(.horizontal, 20)
                    .glassSurface(Capsule())
                    .frame(maxWidth: UIScreen.main.bounds.width * 0.9)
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
        let tabBar: CGFloat = 49
        guard player.queue.current != nil else { return tabBar + 18 }
        if MiniPlayerHost.usesSystemAccessory { return tabBar + Metrics.accessoryHeight + 8 + 16 }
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
                case .settings(let page): SettingsPageView(page: page)
                }
            }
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
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .ytpSheetBackground(Theme.bg)
                    .preferredColorScheme(.dark)
            default:
                Group {
                    switch sheet {
                    case .trackMenu(let t): TrackMenuSheet(track: t)
                    case .playlistPicker(let tracks): PlaylistPickerSheet(tracks: tracks)
                    case .audioSource(let t): AudioSourceSheet(track: t)
                    case .queue: EmptyView()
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
