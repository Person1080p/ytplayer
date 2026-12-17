#if os(iOS)
import SwiftUI
import YTPCore

@MainActor
@Observable
final class LibraryModel {
    var entries: [LikedEntry] = []
    var jobs: [ImportJob] = []
    var loaded = false
    var failure: LoadFailure?

    func reload(filter: LikedFilter) async {
        do {
            let list = try await AppEnvironment.shared.data.library.liked(filter)
            if Task.isCancelled { return }
            entries = list
            failure = nil
        } catch { if let f = LoadFailure.from(error) { failure = f } }
        loaded = true
    }

    /// Polls every 3 s while a job runs (spec-ui 4.3).
    func pollJobs() async {
        let imports = AppEnvironment.shared.data.imports
        while !Task.isCancelled {
            jobs = await imports.jobs()
            guard jobs.contains(where: { $0.status == .running }) else { break }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
    }

    var recentJobs: [ImportJob] {
        let now = Int(Date().timeIntervalSince1970)
        return jobs.filter { $0.status == .running || now - ($0.finishedAt ?? $0.startedAt) < 600 }
            .filter { $0.provider != ImportProvider.local }
    }
}

private struct FilterKey: Hashable {
    var q: String
    var provider: String?
    var unmatched: Bool
    var tick: Int
}

/// Library: liked tracks and imports (spec-ui 4.3). Large title, `.searchable`, one toolbar menu for the secondary
/// actions; rows are artwork/title/artist with match actions in swipe + context menus.
struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @State private var lib = LibraryModel()
    @State private var importOpen = false
    @State private var query = ""
    @State private var provider: String?
    @State private var unmatchedOnly = false
    @State private var matchEntry: LikedEntry?
    @State private var retrying = false

    private let providers = [ImportProvider.local, ImportProvider.ytmusic, ImportProvider.lastfm, ImportProvider.listenbrainz,
                             ImportProvider.librefm, ImportProvider.customScrobble, ImportProvider.spotify,
                             ImportProvider.deezer, ImportProvider.demus, ImportProvider.file, ImportProvider.lastfmSync,
                             ImportProvider.listenbrainzSync, ImportProvider.librefmSync, ImportProvider.customScrobbleSync]
    private var narrowed: Bool { provider != nil || unmatchedOnly }
    private var filtering: Bool { !query.isEmpty || narrowed }
    private var playable: [Track] {
        lib.entries.compactMap { isUnmatched($0) ? nil : $0.track }
    }
    private func isUnmatched(_ e: LikedEntry) -> Bool { e.status == .unmatched || e.status == .error || e.track == nil }
    private var unmatchedCount: Int { lib.entries.filter { $0.status == .unmatched || $0.status == .error }.count }
    private var running: Bool { lib.jobs.contains { $0.status == .running } }
    private var showEmpty: Bool { lib.loaded && lib.entries.isEmpty && !filtering && lib.failure == nil }

