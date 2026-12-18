#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// Dedicated Listening History screen with live search, day grouping, timestamps, and source badges.
struct HistoryView: View {
    var statsService: ListeningStatsService?

    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    @State private var query = ""
    @State private var entries: [HistoryEntry] = []
    @State private var loading = true
    @FocusState private var searchFocused: Bool

    private var service: ListeningStatsService {
        if let statsService { return statsService }
        let store = AppEnvironment.shared.store
        return ListeningStatsService(db: store.db, settings: store.settings, clock: store.clock)
    }

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var grouped: [(title: String, dayKey: String, entries: [HistoryEntry])] {
        ListeningStatsService.groupByDay(entries, now: AppEnvironment.shared.store.clock.now())
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                searchBar

                if loading && entries.isEmpty {
                    SkeletonRows(count: 8)
                } else if entries.isEmpty {
                    emptyState
                } else {
                    ForEach(grouped, id: \.dayKey) { group in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                SectionTitle(group.title)
                                Spacer()
                                Text("\(group.entries.count) play\(group.entries.count == 1 ? "" : "s")")
                                    .font(.ytp(12, .medium))
                                    .foregroundStyle(Theme.muted)
                            }
                            .padding(.top, 8)
                            .padding(.bottom, 2)

                            ForEach(Array(group.entries.enumerated()), id: \.offset) { _, entry in
                                TrackRow(
                                    track: entry.track,
                                    active: player.queue.current?.track.videoId == entry.track.videoId,
                                    trailing: AnyView(entryMeta(entry))
                                ) {
                                    searchFocused = false
                                    Task { await player.playRadio(from: entry.track) }
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, Metrics.page)
            .padding(.top, 10)
            .padding(.bottom, 28)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("Listening History")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task(id: "\(trimmed)-\(model.profileGeneration)") { await load() }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16))
                .foregroundStyle(Theme.muted)
            TextField("", text: $query, prompt: Text("Filter by song, artist, or album").foregroundStyle(Theme.muted))
                .font(.ytp(15))
                .foregroundStyle(Theme.text)
                .tint(Theme.accent)
                .focused($searchFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { searchFocused = false }
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear filter")
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 14)
        .glassSurface(Capsule(), interactive: true)
        .overlay(Capsule().stroke(Theme.accent.opacity(searchFocused ? 0.85 : 0), lineWidth: 1.5).allowsHitTesting(false))
        .motion(Motion.snappy, value: searchFocused)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: trimmed.isEmpty ? "clock.arrow.circlepath" : "magnifyingglass")
                .font(.system(size: 32, weight: .semibold))
                .foregroundStyle(Theme.muted)
            Text(trimmed.isEmpty ? "Nothing played yet" : "No matching plays")
                .font(.ytp(17, .bold))
                .foregroundStyle(Theme.text)
            MutedText(
                trimmed.isEmpty
                    ? "Songs you listen to will show up here, organized by day."
                    : "Try a different song title or artist name.",
                size: 14
            )
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .padding(.horizontal, 20)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.bg2))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.line, lineWidth: 1))
    }

    private func entryMeta(_ entry: HistoryEntry) -> some View {
        let timeText = Date(timeIntervalSince1970: TimeInterval(entry.playedAt))
            .formatted(date: .omitted, time: .shortened)
        let source = AudioSource(rawValue: entry.source)

        return VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: 3) {
                Text(timeText)
                    .font(.ytp(11, .medium).monospacedDigit())
                    .foregroundStyle(Theme.muted)
                if entry.scrobbled {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.ok)
                        .accessibilityLabel("Scrobbled")
                }
            }
            if let source {
                sourcePill(source)
            }
        }
    }

    private func sourcePill(_ source: AudioSource) -> some View {
        let style: (bg: Color, fg: Color) = {
            switch source {
            case .youtube: return (Theme.youtubeBadge.opacity(0.85), .white)
            case .jellyfin: return (Theme.jellyfinBadge.opacity(0.9), .white)
            case .local: return (Theme.folderBadge.opacity(0.9), .white)
            case .cache: return (Theme.ok.opacity(0.85), Color(hex: 0x111111))
            case .plex: return (Theme.plex.opacity(0.9), Color(hex: 0x111111))
            }
        }()
        return Text(source.label.uppercased())
            .font(.ytp(9, .bold))
            .tracking(0.35)
            .foregroundStyle(style.fg)
            .padding(.vertical, 2)
            .padding(.horizontal, 5)
            .background(RoundedRectangle(cornerRadius: 4).fill(style.bg))
            .lineLimit(1)
    }

    private func load() async {
        loading = true
        let q = trimmed
        if !q.isEmpty {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
        }
        let svc = service
        let fetched = await Task.detached(priority: .userInitiated) {
            svc.searchHistory(query: q.isEmpty ? nil : q, limit: 300)
        }.value
        guard !Task.isCancelled else { return }
        entries = fetched
        loading = false
    }
}
#endif
