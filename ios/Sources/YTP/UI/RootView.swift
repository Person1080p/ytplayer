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
            tabRoot(.queue) { QueueView() }
                .tabItem { Label("Queue", systemImage: "list.bullet") }.tag(AppModel.Tab.queue)
            tabRoot(.library) { LibraryView() }
                .tabItem { Label("Library", systemImage: "books.vertical") }.tag(AppModel.Tab.library)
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
                .modifier(TabStatusBarBackdrop(enabled: tab != .home))   // Home applies its own
                .routeDestinations()
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { MiniPlayerBar() }
        .id(model.profileGeneration)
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
        }
    }

    /// The global track menu / picker / audio source sheets (spec-ui 1.4, 4.10). Presented from the root, or from
    /// Now Playing while it covers the root.
    func appSheets() -> some View { modifier(AppSheets()) }
}

private struct AppSheets: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.sheet(item: Binding(
            get: { model.sheet },
            set: { if $0 == nil { model.sheet = nil } }
        )) { sheet in
            Group {
                switch sheet {
                case .trackMenu(let t): TrackMenuSheet(track: t)
                case .playlistPicker(let tracks): PlaylistPickerSheet(tracks: tracks)
                case .audioSource(let t): AudioSourceSheet(track: t)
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
#endif