    var body: some View {
        // Layout: one List (so .searchable, refresh and swipe actions work); when the library is truly empty the
        // list is replaced by a centred empty state, so nothing is height-sensitive.
        Group {
            if showEmpty {
                // A List like the non-empty state: only a List made iOS show the large "Library" title here (a plain
                // view or a ScrollView left a small inline title in the simulator screenshots).
                List {
                    ContentUnavailableView {
                        Label("Your library is empty", systemImage: "heart.slash")
                    } description: {
                        Text("Import your liked songs from YouTube Music, Last.fm, ListenBrainz, Libre.fm, Deezer or a file.")
                    } actions: {
                        Button("Import songs") { importOpen = true }.buttonStyle(.pill(.primary))
                    }
                    .padding(.top, 80)
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                    ForEach(lib.recentJobs) { JobCard(job: $0).listRowBackground(Color.clear).listRowSeparator(.hidden) }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            } else {
                list
            }
        }
        .background(Theme.bg)
        .navigationTitle("Library")
        .navigationBarTitleDisplayMode(.large)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar { toolbarItems }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Filter liked tracks")
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .task(id: FilterKey(q: query, provider: provider, unmatched: unmatchedOnly, tick: model.libraryTick)) {
            if !query.isEmpty { try? await Task.sleep(nanoseconds: 200_000_000) }
            if Task.isCancelled { return }
            await lib.reload(filter: filter)
        }
        .task(id: model.libraryTick) { await lib.pollJobs() }
        .onChange(of: model.libraryImportOpen, initial: true) { _, open in
            if open { importOpen = true; model.libraryImportOpen = false }
        }
        .sheet(isPresented: $importOpen) {
            NavigationStack {
                ImportPanel(jobs: lib.recentJobs, onStarted: { model.libraryTick += 1 })
                    .navigationTitle("Import songs").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { importOpen = false } } }
            }
            .presentationDetents([.large]).presentationDragIndicator(.visible)
            .ytpSheetBackground(Theme.bg).preferredColorScheme(.dark)
        }
        .sheet(item: $matchEntry) { entry in
            MatchSheet(entry: entry) { model.libraryTick += 1 }
                .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
                .ytpSheetBackground(Theme.bg2).preferredColorScheme(.dark)
        }
    }

    private var list: some View {
        List {
            header.plainRow(top: 0, bottom: 8)
            ForEach(lib.recentJobs) { JobCard(job: $0).plainRow(bottom: 8) }
            if let f = lib.failure, !f.offline { ErrorLine(f.message).plainRow() }
            if !lib.loaded { SkeletonRows(count: 8).plainRow() }
            else if lib.entries.isEmpty && filtering {
                ContentUnavailableView.search.plainRow()
            }
            ForEach(lib.entries) { entry in
                row(entry).plainRow()
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { remove(entry) } label: { Label("Remove", systemImage: "trash") }
                        Button { matchEntry = entry } label: { Label(matchLabel(entry), systemImage: "arrow.triangle.2.circlepath") }.tint(Theme.accent2)
                    }
                    .contextMenu { menu(entry) }
            }
        }
        .pageList()
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await lib.reload(filter: filter) }
    }

    private var filter: LikedFilter {
        LikedFilter(provider: provider, status: unmatchedOnly ? .unmatched : nil, query: query.isEmpty ? nil : query)
    }

    // MARK: toolbar

    @ToolbarContentBuilder private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button { importOpen = true } label: { Label("Import…", systemImage: "square.and.arrow.down") }
                Button { Task { await player.enqueue(playable, at: .end) } } label: { Label("Queue all", systemImage: "list.bullet") }
                    .disabled(playable.isEmpty)
                if unmatchedCount > 0 {
                    Button { retry() } label: { Label("Retry unmatched (\(unmatchedCount))", systemImage: "arrow.clockwise") }
                        .disabled(running || retrying)
                }
                Divider()
                Picker("Source", selection: $provider) {
                    Text("All sources").tag(String?.none)
                    ForEach(providers, id: \.self) { p in Text(ImportProvider.displayName(p)).tag(String?.some(p)) }
                }
                Toggle("Unmatched only", isOn: $unmatchedOnly)
            } label: {
                Image(systemName: narrowed ? "ellipsis.circle.fill" : "ellipsis.circle")
            }.accessibilityLabel("More")
        }
    }

    // MARK: header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(subtitle).font(.ytp(12)).foregroundStyle(Theme.muted)
                .contentTransition(.numericText()).motion(Motion.smooth, value: subtitle)
            GlassGroup(spacing: 12) {
                HStack(spacing: 12) {
                    bigButton("Play", "play.fill", primary: true) { Task { await player.play(tracks: playable, startingAt: 0) } }
                    bigButton("Shuffle", "shuffle", primary: false) { Task { await player.play(tracks: playable.shuffled(), startingAt: 0) } }
                }
            }
        }
    }

    private var subtitle: String {
        var parts = ["\(playable.count.formatted()) songs"]
        if unmatchedCount > 0 { parts.append("\(unmatchedCount) unmatched") }
        if let p = provider { parts.append(ImportProvider.displayName(p)) }
        if unmatchedOnly { parts.append("unmatched only") }
        return parts.joined(separator: " · ")
    }

    private func bigButton(_ title: String, _ symbol: String, primary: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassCapsule(prominent: primary)).disabled(playable.isEmpty)
    }

    // MARK: rows

    private func matchLabel(_ e: LikedEntry) -> String {
        isUnmatched(e) ? (model.youtubeOn ? "Find on YouTube" : "Find match") : "Match again"
    }

    @ViewBuilder private func menu(_ e: LikedEntry) -> some View {
        if let t = e.track, !isUnmatched(e) {
            Button { Task { await player.play(tracks: playable, startingAt: playable.firstIndex(where: { $0.videoId == t.videoId }) ?? 0) } } label: { Label("Play", systemImage: "play") }
            Button { model.openMenu(t) } label: { Label("Track options…", systemImage: "ellipsis.circle") }
        }
        Button { matchEntry = e } label: { Label(matchLabel(e), systemImage: "arrow.triangle.2.circlepath") }
        Button(role: .destructive) { remove(e) } label: { Label("Remove from library", systemImage: "trash") }
    }

    private func row(_ e: LikedEntry) -> some View {
        let unmatched = isUnmatched(e)
        let active = !unmatched && player.queue.current?.track.videoId == e.track?.videoId
        return HStack(spacing: 12) {
            CoverView(src: e.track?.thumbnail, size: 48, videoId: e.track?.videoId, track: e.track)
            VStack(alignment: .leading, spacing: 2) {
                Text(e.track?.title ?? e.title).font(.ytp(15, .medium)).lineLimit(1)
                    .foregroundStyle(active ? Theme.accent : unmatched ? Theme.text.opacity(0.65) : Theme.text)
                Text(e.track?.artist ?? e.artist).font(.ytp(13)).foregroundStyle(Theme.muted).lineLimit(1)
            }
            Spacer(minLength: 8)
            if unmatched {
                Text(e.status == .error ? "Retry" : "No match").font(.ytp(11, .semibold)).foregroundStyle(Theme.danger)
                    .padding(.horizontal, 8).padding(.vertical, 3).background(Capsule().fill(Theme.danger.opacity(0.15)))
            } else if UIDevice.current.userInterfaceIdiom == .pad {
                Text(ImportProvider.displayName(e.provider) + (e.status == .manual ? " · ✓" : e.status == .deferred ? " · on play" : ""))
                    .font(.ytp(12)).foregroundStyle(Theme.muted)
            }
        }
        .padding(4).frame(minHeight: 60).contentShape(Rectangle())
        .onTapGesture {
            if unmatched { matchEntry = e; return }
            let list = playable
            let i = list.firstIndex(where: { $0.videoId == e.track?.videoId }) ?? 0
            Task { await player.play(tracks: list, startingAt: i) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private func remove(_ e: LikedEntry) {
        Task {
            do {
                try await AppEnvironment.shared.data.library.removeEntry(id: e.id)
                model.showToast("Removed “\(e.title)” from your library")
                await lib.reload(filter: filter)
                await model.loadLibraryIDs()
            } catch { model.showError(error) }
        }
    }

    private func retry() {
        retrying = true
        let n = unmatchedCount
        Task {
            do {
                _ = try await AppEnvironment.shared.data.imports.rematch()
                model.showToast("Retrying \(n) unmatched tracks")
                model.libraryTick += 1
            } catch { model.showError(error) }
            retrying = false
        }
    }
}


struct JobCard: View {
    let job: ImportJob
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(ImportProvider.displayName(job.provider)).font(.ytp(15, .semibold)).foregroundStyle(Theme.text)
                Spacer()
                Text(status).font(.ytp(13)).foregroundStyle(job.status == .failed ? Theme.danger : Theme.muted)
            }
            if job.status == .running {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Theme.line)
                        Capsule().fill(Theme.accent).frame(width: job.total > 0 ? g.size.width * min(1, Double(job.done) / Double(job.total)) : 0)
                    }
                }.frame(height: 4)
            }
            if let note = job.note, !note.isEmpty { MutedText(note, size: 12) }
            if let e = job.error, !e.isEmpty { Text(e).font(.ytp(12)).foregroundStyle(Theme.danger) }
        }
        .padding(12).background(RoundedRectangle(cornerRadius: 12).fill(Theme.bg2))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line))
    }

    private var status: String {
        let base = job.status == .running ? "\(job.done)/\(job.total > 0 ? String(job.total) : "?")" : job.status.rawValue
        return base + " · \(job.matched) matched"
    }
}
#endif
