#if os(iOS)
import Foundation
import Observation
import UIKit
import YTPCore
import YTPData
import YTPYouTube

/// Which global sheet is open. One sheet at a time, so "menu → picker" is a content swap (spec-ui 4.10).
enum AppSheet: Identifiable, Equatable {
    case trackMenu(Track)
    case playlistPicker([Track])
    case audioSource(Track)
    case artwork(Track)
    case trackInfo(Track)
    case lyricsShare(Track)
    case audioEffects
    case sleepTimer
    case connectDevices
    /// Up next / history (Now Playing button, mini player long-press, `ytp://queue`).
    case queue

    var id: String {
        switch self {
        case .trackMenu(let t): return "menu-\(t.videoId)"
        case .playlistPicker: return "picker"
        case .audioSource(let t): return "source-\(t.videoId)"
        case .artwork(let t): return "artwork-\(t.videoId)"
        case .trackInfo(let t): return "info-\(t.videoId)"
        case .lyricsShare(let t): return "lyrics-share-\(t.videoId)"
        case .audioEffects: return "audio-effects"
        case .sleepTimer: return "sleep-timer"
        case .connectDevices: return "connect-devices"
        case .queue: return "queue"
        }
    }
}

struct SearchRequest: Equatable {
    var q: String
    var tab: String?
    var stamp = UUID()
}

/// Global UI state (web `store.ts` minus the player fields, which live in `PlayerEngine`): toast, sheets,
/// liked ids, missing ids, status, per-tab navigation, profile remount id.
@MainActor
@Observable
final class AppModel {
    enum Tab: Hashable, CaseIterable { case home, search, library, playlists, settings }

    var tab: Tab = .home
    /// The Queue sheet, presented through the one global sheet (`sheet == .queue`) so it never races a sibling
    /// `.sheet` modifier. Opens over Now Playing without closing it.
    var showQueue: Bool {
        get { sheet == .queue }
        set {
            if newValue { openQueue() } else if sheet == .queue { sheet = nil }
        }
    }
    var paths: [Tab: [Route]] = [:]
    var toast: String?
    /// Resting state of Now Playing. The live drag position lives in `NowPlayingPanel` (not here), so a drag
    /// frame does not invalidate every view observing the app model.
    var nowPlayingOpen = false
    var sheet: AppSheet?
    var likedIDs: Set<String> = []
    var missing: Set<String> = []
    var status = AppStatus()
    var statusLoaded = false
    /// Bumped when the listener profile changes so every tab remounts and refetches.
    var profileGeneration = 0
    /// Bumped when an import finishes or the library changes, so Library refetches.
    var libraryTick = 0
    var searchRequest: SearchRequest?
    var libraryImportOpen = false
    var settingsAnchor: String?
    var showSignIn = false
    var safariURL: URL?
    /// Track awaiting confirmation before clearing the queue to start a song radio.
    var pendingRadioConfirmation: Track?
    /// The Spotify playlist whose Chosic export the app is waiting for (a CSV opened with YTP fills it in).
    var awaitingSpotifyExport: String?
    /// Bumped when an opened CSV filled in a Spotify playlist, so its screen reloads.
    var spotifyExportTick = 0
    /// Bumped when scrobble-service playlists or settings change, so Playlists & Settings refresh.
    var scrobbleTick = 0
    /// Bumped when a manual artwork override is set or cleared, so every `CoverView` refreshes live.
    var artworkVersion = 0

    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private(set) weak var environment: AppEnvironment?

    var prefs: Prefs { status.prefs }
    var youtubeOn: Bool { status.prefs.youtubeEnabled }

    // MARK: Lifecycle

    func attach(environment: AppEnvironment) {
        guard self.environment == nil else { return }
        self.environment = environment
        let stream = environment.changes.changes()
        listener = Task { [weak self] in
            for await change in stream { self?.apply(change) }
        }
        Task { [weak self] in
            await self?.loadLibraryIDs()
            await self?.refreshStatus()
            self?.missing = environment.data.missing.all()
        }
    }

