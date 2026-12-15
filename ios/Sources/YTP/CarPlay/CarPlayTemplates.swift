#if os(iOS)
import CarPlay
import UIKit
import YTPCore
import YTPData

/// The CarPlay UI (ARCHITECTURE §8): a `CPTabBarTemplate` with Home / Library / Playlists / Queue list templates,
/// track lists pushed for playlists and albums, artwork loaded asynchronously, the playing track marked, refreshed on
/// queue / library / playlist changes, errors as `CPAlertTemplate`s. It talks only to `AppEnvironment`.
@MainActor
final class CarPlayController {
    let interface: CPInterfaceController
    let env: AppEnvironment
    private var player: PlayerEngine { env.player }
    private let nowPlaying: CarPlayNowPlaying
    private var tabBar: CPTabBarTemplate?
    private let home = CPListTemplate(title: "Home", sections: [])
    private let library = CPListTemplate(title: "Library", sections: [])
    private let playlists = CPListTemplate(title: "Playlists", sections: [])
    private let queueTab = CPListTemplate(title: "Queue", sections: [])
    private var pushedQueue: CPListTemplate?
    /// Every list item showing a track, for `isPlaying` updates. Weak: rows of replaced or popped lists go away.
    private struct TrackRef {
        weak var item: CPListItem?
        let videoId: String
    }
    private var trackItems: [TrackRef] = []
    private var listener: Task<Void, Never>?
    private var observer: Task<Void, Never>?
    private var lastCurrent: String?
    private var lastQueueVersion = -1
    private var lastPhase: PlaybackPhase?

    init(interfaceController: CPInterfaceController, environment: AppEnvironment) {
        interface = interfaceController
        env = environment
        nowPlaying = CarPlayNowPlaying(player: environment.player)
    }

    private var maxItems: Int { max(1, CPListTemplate.maximumItemCount) }
    private var maxSections: Int { max(1, CPListTemplate.maximumSectionCount) }

