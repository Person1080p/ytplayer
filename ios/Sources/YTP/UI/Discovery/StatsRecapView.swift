#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// Spotify Wrapped / Apple Music Replay-style Listening Stats screen.
struct StatsRecapView: View {
    var statsService: ListeningStatsService?

    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    @State private var period: StatsPeriod = .month
    @State private var stats = ListeningStats()
    @State private var loading = true
    @State private var selectedDayKey: String?

    private var service: ListeningStatsService {
        if let statsService { return statsService }
        let store = AppEnvironment.shared.store
        return ListeningStatsService(db: store.db, settings: store.settings, clock: store.clock)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                SegmentedTabs(
                    items: StatsPeriod.allCases.map { ($0, $0.title) },
                    selection: $period
                )

                if loading && stats.totalPlays == 0 {
                    SkeletonRows(count: 6)
                } else if stats.totalPlays == 0 {
                    emptyCard
                } else {
                    heroCard
                    metricsGrid
                    if !chartBars.isEmpty {
                        dailyChartCard
                    }
                    if !stats.topArtists.isEmpty {
                        topArtistsSection
                    }
                    if !stats.topTracks.isEmpty {
                        topTracksSection
                    }
                }
            }
            .padding(.horizontal, Metrics.page)
            .padding(.top, 10)
            .padding(.bottom, 28)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("Listening Stats")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task(id: "\(period.rawValue)-\(model.profileGeneration)") { await load() }
    }

    // MARK: - Sections

    private var emptyCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(Theme.accent)
            Text("No listening activity yet")
                .font(.ytp(18, .bold))
                .foregroundStyle(Theme.text)
            MutedText("Play some music and your top artists, top tracks, listening streak, and daily charts for \(period.title.lowercased()) will appear here.", size: 14)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 20)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.bg2))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.line, lineWidth: 1))
    }

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Theme.accent)
                Text(period.title.uppercased())
                    .font(.ytp(12, .bold))
                    .tracking(0.8)
                    .foregroundStyle(Theme.text.opacity(0.8))
                Spacer()
                if stats.streakDays > 0 {
                    HStack(spacing: 4) {
                        Image(systemName: "flame.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(Theme.warn)
                        Text("\(stats.streakDays)d streak")
                            .font(.ytp(12, .semibold))
                            .foregroundStyle(Theme.text)
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 9)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(formattedMinutesHero)
                    .font(.system(size: 38, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                    .monospacedDigit()
                Text(stats.totalMinutes == 1 ? "minute" : "minutes")
                    .font(.ytp(16, .semibold))
                    .foregroundStyle(Theme.text.opacity(0.78))
            }

            HStack(spacing: 14) {
                Label("\(stats.totalPlays) play\(stats.totalPlays == 1 ? "" : "s")", systemImage: "play.fill")
                if stats.totalMinutes >= 60 {
                    Label(formattedHoursAndMinutes(stats.totalSeconds), systemImage: "clock")
                }
            }
            .font(.ytp(13, .medium))
            .foregroundStyle(Theme.text.opacity(0.82))
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Theme.accent.opacity(0.32), Theme.accent2.opacity(0.28), Theme.bg2],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Theme.accent.opacity(0.55), Theme.accent2.opacity(0.35)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
    }

    private var metricsGrid: some View {
        let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
        return LazyVGrid(columns: columns, spacing: 10) {
            metricTile(
                icon: "flame.fill",
                tint: Theme.warn,
                title: "Listening Streak",
                value: "\(stats.streakDays)",
                detail: stats.streakDays == 1 ? "consecutive day" : "consecutive days"
            )
            metricTile(
                icon: "music.mic",
                tint: Theme.accent,
                title: "Unique Artists",
                value: "\(stats.uniqueArtists)",
                detail: "\(stats.uniqueTracks) unique track\(stats.uniqueTracks == 1 ? "" : "s")"
            )
            metricTile(
                icon: "clock.fill",
                tint: Theme.accent2,
                title: "Peak Hour",
                value: stats.peakHour.map(formattedHour) ?? "—",
                detail: "most active time"
            )
            metricTile(
                icon: "calendar",
                tint: Theme.ok,
                title: "Active Days",
                value: "\(stats.daily.count)",
                detail: stats.daily.isEmpty ? "no days yet" : "avg \(avgPlaysPerDay) plays/day"
            )
        }
    }

    private func metricTile(icon: String, tint: Color, title: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.ytp(12, .semibold))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 24, weight: .bold, design: .rounded))
                .foregroundStyle(Theme.text)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(detail)
                .font(.ytp(11))
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.bg2))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line, lineWidth: 1))
    }

    // MARK: - Daily Listening Chart

    private struct ChartBar: Identifiable {
        var id: String { dayKey }
        let dayKey: String
        let shortLabel: String
        let plays: Int
        let seconds: Int
    }

    private var chartBars: [ChartBar] {
        let cal = Calendar.current
        let byKey = Dictionary(uniqueKeysWithValues: stats.daily.map { ($0.dayKey, $0) })

        switch period {
        case .week:
            let today = cal.startOfDay(for: AppEnvironment.shared.store.clock.now())
            return (0..<7).reversed().compactMap { offset -> ChartBar? in
                guard let date = cal.date(byAdding: .day, value: -offset, to: today) else { return nil }
                let key = ListeningStatsService.dayKey(for: date, calendar: cal)
                let stat = byKey[key]
                return ChartBar(dayKey: key, shortLabel: weekdayLetter(date, calendar: cal), plays: stat?.plays ?? 0, seconds: stat?.seconds ?? 0)
            }
        case .month:
            let today = cal.startOfDay(for: AppEnvironment.shared.store.clock.now())
            return (0..<14).reversed().compactMap { offset -> ChartBar? in
                guard let date = cal.date(byAdding: .day, value: -offset, to: today) else { return nil }
                let key = ListeningStatsService.dayKey(for: date, calendar: cal)
                let stat = byKey[key]
                let dayNum = cal.component(.day, from: date)
                return ChartBar(dayKey: key, shortLabel: "\(dayNum)", plays: stat?.plays ?? 0, seconds: stat?.seconds ?? 0)
            }
        case .year, .allTime:
            return stats.daily.suffix(18).map { item in
                let label = String(item.dayKey.suffix(2))
                return ChartBar(dayKey: item.dayKey, shortLabel: label, plays: item.plays, seconds: item.seconds)
            }
        }
    }

    private var dailyChartCard: some View {
        let bars = chartBars
        let maxPlays = max(1, bars.map(\.plays).max() ?? 1)
        let inspected = selectedDayKey.flatMap { key in bars.first(where: { $0.dayKey == key }) }

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionTitle("Daily Listening")
                Spacer()
                if let inspected {
                    Text("\(inspected.dayKey) · \(inspected.plays) play\(inspected.plays == 1 ? "" : "s") (\(inspected.seconds / 60)m)")
                        .font(.ytp(12, .medium))
                        .foregroundStyle(Theme.accent)
                } else {
                    Text("Peak: \(maxPlays) play\(maxPlays == 1 ? "" : "s")")
                        .font(.ytp(12))
                        .foregroundStyle(Theme.muted)
                }
            }

            HStack(alignment: .bottom, spacing: bars.count > 12 ? 4 : 8) {
                ForEach(bars) { bar in
                    let ratio = CGFloat(bar.plays) / CGFloat(maxPlays)
                    let selected = selectedDayKey == bar.dayKey
                    Button {
                        withAnimation(Motion.snappy) {
                            selectedDayKey = selected ? nil : bar.dayKey
                        }
                    } label: {
                        VStack(spacing: 6) {
                            ZStack(alignment: .bottom) {
                                Capsule()
                                    .fill(Theme.bg3)
                                    .frame(height: 112)
                                Capsule()
                                    .fill(
                                        LinearGradient(
                                            colors: selected ? [Theme.warn, Theme.accent] : [Theme.accent, Theme.accent2],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        )
                                    )
                                    .frame(height: bar.plays > 0 ? max(8, 112 * ratio) : 0)
                            }
                            Text(bar.shortLabel)
                                .font(.ytp(10, selected ? .bold : .medium))
                                .foregroundStyle(selected ? Theme.text : Theme.muted)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(bar.dayKey): \(bar.plays) plays")
                }
            }
            .frame(height: 132)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.bg2))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.line, lineWidth: 1))
    }

    // MARK: - Top Artists

    private var topArtistsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("Top Artists")

            if stats.topArtists.count >= 3 {
                podiumRow(Array(stats.topArtists.prefix(3)))
            }

            VStack(spacing: 0) {
                ForEach(Array(stats.topArtists.enumerated()), id: \.element.id) { idx, artist in
                    Button {
                        model.goToArtist(named: artist.artist)
                    } label: {
                        HStack(spacing: 12) {
                            Text("\(idx + 1)")
                                .font(.ytp(14, .bold).monospacedDigit())
                                .foregroundStyle(idx < 3 ? Theme.accent : Theme.muted)
                                .frame(width: 24, alignment: .trailing)
                            CoverView(src: artist.thumbnail, size: 46, round: true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(artist.artist)
                                    .font(.ytp(15, .semibold))
                                    .foregroundStyle(Theme.text)
                                    .lineLimit(1)
                                HStack(spacing: 4) {
                                    Text("\(artist.plays) play\(artist.plays == 1 ? "" : "s") · \(formattedMinutesShort(artist.totalSeconds))")
                                    if let top = artist.topTrackTitle, !top.isEmpty {
                                        Text("· \(top)")
                                    }
                                }
                                .font(.ytp(12))
                                .foregroundStyle(Theme.muted)
                                .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Theme.muted)
                        }
                        .padding(.vertical, 9)
                        .padding(.horizontal, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressScaleRow)
                    if idx < stats.topArtists.count - 1 {
                        Divider().overlay(Theme.line).padding(.leading, 82)
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.bg2))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line, lineWidth: 1))
        }
    }

    private func podiumRow(_ topThree: [TopArtistStat]) -> some View {
        HStack(alignment: .bottom, spacing: 10) {
            podiumTile(topThree[1], rank: 2, avatarSize: 58, height: 148)
            podiumTile(topThree[0], rank: 1, avatarSize: 72, height: 168)
            podiumTile(topThree[2], rank: 3, avatarSize: 54, height: 140)
        }
    }

    private func podiumTile(_ artist: TopArtistStat, rank: Int, avatarSize: CGFloat, height: CGFloat) -> some View {
        Button { model.goToArtist(named: artist.artist) } label: {
            VStack(spacing: 6) {
                Text("#\(rank)")
                    .font(.ytp(11, .heavy))
                    .foregroundStyle(rank == 1 ? .white : Theme.accent)
                    .padding(.vertical, 2)
                    .padding(.horizontal, 8)
                    .background(Capsule().fill(rank == 1 ? Theme.accent : Theme.accent.opacity(0.18)))
                CoverView(src: artist.thumbnail, size: avatarSize, round: true)
                Text(artist.artist)
                    .font(.ytp(13, .semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                Text("\(artist.plays) plays")
                    .font(.ytp(11))
                    .foregroundStyle(Theme.muted)
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .frame(minHeight: height)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(rank == 1 ? Theme.bg3 : Theme.bg2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(rank == 1 ? Theme.accent.opacity(0.45) : Theme.line, lineWidth: 1)
            )
        }
        .buttonStyle(.pressScale)
    }

    // MARK: - Top Tracks

    private var topTracksSection: some View {
        let tracks = stats.topTracks.map(\.track)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionTitle("Top Tracks")
                Spacer()
                Button {
                    Task { await player.play(tracks: tracks, startingAt: 0) }
                } label: {
                    Label("Play all", systemImage: "play.fill")
                }
                .buttonStyle(.pill(small: true))
            }

            VStack(spacing: 0) {
                ForEach(Array(stats.topTracks.enumerated()), id: \.element.id) { idx, item in
                    TrackRow(
                        track: item.track,
                        leading: AnyView(
                            Text("\(idx + 1)")
                                .font(.ytp(13, .bold).monospacedDigit())
                                .foregroundStyle(idx < 3 ? Theme.accent : Theme.muted)
                                .frame(width: 22, alignment: .trailing)
                        ),
                        trailing: AnyView(
                            Text("\(item.plays)")
                                .font(.ytp(12, .semibold).monospacedDigit())
                                .foregroundStyle(Theme.muted)
                                .padding(.vertical, 3)
                                .padding(.horizontal, 8)
                                .background(Capsule().fill(Theme.bg3))
                        )
                    ) {
                        Task { await player.play(tracks: tracks, startingAt: idx) }
                    }
                }
            }
        }
    }

    // MARK: - Loading & Formatting

    private func load() async {
        loading = true
        selectedDayKey = nil
        let svc = service
        let targetPeriod = period
        let computed = await Task.detached(priority: .userInitiated) {
            svc.stats(for: targetPeriod)
        }.value
        guard !Task.isCancelled else { return }
        stats = computed
        loading = false
    }

    private var formattedMinutesHero: String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: stats.totalMinutes)) ?? "\(stats.totalMinutes)"
    }

    private var avgPlaysPerDay: String {
        guard !stats.daily.isEmpty else { return "0" }
        let avg = Double(stats.totalPlays) / Double(stats.daily.count)
        return String(format: avg >= 10 ? "%.0f" : "%.1f", avg)
    }

    private func formattedHoursAndMinutes(_ seconds: Int) -> String {
        let mins = seconds / 60
        let h = mins / 60
        let m = mins % 60
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }

    private func formattedMinutesShort(_ seconds: Int) -> String {
        let mins = max(1, seconds / 60)
        if mins >= 60 { return "\(mins / 60)h \(mins % 60)m" }
        return "\(mins)m"
    }

    private func formattedHour(_ hour: Int) -> String {
        let h = hour % 12 == 0 ? 12 : hour % 12
        let suffix = hour < 12 ? "AM" : "PM"
        return "\(h) \(suffix)"
    }

    private func weekdayLetter(_ date: Date, calendar: Calendar) -> String {
        let idx = max(1, min(7, calendar.component(.weekday, from: date))) - 1
        let labels = ["Su", "M", "Tu", "W", "Th", "F", "Sa"]
        return labels[idx]
    }
}
#endif
