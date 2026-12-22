#if os(iOS)
import SwiftUI
import YTPCore

/// "Change match" / "Find match" (spec-ui 4.3).
struct MatchSheet: View {
    let entry: LikedEntry
    let onDone: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(\.dismiss) private var dismiss

    @State private var tab: AudioSourceTabs.Tab?
    @State private var query = ""
    @State private var results: [Track] = []
    @State private var searching = false
    @State private var searched = false
    @State private var error: String?

    private var tabs: [AudioSourceTabs.Tab] {
        var out: [AudioSourceTabs.Tab] = []
        for pref in model.prefs.sources {
            switch pref.id {
            case .youtube: if model.youtubeOn { out.append(.youtube) }
            default:
                if let lib = LibrarySourceId.allCases.first(where: { $0.sourceId == pref.id }), model.status.isConnected(pref.id), pref.on { out.append(.library(lib)) }
            }
        }
        // YouTube first when present, else the first library (spec default).
        if let i = out.firstIndex(of: .youtube) { out.swapAt(0, i) }
        return out
    }
    private var active: AudioSourceTabs.Tab? { tab ?? tabs.first }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(entry.track == nil ? "Find match" : "Change match").font(.ytp(18, .bold)).foregroundStyle(Theme.text)
                Text("For \(entry.title) by \(entry.artist)\(entry.album.map { " · \($0)" } ?? "") (\(ImportProvider.displayName(entry.provider)))")
                    .font(.ytp(13)).foregroundStyle(Theme.muted)
                if tabs.isEmpty {
                    MutedText("Turn on YouTube or connect a library (Plex, Jellyfin or a music folder) in Settings → Audio sources to find a match.", size: 14)
                } else {
                    if tabs.count > 1, let a = active {
                        SegmentedTabs(items: tabs.map { ($0, $0.label) }, selection: Binding(
                            get: { a },
                            set: { switchTab(to: $0) }
                        ))
                    }
                    if case .library(let lib) = active { Text(libraryExplain(lib)).font(.ytp(13)).foregroundStyle(Theme.muted) }
                    HStack(spacing: 8) {
                        TextField("", text: $query).ytpField().submitLabel(.search).onSubmit { Task { await search() } }
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Search") { Task { await search() } }.buttonStyle(.pill(small: true)).disabled(searching)
                    }
                    if let error { ErrorLine(error) }
                    if searching { Spinner() }
                    ForEach(results, id: \.videoId) { t in
                        HStack(spacing: 12) {
                            Button { preview(t) } label: {
                                HStack(spacing: 12) {
                                    CoverView(src: t.thumbnail, size: 44)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(t.title).font(.ytp(15, .medium)).foregroundStyle(Theme.text).lineLimit(1)
                                        Text([t.artist, t.album, Format.time(t.duration)].compactMap { $0 }.joined(separator: " · "))
                                            .font(.ytp(12)).foregroundStyle(Theme.muted).lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                            }.buttonStyle(.plain)
                            if t.videoId == entry.track?.videoId { Text("current").font(.ytp(12)).foregroundStyle(Theme.muted) }
                            else { Button("Use this") { Task { await use(t) } }.buttonStyle(.pill(small: true)) }
                        }
                    }
                    if searched && results.isEmpty && !searching {
                        MutedText(isLibrary ? "Nothing in \(libName) for that — try a shorter search (just the title)." : "No results — try a different search.", size: 14)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 20)
        }
        .task(id: active) {
            if query.isEmpty {
                query = isLibrary ? entry.title : defaultYouTubeQuery
            }
            results = []
            searched = false
            error = nil
            await search()
        }
    }

    private var defaultYouTubeQuery: String { "\(entry.artist) \(entry.title)" }
    /// A match to keep when a library track is chosen (YouTube or deferred song, not library-only).
    private var keepTrack: Track? {
        guard let t = entry.track, !MediaID.isLibraryOnlyId(t.videoId) else { return nil }
        return t
    }
    private var isLibrary: Bool { if case .library = active { return true } else { return false } }
    private var libName: String { if case .library(let l) = active { return l.name } else { return "" } }

    private func libraryExplain(_ lib: LibrarySourceId) -> String {
        let n = lib.name
        return keepTrack != nil
            ? "Plays the \(n) file you pick, in the order set in Settings → Audio sources. The current match stays for radio and as a fallback."
            : "Adds the song from \(n). It only plays while \(n) is reachable."
    }

    private func switchTab(to next: AudioSourceTabs.Tab) {
        // Preserve user-edited query when switching tabs; only swap between defaults.
        if case .library = next, query == defaultYouTubeQuery {
            query = entry.title
        } else if case .youtube = next, query == entry.title {
            query = defaultYouTubeQuery
        }
        tab = next
    }

    private func search() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard let a = active, !q.isEmpty else { return }
        searching = true
        error = nil
        let data = AppEnvironment.shared.data
        do {
            switch a {
            case .youtube: results = try await data.music.searchSongs(q, limit: 15)
            case .library(let lib):
                results = try await data.librarySources.first(where: { $0.id == lib })?.search(q, limit: 20) ?? []
            }
        } catch let e { results = []; self.error = LoadFailure.from(e)?.message }
        searched = true
        searching = false
    }

    private func preview(_ t: Track) {
        Task { if MediaID.isLibraryOnlyId(t.videoId) || MediaID.isLocalId(t.videoId) { await player.play(tracks: [t], startingAt: 0) } else { await player.playRadio(from: t) } }
    }

    private func use(_ t: Track) async {
        let data = AppEnvironment.shared.data
        do {
            if case .library(let lib) = active, let itemId = MediaID.libraryItem(t.videoId)?.itemId,
               let own = keepTrack, let src = data.librarySources.first(where: { $0.id == lib }) {
                _ = try await src.setMatch(videoId: own.videoId, itemId: itemId)
                model.showToast("“\(entry.title)” will play from \(lib.name)")
            } else {
                try await data.library.matchEntry(id: entry.id, to: t)
                var msg = "Matched to “\(t.title)”"
                if case .library(let lib) = active { msg += " in \(lib.name)" }
                model.showToast(msg)
            }
            await model.loadLibraryIDs()
            onDone()
            dismiss()
        } catch { self.error = YTPError.wrap(error).message }
    }
}
#endif