    func connect() {
        home.tabTitle = "Home"
        home.tabImage = UIImage(systemName: "house.fill")
        home.emptyViewTitleVariants = ["Loading…"]
        library.tabTitle = "Library"
        library.tabImage = UIImage(systemName: "heart.fill")
        library.emptyViewTitleVariants = ["Songs you ♥ show up here"]
        playlists.tabTitle = "Playlists"
        playlists.tabImage = UIImage(systemName: "music.note.list")
        playlists.emptyViewTitleVariants = ["No playlists yet"]
        queueTab.tabTitle = "Queue"
        queueTab.tabImage = UIImage(systemName: "list.bullet")
        queueTab.emptyViewTitleVariants = ["The queue is empty"]
        let bar = CPTabBarTemplate(templates: [home, library, playlists, queueTab])
        tabBar = bar
        interface.setRootTemplate(bar, animated: false, completion: nil)
        nowPlaying.onUpNext = { [weak self] in self?.showQueue() }
        nowPlaying.attach()

        Task { await loadHome() }
        Task { await loadLibrary() }
        Task { await loadPlaylists() }
        rebuildQueue()

        let stream = env.changes.changes()
        listener = Task { [weak self] in
            for await change in stream {
                guard let self else { return }
                switch change {
                case .queue: self.queueChanged()
                case .liked: await self.loadLibrary()
                case .playlists, .linkedPlaylists, .spotifyPlaylists: await self.loadPlaylists()
                case .prefs, .youtubeAuth, .profile, .folder: await self.loadHome()
                default: break
                }
                self.nowPlaying.refresh()
            }
        }
        // The player's like state / current track change without a broadcast: poll lightly.
        observer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                self.nowPlaying.refresh()
                self.queueChanged()
                self.phaseChanged()
            }
        }
    }

    func disconnect() {
        listener?.cancel()
        observer?.cancel()
        nowPlaying.detach()
        trackItems = []
    }

    // MARK: tabs

    private func loadHome() async {
        var sections: [CPListSection] = []
        do {
            let feed = try await env.data.music.home(refresh: false)
            for shelf in feed.shelves where !shelf.items.isEmpty {
                sections.append(CPListSection(items: shelf.items.prefix(maxItems).map { homeRow($0, shelf: shelf) }, header: shelf.title, sectionIndexTitle: nil))
            }
        } catch {
            let e = YTPError.wrap(error)
            if e != .cancelled {
                home.emptyViewTitleVariants = [e.isOffline ? "You're offline" : "Home isn't available"]
                home.emptyViewSubtitleVariants = [e.message]
            }
        }
        let folderRows = env.data.folder.randomRows(20).filter(\.playable)
        if !folderRows.isEmpty {
            let tracks = folderRows.map { FolderLibraryTrack.track($0) }
            let rows = tracks.enumerated().map { i, t in trackRow(t) { [weak self] in self?.play(tracks, at: i) } }
            sections.append(CPListSection(items: Array(rows.prefix(maxItems)), header: "From your music folder", sectionIndexTitle: nil))
        }
        home.updateSections(Array(sections.prefix(maxSections)))
    }

    private func homeRow(_ item: HomeItem, shelf: Shelf) -> CPListItem {
        switch item.kind {
        case .song, .video:
            let songs = shelf.items.compactMap { $0.track ?? ($0.videoId.map { Track(videoId: $0, title: item.title, artist: item.subtitle, thumbnail: item.thumbnail) }) }
            let track = item.track ?? Track(videoId: item.videoId ?? "", title: item.title, artist: item.subtitle, thumbnail: item.thumbnail)
            let index = songs.firstIndex(where: { $0.videoId == track.videoId }) ?? 0
            return trackRow(track) { [weak self] in self?.play(songs.isEmpty ? [track] : songs, at: index) }
        case .playlist, .album:
            let row = CPListItem(text: item.title, detailText: item.subtitle)
            row.accessoryType = .disclosureIndicator
            loadImage(item.thumbnail, into: row, track: item.track)
            let id = item.playlistId ?? item.browseId
            row.handler = { [weak self] _, done in
                MainActor.assumeIsolated {
                    guard let self, let id else { done(); return }
                    self.pushTracks(title: item.title) { try await self.env.data.music.playlist(id: id) }
                    done()
                }
            }
            return row
        case .artist:
            let row = CPListItem(text: item.title, detailText: item.subtitle)
            row.accessoryType = .disclosureIndicator
            loadImage(item.thumbnail, into: row, track: item.track)
            let id = item.browseId
            row.handler = { [weak self] _, done in
                MainActor.assumeIsolated {
                    guard let self, let id else { done(); return }
                    self.pushTracks(title: item.title) { try await self.env.data.music.artist(id: id).topSongs }
                    done()
                }
            }
            return row
        }
    }

    private func loadLibrary() async {
        let entries = (try? await env.data.library.liked(LikedFilter())) ?? []
        let tracks = entries.compactMap(\.track).filter { !env.model.missing.contains($0.videoId) }
        guard !tracks.isEmpty else {
            library.updateSections([])
            return
        }
        let playAll = CPListItem(text: "Play all", detailText: "\(tracks.count) songs", image: UIImage(systemName: "play.fill"))
        playAll.handler = { [weak self] _, done in
            MainActor.assumeIsolated { self?.play(tracks, at: 0); done() }
        }
        let shuffle = CPListItem(text: "Shuffle", detailText: nil, image: UIImage(systemName: "shuffle"))
        shuffle.handler = { [weak self] _, done in
            MainActor.assumeIsolated { self?.play(tracks.shuffled(), at: 0); done() }
        }
        let limit = max(0, maxItems - 2)
        let rows = tracks.prefix(limit).enumerated().map { i, t in trackRow(t) { [weak self] in self?.play(tracks, at: i) } }
        library.updateSections([CPListSection(items: [playAll, shuffle] + rows)])
    }

    private func loadPlaylists() async {
        var sections: [CPListSection] = []
        let mine = (try? await env.data.playlists.list()) ?? []
        if !mine.isEmpty {
            let rows = mine.prefix(maxItems).map { p -> CPListItem in
                let row = CPListItem(text: p.name, detailText: p.count == 1 ? "1 song" : "\(p.count) songs")
                row.accessoryType = .disclosureIndicator
                loadImage(p.thumbnail, into: row)
                row.handler = { [weak self] _, done in
                    MainActor.assumeIsolated {
                        guard let self else { done(); return }
                        self.pushTracks(title: p.name) { try await self.env.data.playlists.playlist(id: p.id).tracks }
                        done()
                    }
                }
                return row
            }
            sections.append(CPListSection(items: Array(rows), header: "Your playlists", sectionIndexTitle: nil))
        }
        let linked = (try? await env.data.playlists.linked()) ?? []
        if !linked.isEmpty {
            let rows = linked.prefix(maxItems).map { p -> CPListItem in
                let row = CPListItem(text: p.title, detailText: p.subtitle)
                row.accessoryType = .disclosureIndicator
                loadImage(p.thumbnail, into: row)
                row.handler = { [weak self] _, done in
                    MainActor.assumeIsolated {
                        guard let self else { done(); return }
                        self.pushTracks(title: p.title) { try await self.env.data.music.playlist(id: p.id) }
                        done()
                    }
                }
                return row
            }
            sections.append(CPListSection(items: Array(rows), header: "From YouTube Music", sectionIndexTitle: nil))
        }
        let spotify = (try? await env.data.playlists.spotifyPlaylists()) ?? []
        if !spotify.isEmpty {
            let rows = spotify.prefix(maxItems).map { p -> CPListItem in
                let row = CPListItem(text: p.name, detailText: p.owner.map { "Spotify · \($0)" } ?? "Spotify")
                row.accessoryType = .disclosureIndicator
                loadImage(p.thumbnail, into: row)
                row.handler = { [weak self] _, done in
                    MainActor.assumeIsolated {
                        guard let self else { done(); return }
                        self.pushTracks(title: p.name) { try await self.env.data.playlists.spotifyPlaylist(id: p.id, refresh: false).tracks }
                        done()
                    }
                }
                return row
            }
            sections.append(CPListSection(items: Array(rows), header: "Spotify", sectionIndexTitle: nil))
        }
        playlists.updateSections(Array(sections.prefix(maxSections)))
    }

    // MARK: queue

    private func queueChanged() {
        let q = player.queue
        let current = q.current?.track.videoId
        if current != lastCurrent {
            lastCurrent = current
            trackItems.removeAll { $0.item == nil }
            for entry in trackItems { entry.item?.isPlaying = entry.videoId == current }
        }
        if q.version != lastQueueVersion { rebuildQueue() }
    }

    private func queueSections() -> [CPListSection] {
        let q = player.queue
        guard let cur = q.current else { return [] }
        var sections: [CPListSection] = []
        let nowRow = queueRow(cur.track, index: q.index)
        nowRow.isPlaying = true
        sections.append(CPListSection(items: [nowRow], header: "Now playing", sectionIndexTitle: nil))
        let upcoming = q.items.enumerated().filter { $0.offset > q.index }
        let manual = upcoming.filter { !$0.element.auto }.prefix(maxItems)
        let auto = upcoming.filter { $0.element.auto }.prefix(maxItems)
        if !manual.isEmpty {
            sections.append(CPListSection(items: manual.map { queueRow($0.element.track, index: $0.offset) }, header: "Up next", sectionIndexTitle: nil))
        }
        if !auto.isEmpty {
            sections.append(CPListSection(items: auto.map { queueRow($0.element.track, index: $0.offset) },
                                          header: "Autoplay", sectionIndexTitle: nil))
        }
        return Array(sections.prefix(maxSections))
    }

    private func rebuildQueue() {
        lastQueueVersion = player.queue.version
        trackItems.removeAll { $0.item == nil }
        queueTab.updateSections(queueSections())
        pushedQueue?.updateSections(queueSections())
    }

    private func queueRow(_ track: Track, index: Int) -> CPListItem {
        let row = CPListItem(text: track.title, detailText: track.artist)
        row.userInfo = "queue"
        loadImage(track.thumbnail, into: row, track: track)
        row.handler = { [weak self] _, done in
            MainActor.assumeIsolated {
                guard let self else { done(); return }
                Task { await self.player.jump(toIndex: index) }
                self.showNowPlaying()
                done()
            }
        }
        return row
    }

    /// Up Next on the Now Playing screen.
    private func showQueue() {
        let t = CPListTemplate(title: "Queue", sections: queueSections())
        t.emptyViewTitleVariants = ["The queue is empty"]
        pushedQueue = t
        interface.pushTemplate(t, animated: true, completion: nil)
    }

    // MARK: rows and navigation

    private func trackRow(_ track: Track, action: @escaping @MainActor () -> Void) -> CPListItem {
        let row = CPListItem(text: track.title, detailText: [track.artist, track.album].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
        row.isPlaying = player.queue.current?.track.videoId == track.videoId
        loadImage(track.thumbnail, into: row, track: track)
        row.handler = { _, done in
            MainActor.assumeIsolated {
                action()
                done()
            }
        }
        trackItems.append(TrackRef(item: row, videoId: track.videoId))
        return row
    }

    private func pushTracks(title: String, load: @escaping @MainActor () async throws -> [Track]) {
        let t = CPListTemplate(title: title, sections: [])
        t.emptyViewTitleVariants = ["Loading…"]
        interface.pushTemplate(t, animated: true, completion: nil)
        Task { [weak self] in
            do {
                let tracks = try await load()
                guard let self else { return }
                if tracks.isEmpty {
                    t.emptyViewTitleVariants = ["No songs"]
                    t.updateSections([])
                    return
                }
                let playAll = CPListItem(text: "Play all", detailText: "\(tracks.count) songs", image: UIImage(systemName: "play.fill"))
                playAll.handler = { [weak self] _, done in
                    MainActor.assumeIsolated { self?.play(tracks, at: 0); done() }
                }
                let shuffle = CPListItem(text: "Shuffle", detailText: nil, image: UIImage(systemName: "shuffle"))
                shuffle.handler = { [weak self] _, done in
                    MainActor.assumeIsolated { self?.play(tracks.shuffled(), at: 0); done() }
                }
                let rows = tracks.prefix(max(0, self.maxItems - 2)).enumerated().map { i, track in
                    self.trackRow(track) { [weak self] in self?.play(tracks, at: i) }
                }
                t.updateSections([CPListSection(items: [playAll, shuffle] + rows)])
            } catch {
                let e = YTPError.wrap(error)
                guard e != .cancelled else { return }
                t.emptyViewTitleVariants = [e.isOffline ? "You're offline" : "Couldn't load"]
                t.emptyViewSubtitleVariants = [e.message]
                t.updateSections([])
            }
        }
    }

    private func play(_ tracks: [Track], at index: Int) {
        guard !tracks.isEmpty else { return }
        Task { await player.play(tracks: tracks, startingAt: index) }
        showNowPlaying()
    }

    /// Playback stopped on an error ("No audio source is on…", several songs in a row failing): the phone's toast
    /// isn't visible in the car, so it becomes an alert.
    private func phaseChanged() {
        let phase = player.snapshot.phase
        defer { lastPhase = phase }
        guard phase == .failed, lastPhase != nil, lastPhase != .failed, interface.presentedTemplate == nil else { return }
        showAlert(env.model.toast ?? "This song couldn't play")
    }

    private func showNowPlaying() {
        if interface.topTemplate === CPNowPlayingTemplate.shared { return }
        interface.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
    }

    func showAlert(_ message: String) {
        let ok = CPAlertAction(title: "OK", style: .cancel) { [weak self] _ in
            MainActor.assumeIsolated { self?.interface.dismissTemplate(animated: true, completion: nil) }
        }
        let alert = CPAlertTemplate(titleVariants: [message], actions: [ok])
        interface.presentTemplate(alert, animated: true, completion: nil)
    }

    private func loadImage(_ thumbnail: String?, into row: CPListItem, track: Track? = nil) {
        let artwork = env.data.artwork
        Task { [weak row] in
            if let thumbnail, let url = await artwork.url(for: thumbnail), let image = await ImageCache.shared.image(for: url) {
                row?.setImage(image)
            }
            // Then the album cover from the Artwork sources, when one is found.
            if let track, let cover = await artwork.betterCover(for: track), let url = await artwork.url(for: cover),
               let image = await ImageCache.shared.image(for: url) {
                row?.setImage(image)
            }
        }
    }
}

/// Folder rows as tracks (same shape as the folder library's).
enum FolderLibraryTrack {
    static func track(_ r: FolderFileRow) -> Track {
        Track(videoId: r.id, title: r.title, artist: r.artist, album: r.album, duration: r.duration,
              thumbnail: r.cover == nil ? nil : "ytp-folder://" + r.id)
    }
}
#endif
