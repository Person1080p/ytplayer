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

/// Library: liked tracks and imports (spec-ui 4.3).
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

    private let providers = [ImportProvider.local, ImportProvider.ytmusic, ImportProvider.lastfm, ImportProvider.spotify,
                             ImportProvider.deezer, ImportProvider.demus, ImportProvider.file, ImportProvider.lastfmSync]
    private var filtering: Bool { !query.isEmpty || provider != nil || unmatchedOnly }
    private var playable: [Track] {
        lib.entries.compactMap { $0.status == .unmatched || $0.status == .error ? nil : $0.track }
    }
    private var unmatchedCount: Int { lib.entries.filter { $0.status == .unmatched || $0.status == .error }.count }
    private var running: Bool { lib.jobs.contains { $0.status == .running } }

    var body: some View {
        List {
            header.plainRow()
            if importOpen || (lib.loaded && lib.entries.isEmpty && !filtering) {
                ImportPanel(onStarted: { model.libraryTick += 1 }).plainRow()
            }
            ForEach(lib.recentJobs) { JobCard(job: $0).plainRow(bottom: 8) }
            filters.plainRow(bottom: 8)
            actions.plainRow(bottom: 8)
            if let f = lib.failure, !f.offline { ErrorLine(f.message).plainRow() }
            if !lib.loaded { Spinner().plainRow() }
            ForEach(lib.entries) { entry in
                row(entry).plainRow()
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { remove(entry) } label: { Label("Remove", systemImage: "trash") }
                        if entry.track != nil { Button { matchEntry = entry } label: { Label("Change match", systemImage: "arrow.triangle.2.circlepath") }.tint(Theme.accent2) }
                    }
            }
        }
        .pageList()
        .refreshable { await lib.reload(filter: filter) }
        .toolbar(.hidden, for: .navigationBar)
        .task(id: FilterKey(q: query, provider: provider, unmatched: unmatchedOnly, tick: model.libraryTick)) {
            if !query.isEmpty { try? await Task.sleep(nanoseconds: 200_000_000) }
            if Task.isCancelled { return }
            await lib.reload(filter: filter)
        }
        .task(id: model.libraryTick) { await lib.pollJobs() }
        .onChange(of: model.libraryImportOpen, initial: true) { _, open in
            if open { importOpen = true; model.libraryImportOpen = false }
        }
        .sheet(item: $matchEntry) { entry in
            MatchSheet(entry: entry) { model.libraryTick += 1 }
                .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
                .presentationBackground(Theme.bg2).presentationCornerRadius(18).preferredColorScheme(.dark)
        }
    }

    private var filter: LikedFilter {
        LikedFilter(provider: provider, status: unmatchedOnly ? .unmatched : nil, query: query.isEmpty ? nil : query)
    }

    private var header: some View {
        HStack(spacing: 8) {
            PageTitle("Library")
            Spacer()
            NavigationLink(value: Route.playlists) { Label("Playlists", systemImage: "music.note.list") }.buttonStyle(.pill(small: true))
            Button(importOpen ? "Hide import" : "Import…") { importOpen.toggle() }.buttonStyle(.pill(small: true))
        }
    }

    private var filters: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
                TextField("", text: $query, prompt: Text("Filter liked tracks").foregroundStyle(Theme.muted))
                    .font(.ytp(15)).foregroundStyle(Theme.text).textInputAutocapitalization(.never).autocorrectionDisabled()
            }.ytpField()
            HStack(spacing: 8) {
                Menu {
                    Button("All sources") { provider = nil }
                    ForEach(providers, id: \.self) { p in Button(ImportProvider.displayName(p)) { provider = p } }
                } label: {
                    Label(provider.map(ImportProvider.displayName) ?? "All sources", systemImage: "line.3.horizontal.decrease")
                }.buttonStyle(.pill(small: true))
                Button("Unmatched only") { unmatchedOnly.toggle() }.buttonStyle(.pill(unmatchedOnly ? .on : .ghost, small: true))
                Spacer()
            }
        }
    }

    @ViewBuilder private var actions: some View {
        FlowRow {
            if !playable.isEmpty {
                Button { Task { await player.play(tracks: playable, startingAt: 0) } } label: { Label("Play \(playable.count)", systemImage: "play.fill") }
                    .buttonStyle(.pill(.primary, small: true))
                Button { Task { await player.play(tracks: playable.shuffled(), startingAt: 0) } } label: { Label("Shuffle", systemImage: "shuffle") }
                    .buttonStyle(.pill(small: true))
                Button {
                    Task { await player.enqueue(playable, at: .end) }
                } label: { Label("Queue all", systemImage: "list.bullet") }.buttonStyle(.pill(small: true))
            }
            if unmatchedCount > 0 {
                Button("Retry unmatched (\(unmatchedCount))") { retry() }
                    .buttonStyle(.pill(small: true)).disabled(running || retrying)
                    .accessibilityHint("Search again for tracks that didn't match (including ones whose lookup failed)")
            }
        }
    }

    @ViewBuilder private func row(_ e: LikedEntry) -> some View {
        if let track = e.track, e.status != .unmatched, e.status != .error {
            TrackRow(track: track, trailing: AnyView(HStack(spacing: 0) {
                providerTag(e)
                IconButton(symbol: "arrow.triangle.2.circlepath", label: "Change match", size: 15, tint: Theme.muted) { matchEntry = e }
            })) {
                let list = playable
                let i = list.firstIndex(where: { $0.videoId == track.videoId }) ?? 0
                Task { await player.play(tracks: list, startingAt: i) }
            }
        } else {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(e.title).font(.ytp(15, .medium)).foregroundStyle(Theme.text.opacity(0.65)).lineLimit(1)
                    (Text("\(e.artist) · ").foregroundStyle(Theme.muted)
                     + Text(e.status == .error ? "lookup failed — retry" : "no match found").foregroundStyle(Theme.danger))
                        .font(.ytp(13)).lineLimit(1)
                }
                Spacer(minLength: 0)
                Button("Find match") { matchEntry = e }.buttonStyle(.pill(small: true))
                IconButton(symbol: "xmark", label: "Remove from library", size: 14, tint: Theme.muted) { remove(e) }
            }
            .padding(4).frame(minHeight: 60)
        }
    }

    @ViewBuilder private func providerTag(_ e: LikedEntry) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            Text(ImportProvider.displayName(e.provider) + (e.status == .manual ? " · ✓" : e.status == .deferred ? " · on play" : ""))
                .font(.ytp(12)).foregroundStyle(Theme.muted)
        }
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
