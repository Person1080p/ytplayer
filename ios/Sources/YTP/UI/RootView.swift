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
        .toolbarBackground(Theme.tabBar.opacity(0.96), for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
        .toolbarColorScheme(.dark, for: .tabBar)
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
        // The mini player floats above the tab bar. A `.safeAreaInset` on the NavigationStack did not reach the
        // scroll views on device (Home's last row and the artist bio stayed under the bar), so instead every page,
        // root and pushed, reserves the room itself via `MiniPlayerClearance`.
        .overlay(alignment: .bottom) { MiniPlayerBar() }
        .id(model.profileGeneration)
    }
}

/// Empty room at the bottom of a page for the floating mini player (its height plus its bottom padding and a gap),
/// only while something is loaded. Applied inside the NavigationStack to every root and pushed page.
struct MiniPlayerClearance: ViewModifier {
    @Environment(PlayerEngine.self) private var player
    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if player.queue.current != nil { Color.clear.frame(height: Metrics.miniHeight + 12) }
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

struct ToastView: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        ZStack {
            if let toast = model.toast {
                Text(toast)
                    .font(.ytp(15, .medium)).foregroundStyle(Theme.bg).multilineTextAlignment(.center)
                    .padding(.vertical, 10).padding(.horizontal, 18)
                    .background(Capsule().fill(Theme.text))
                    .frame(maxWidth: UIScreen.main.bounds.width * 0.9)
                    .padding(.bottom, 49 + (player.queue.current != nil ? Metrics.miniHeight + 6 : 0) + 18)
                    .transition(.opacity)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.2), value: model.toast)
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
            set: { if $0 == nil { model.sheet = nil } }
        )) { sheet in
            switch sheet {
            case .queue:
                QueueSheet()
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(Theme.bg)
                    .presentationCornerRadius(18)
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
                .presentationBackground(Theme.bg2)
                .presentationCornerRadius(18)
                .preferredColorScheme(.dark)
            }
        }
    }
}
#endif