    private func apply(_ change: DataChange) {
        switch change {
        case .missing(let ids): missing = ids
        case .liked:
            libraryTick += 1
            Task { await loadLibraryIDs() }
        case .importJobs:
            libraryTick += 1
            Task { await loadLibraryIDs() }
        case .profile(let info):
            status.profile = info
            profileGeneration += 1
            paths = [:]
            Task { await loadLibraryIDs(); await refreshStatus() }
        case .prefs(let p): status.prefs = p
        case .devicePrefs(let d): status.device = d
        case .youtubeAuth(let a): status.ytmusic = a; scheduleStatusRefresh()
        case .plex, .jellyfin, .audioCache: scheduleStatusRefresh()
        case .lastfm, .scrobblePlaylists: scrobbleTick += 1; scheduleStatusRefresh()
        case .folder(let f): status.folder = f
        case .artwork: artworkVersion += 1
        default: break
        }
    }

    private func scheduleStatusRefresh() {
        statusTask?.cancel()
        statusTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            await self?.refreshStatus()
        }
    }

    func loadLibraryIDs() async {
        guard let env = environment else { return }
        likedIDs = await env.data.library.likedIDs()
    }

    /// Assembles `AppStatus` from the services (there is no server to ask).
    func refreshStatus() async {
        guard let env = environment else { return }
        let data = env.data
        var s = AppStatus()
        s.ytmusic = await env.youtube.auth.state()
        s.plex = await data.plex.info()
        s.jellyfin = await data.jellyfin.info()
        s.lastfm = await data.lastfm.info()
        s.folder = await env.folder.state()
        s.deezerUserId = data.settings.deezerUserId()
        s.prefs = data.settings.prefs()
        s.device = data.settings.devicePrefs()
        s.audioCache = await env.audioCache.stats()
        s.profile = await data.profiles.info()
        let info = Bundle.main.infoDictionary ?? [:]
        s.version = BuildVersion(version: info["CFBundleShortVersionString"] as? String ?? "1.0.0",
                                 build: info["CFBundleVersion"] as? String ?? "1",
                                 commit: info["YTPCommit"] as? String,
                                 builtAt: (info["YTPBuiltAt"] as? NSNumber)?.intValue)
        status = s
        statusLoaded = true
    }

    // MARK: Toast

    /// One toast at a time, 2.8 s, replaced by a newer one.
    func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    func showError(_ error: Error) {
        guard let f = LoadFailure.from(error) else { return }
        showToast(f.message)
    }

    // MARK: Sheets

    func openMenu(_ track: Track) { sheet = .trackMenu(track) }
    func openPicker(_ tracks: [Track]) { sheet = .playlistPicker(tracks) }
    func openAudioSource(_ track: Track) { sheet = .audioSource(track) }
    func openArtwork(_ track: Track) { sheet = .artwork(track) }
    func closeSheet() { sheet = nil }
    /// Opens the queue sheet every time: if `.queue` is somehow still set (a dismissal that did not reach the
    /// binding), setting it again would be a no-op, so it is cleared first and set on the next turn.
    func openQueue() {
        guard sheet == .queue else { sheet = .queue; return }
        sheet = nil
        Task { @MainActor in self.sheet = .queue }
    }

    // MARK: Navigation

    func push(_ route: Route, on tab: Tab? = nil) {
        let t = tab ?? self.tab
        paths[t, default: []].append(route)
        if tab != nil { self.tab = t }
    }

    func replaceTop(with route: Route, on tab: Tab? = nil) {
        let t = tab ?? self.tab
        var p = paths[t] ?? []
        if p.isEmpty { p = [route] } else { p[p.count - 1] = route }
        paths[t] = p
    }

    func popToRoot(_ tab: Tab) { paths[tab] = [] }

    func goToArtist(named name: String) {
        nowPlayingOpen = false
        sheet = nil
        push(.artistByName(Format.firstArtist(name)))
    }

    func goToAlbum(named album: String, artist: String) {
        nowPlayingOpen = false
        sheet = nil
        let q = artist.isEmpty ? album : "\(album) \(Format.firstArtist(artist))"
        openSearch(q: q, tab: "albums")
    }

    func openTrackInfo(_ track: Track) { sheet = .trackInfo(track) }
    func openLyricsShare(_ track: Track) { sheet = .lyricsShare(track) }
    func openAudioEffects() { sheet = .audioEffects }
    func openSleepTimer() { sheet = .sleepTimer }
    func openConnectDevices() { sheet = .connectDevices }

    func requestStartRadio(from track: Track) {
        if sheet != nil {
            sheet = nil
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                self?.pendingRadioConfirmation = track
            }
        } else {
            pendingRadioConfirmation = track
        }
    }

    func openSearch(q: String, tab: String? = nil) {
        searchRequest = SearchRequest(q: q, tab: tab)
        self.tab = .search
    }

    func handle(url: URL) {
        if url.isFileURL {
            openFile(url)
            return
        }
        guard let action = DeepLink.parse(url) else { return }
        run(action)
    }

    /// A file opened with YTP (Share → YTP, Files → Open in): a CSV while a Spotify playlist waits for its Chosic
    /// export fills that playlist in; anything else is imported into the library like Library → Import → Choose file.
    func openFile(_ url: URL) {
        guard let env = environment else { return }
        if url.pathExtension.lowercased() == BackupFormat.fileExtension {
            BackupRestoreCoordinator.shared.begin(url: url)
            return
        }
        let file: DocumentPicker.PickedFile
        do { file = try DocumentPicker.read(url) } catch {
            showError(error)
            return
        }
        if let id = awaitingSpotifyExport, url.pathExtension.lowercased() == "csv" {
            Task {
                do {
                    let p = try await env.data.playlists.applySpotifyExport(id: id, csv: String(decoding: file.data, as: UTF8.self))
                    awaitingSpotifyExport = nil
                    spotifyExportTick += 1
                    showToast("Loaded all \(p.tracks.count) songs from the export")
                } catch { showError(error) }
            }
            return
        }
        Task {
            do {
                _ = try await env.data.imports.importFile(file.data, name: file.name, provider: ImportProvider.file, lazy: true)
                showToast("\(file.name) import started")
                tab = .library
                libraryTick += 1
            } catch { showError(error) }
        }
    }

    func run(_ action: DeepLinkAction) {
        switch action {
        case .tab(let t): tab = t
        case .queue: openQueue()
        case .nowPlaying:
            if environment?.player.queue.current != nil {
                nowPlayingOpen = true
            } else {
                tab = .home
            }
        case .push(let t, let route):
            tab = t
            paths[t, default: []].append(route)
        case .search(let q, let tabName): openSearch(q: q, tab: tabName)
        case .library(let open):
            tab = .library
            libraryImportOpen = open
        case .settings(let anchor, let lastfm):
            tab = .settings
            settingsAnchor = anchor
            if lastfm == "connected" { showToast("Last.fm connected") }
            if lastfm == "error" { showToast("Last.fm connection failed") }
        case .playVideo(let id, _):
            guard let env = environment else { return }
            Task {
                do {
                    let track = try await env.data.music.track(videoId: id)
                    await env.player.playRadio(from: track)
                } catch { showError(error) }
            }
        case .lastfmToken(let token):
            guard let env = environment else { return }
            Task {
                do {
                    let user = try await env.data.lastfm.completeAuth(token: token)
                    showToast("Last.fm connected as \(user)")
                    await refreshStatus()
                } catch { showToast("Login failed: \(YTPError.wrap(error).message)") }
            }
        }
    }

    // MARK: Library hearts

    /// Optimistic like/unlike (spec-ui 3.6). Returns the resulting state, nil on failure.
    @discardableResult
    func setLiked(_ track: Track, liked: Bool) async -> LikedState? {
        guard let env = environment else { return nil }
        if liked { likedIDs.insert(track.videoId) } else { likedIDs.remove(track.videoId) }
        do {
            let state = try await env.data.library.setLiked(track, liked: liked)
            if state.inLibrary { likedIDs.insert(track.videoId) } else { likedIDs.remove(track.videoId) }
            showToast(liked ? "Added to your library" : "Removed from your library")
            return state
        } catch {
            if liked { likedIDs.remove(track.videoId) } else { likedIDs.insert(track.videoId) }
            showError(error)
            return nil
        }
    }

    // MARK: Prefs

    /// Optimistic prefs save, reverted with a toast on failure.
    func updatePrefs(_ change: (inout Prefs) -> Void) {
        guard let env = environment else { return }
        let old = status.prefs
        var new = old
        change(&new)
        status.prefs = new
        do { status.prefs = try env.data.settings.update(new) } catch {
            status.prefs = old
            showError(error)
        }
    }

    func updateDevice(_ change: (inout DevicePrefs) -> Void) {
        guard let env = environment else { return }
        var d = status.device
        change(&d)
        status.device = env.data.settings.update(d)
    }
}
#endif
