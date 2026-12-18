import Foundation
import YTPCore

// MARK: - Search History & Autocomplete

/// SQLite-backed recent search history and instant autocomplete suggestions (`search_history` table).
public final class SearchHistoryStore: Sendable {
    public let db: SQLiteDatabase
    public let clock: any Clock
    public let changes: ChangeBroadcaster?
    private static let maxStoredEntries = 100

    public init(db: SQLiteDatabase, clock: any Clock = SystemClock(), changes: ChangeBroadcaster? = nil) {
        self.db = db
        self.clock = clock
        self.changes = changes
    }

    /// Records a search query (trimmed, case-insensitively deduplicated, newest timestamp wins).
    public func record(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let now = clock.unixNow()
        _ = try? db.transaction {
            try db.execute("DELETE FROM search_history WHERE LOWER(query) = LOWER(?1)", [trimmed])
            try db.execute("INSERT INTO search_history(query, searched_at) VALUES(?1, ?2)", [trimmed, now])
            try db.execute("""
                DELETE FROM search_history WHERE query NOT IN (
                    SELECT query FROM search_history ORDER BY searched_at DESC LIMIT ?1
                )
                """, [Self.maxStoredEntries])
        }
        changes?.publish(.searchHistory)
    }

    /// Returns recent searches newest first.
    public func recent(limit: Int = 20) -> [SearchHistoryEntry] {
        guard limit > 0 else { return [] }
        let rows = (try? db.query(
            "SELECT query, searched_at FROM search_history ORDER BY searched_at DESC, rowid DESC LIMIT ?1",
            [limit]
        )) ?? []
        return rows.compactMap { row in
            guard let q = row[0].text else { return nil }
            return SearchHistoryEntry(query: q, searchedAt: Int(row[1].int ?? 0))
        }
    }

    /// Removes a single entry (case-insensitive).
    public func remove(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = try? db.execute("DELETE FROM search_history WHERE LOWER(query) = LOWER(?1)", [trimmed])
        changes?.publish(.searchHistory)
    }

    /// Clears all stored search history.
    public func clear() {
        _ = try? db.execute("DELETE FROM search_history")
        changes?.publish(.searchHistory)
    }

    /// Returns instant autocomplete suggestions combining past searches, library artist names, and track titles.
    /// Prefix matches rank ahead of substring matches; deduplicated case-insensitively.
    public func suggestions(for prefix: String, libraryTracks: [Track] = [], limit: Int = 8) -> [String] {
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }
        let needle = trimmed.lowercased()

        let past = recent(limit: 50).map(\.query)

        var seen = Set<String>()
        var prefixPast: [String] = []
        var containsPast: [String] = []
        for q in past {
            let low = q.lowercased()
            if low.hasPrefix(needle) {
                prefixPast.append(q)
            } else if low.contains(needle) {
                containsPast.append(q)
            }
        }

        // Count artist frequency in libraryTracks so more prominent library artists surface first.
        var artistCounts: [String: (display: String, count: Int)] = [:]
        var titles: [String] = []
        titles.reserveCapacity(libraryTracks.count)
        for track in libraryTracks {
            let primary = DiscoveryText.firstListedArtist(track.artist)
            if !primary.isEmpty {
                let k = primary.lowercased()
                if var existing = artistCounts[k] {
                    existing.count += 1
                    artistCounts[k] = existing
                } else {
                    artistCounts[k] = (primary, 1)
                }
            }
            let title = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty { titles.append(title) }
        }

        let sortedArtists = artistCounts.values
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.display.localizedCaseInsensitiveCompare($1.display) == .orderedAscending }
            .map(\.display)

        var prefixArtists: [String] = []
        var containsArtists: [String] = []
        for artist in sortedArtists {
            let low = artist.lowercased()
            if low.hasPrefix(needle) {
                prefixArtists.append(artist)
            } else if low.contains(needle) {
                containsArtists.append(artist)
            }
        }

        var prefixTitles: [String] = []
        var containsTitles: [String] = []
        for title in titles {
            let low = title.lowercased()
            if low.hasPrefix(needle) {
                prefixTitles.append(title)
            } else if low.contains(needle) {
                containsTitles.append(title)
            }
        }

        var out: [String] = []
        out.reserveCapacity(limit)
        func appendBucket(_ items: [String]) {
            for item in items {
                guard out.count < limit else { return }
                let clean = item.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                if seen.insert(clean.lowercased()).inserted {
                    out.append(clean)
                }
            }
        }

        appendBucket(prefixPast)
        appendBucket(prefixArtists)
        appendBucket(prefixTitles)
        appendBucket(containsPast)
        appendBucket(containsArtists)
        appendBucket(containsTitles)
        return out
    }

    /// Loads recent tracks from library (`liked`) and `history` to feed instant local autocomplete.
    public func localTracks(limit: Int = 400) -> [Track] {
        guard limit > 0 else { return [] }
        let rows = (try? db.query("""
            SELECT t.video_id, t.title, t.artist, t.album, t.duration, t.thumbnail
            FROM tracks t
            WHERE t.video_id IN (
                SELECT video_id FROM history ORDER BY played_at DESC LIMIT ?1
            ) OR t.video_id IN (
                SELECT video_id FROM liked WHERE video_id IS NOT NULL ORDER BY added_at DESC LIMIT ?1
            )
            ORDER BY t.updated_at DESC
            LIMIT ?1
            """, [limit])) ?? []
        return rows.compactMap { TrackRepository.track(from: $0) }
    }
}

// MARK: - Listening Stats & History Grouping

/// Computes listening statistics (recaps) and searchable/grouped history directly from SQLite `history` + `tracks`.
public final class ListeningStatsService: Sendable {
    public static let fallbackTrackDuration = 210

    public let db: SQLiteDatabase
    public let settings: any KeyValueStore
    public let clock: any Clock

    public init(db: SQLiteDatabase, settings: any KeyValueStore, clock: any Clock = SystemClock()) {
        self.db = db
        self.settings = settings
        self.clock = clock
    }

    private var activeProfile: ListenerProfile {
        settings.string(SettingsKey.profileActive).flatMap(ListenerProfile.init(rawValue:)) ?? .main
    }

    /// Computes a full `ListeningStats` summary for the requested period.
    /// - Parameters:
    ///   - period: Time window (`.week`, `.month`, `.year`, `.allTime`).
    ///   - profile: Specific profile to query; pass `nil` for the active profile unless `allProfiles` is true.
    ///   - allProfiles: When `true`, aggregates plays across all profiles.
    ///   - calendar: Calendar used for day buckets, streak calculation, and peak listening hour.
    public func stats(for period: StatsPeriod, profile: ListenerProfile? = nil, allProfiles: Bool = false,
                      calendar: Calendar = .current) -> ListeningStats {
        let now = clock.now()
        let nowUnix = Int(now.timeIntervalSince1970)
        let cutoff = period.windowSeconds.map { nowUnix - $0 }

        var clauses: [String] = []
        var params: [any SQLBindable] = []
        if !allProfiles {
            let p = (profile ?? activeProfile).rawValue
            clauses.append("h.profile = ?\(params.count + 1)")
            params.append(p)
        }
        if let cutoff {
            clauses.append("h.played_at >= ?\(params.count + 1)")
            params.append(cutoff)
        }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")

        let rows = (try? db.query("""
            SELECT h.played_at, COALESCE(t.duration, \(Self.fallbackTrackDuration)) AS dur,
                   t.video_id, t.title, t.artist, t.album, t.duration, t.thumbnail
            FROM history h
            JOIN tracks t ON t.video_id = h.video_id
            \(whereSQL)
            ORDER BY h.played_at DESC, h.id DESC
            """, params)) ?? []

        guard !rows.isEmpty else {
            return ListeningStats(period: period)
        }

        var totalPlays = 0
        var totalSeconds = 0
        var uniqueTrackIds = Set<String>()
        var uniqueArtistKeys = Set<String>()

        struct TrackAgg {
            var track: Track
            var plays: Int
            var seconds: Int
        }
        struct ArtistAgg {
            var displayName: String
            var plays: Int
            var seconds: Int
            var thumbnail: String?
            var trackCounts: [String: (title: String, plays: Int, thumbnail: String?)]
        }
        struct DayAgg {
            var plays: Int
            var seconds: Int
        }

        var trackMap: [String: TrackAgg] = [:]
        var artistMap: [String: ArtistAgg] = [:]
        var dailyMap: [String: DayAgg] = [:]
        var hourCounts = [Int](repeating: 0, count: 24)

        for row in rows {
            guard let track = TrackRepository.track(from: row, offset: 2) else { continue }
            let playedAt = Int(row[0].int ?? 0)
            let dur = max(0, Int(row[1].int ?? Int64(Self.fallbackTrackDuration)))

            totalPlays += 1
            totalSeconds += dur
            uniqueTrackIds.insert(track.videoId)

            if var agg = trackMap[track.videoId] {
                agg.plays += 1
                agg.seconds += dur
                if agg.track.thumbnail == nil, track.thumbnail != nil { agg.track.thumbnail = track.thumbnail }
                trackMap[track.videoId] = agg
            } else {
                trackMap[track.videoId] = TrackAgg(track: track, plays: 1, seconds: dur)
            }

            let artistDisplay = DiscoveryText.firstListedArtist(track.artist)
            if !artistDisplay.isEmpty {
                let artistKey = artistDisplay.lowercased()
                uniqueArtistKeys.insert(artistKey)
                if var a = artistMap[artistKey] {
                    a.plays += 1
                    a.seconds += dur
                    if a.thumbnail == nil, let thumb = track.thumbnail, !thumb.isEmpty { a.thumbnail = thumb }
                    if var tc = a.trackCounts[track.videoId] {
                        tc.plays += 1
                        if tc.thumbnail == nil { tc.thumbnail = track.thumbnail }
                        a.trackCounts[track.videoId] = tc
                    } else {
                        a.trackCounts[track.videoId] = (track.title, 1, track.thumbnail)
                    }
                    artistMap[artistKey] = a
                } else {
                    artistMap[artistKey] = ArtistAgg(
                        displayName: artistDisplay,
                        plays: 1,
                        seconds: dur,
                        thumbnail: (track.thumbnail?.isEmpty == false) ? track.thumbnail : nil,
                        trackCounts: [track.videoId: (track.title, 1, track.thumbnail)]
                    )
                }
            }

            let date = Date(timeIntervalSince1970: TimeInterval(playedAt))
            let hour = calendar.component(.hour, from: date)
            if (0..<24).contains(hour) { hourCounts[hour] += 1 }

            let dayKey = Self.dayKey(for: date, calendar: calendar)
            if var d = dailyMap[dayKey] {
                d.plays += 1
                d.seconds += dur
                dailyMap[dayKey] = d
            } else {
                dailyMap[dayKey] = DayAgg(plays: 1, seconds: dur)
            }
        }

        let topTracks = trackMap.values
            .sorted {
                if $0.plays != $1.plays { return $0.plays > $1.plays }
                if $0.seconds != $1.seconds { return $0.seconds > $1.seconds }
                return $0.track.title.localizedCaseInsensitiveCompare($1.track.title) == .orderedAscending
            }
            .prefix(15)
            .map { TopTrackStat(track: $0.track, plays: $0.plays, totalSeconds: $0.seconds) }

        let topArtists = artistMap.values
            .sorted {
                if $0.plays != $1.plays { return $0.plays > $1.plays }
                if $0.seconds != $1.seconds { return $0.seconds > $1.seconds }
                return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
            .prefix(15)
            .map { agg -> TopArtistStat in
                let topTrack = agg.trackCounts.values.max { lhs, rhs in
                    if lhs.plays != rhs.plays { return lhs.plays < rhs.plays }
                    return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedDescending
                }
                let thumb = topTrack?.thumbnail ?? agg.thumbnail
                return TopArtistStat(
                    artist: agg.displayName,
                    plays: agg.plays,
                    totalSeconds: agg.seconds,
                    thumbnail: thumb,
                    topTrackTitle: topTrack?.title
                )
            }

        let daily = dailyMap
            .map { DailyListeningStat(dayKey: $0.key, plays: $0.value.plays, seconds: $0.value.seconds) }
            .sorted { $0.dayKey < $1.dayKey }

        var peakHour: Int?
        var peakCount = 0
        for h in 0..<24 where hourCounts[h] > peakCount {
            peakCount = hourCounts[h]
            peakHour = h
        }

        let streak = Self.computeStreakDays(activeDayKeys: Set(dailyMap.keys), now: now, calendar: calendar)

        return ListeningStats(
            period: period,
            totalPlays: totalPlays,
            totalSeconds: totalSeconds,
            uniqueTracks: uniqueTrackIds.count,
            uniqueArtists: uniqueArtistKeys.count,
            streakDays: streak,
            topTracks: Array(topTracks),
            topArtists: Array(topArtists),
            daily: daily,
            peakHour: peakHour
        )
    }

    /// Searches listening history for the active profile (or all profiles) by title, artist, or album.
    public func searchHistory(query: String?, limit: Int = 300, profile: ListenerProfile? = nil,
                              allProfiles: Bool = false) -> [HistoryEntry] {
        guard limit > 0 else { return [] }
        var clauses: [String] = []
        var params: [any SQLBindable] = []

        if !allProfiles {
            let p = (profile ?? activeProfile).rawValue
            clauses.append("h.profile = ?\(params.count + 1)")
            params.append(p)
        }

        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty {
            let pattern = "%" + Self.escapeLike(trimmed.lowercased()) + "%"
            let idx = params.count + 1
            clauses.append("(LOWER(t.title) LIKE ?\(idx) ESCAPE '\\' OR LOWER(t.artist) LIKE ?\(idx) ESCAPE '\\' OR LOWER(COALESCE(t.album, '')) LIKE ?\(idx) ESCAPE '\\')")
            params.append(pattern)
        }

        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let limitIdx = params.count + 1
        params.append(limit)

        let rows = (try? db.query("""
            SELECT h.played_at, h.source, h.scrobbled,
                   t.video_id, t.title, t.artist, t.album, t.duration, t.thumbnail
            FROM history h
            JOIN tracks t ON t.video_id = h.video_id
            \(whereSQL)
            ORDER BY h.played_at DESC, h.id DESC
            LIMIT ?\(limitIdx)
            """, params)) ?? []

        return rows.compactMap { row in
            guard let track = TrackRepository.track(from: row, offset: 3) else { return nil }
            return HistoryEntry(
                playedAt: Int(row[0].int ?? 0),
                source: row[1].text ?? "youtube",
                scrobbled: row[2].int == 1,
                track: track
            )
        }
    }

    /// Groups history entries by calendar day (`Today`, `Yesterday`, or formatted date such as `Dec 15`).
    public func groupByDay(_ entries: [HistoryEntry], now: Date? = nil, calendar: Calendar = .current)
        -> [(title: String, dayKey: String, entries: [HistoryEntry])] {
        Self.groupByDay(entries, now: now ?? clock.now(), calendar: calendar)
    }

    /// Static helper to group history entries by calendar day (`Today`, `Yesterday`, or formatted date).
    public static func groupByDay(_ entries: [HistoryEntry], now: Date, calendar: Calendar = .current)
        -> [(title: String, dayKey: String, entries: [HistoryEntry])] {
        guard !entries.isEmpty else { return [] }

        let todayStart = calendar.startOfDay(for: now)
        let todayKey = dayKey(for: todayStart, calendar: calendar)
        let yesterdayDate = calendar.date(byAdding: .day, value: -1, to: todayStart)
        let yesterdayKey = yesterdayDate.map { dayKey(for: $0, calendar: calendar) }
        let currentYear = calendar.component(.year, from: todayStart)

        var order: [String] = []
        var grouped: [String: (title: String, entries: [HistoryEntry])] = [:]

        for entry in entries {
            let date = Date(timeIntervalSince1970: TimeInterval(entry.playedAt))
            let key = dayKey(for: date, calendar: calendar)
            if var existing = grouped[key] {
                existing.entries.append(entry)
                grouped[key] = existing
            } else {
                let title: String
                if key == todayKey {
                    title = "Today"
                } else if key == yesterdayKey {
                    title = "Yesterday"
                } else {
                    title = formatDayLabel(date: date, currentYear: currentYear, calendar: calendar)
                }
                order.append(key)
                grouped[key] = (title, [entry])
            }
        }

        return order.compactMap { key in
            guard let g = grouped[key] else { return nil }
            return (title: g.title, dayKey: key, entries: g.entries)
        }
    }

    // MARK: Date Helpers

    public static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    private static let monthAbbrev = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    private static func formatDayLabel(date: Date, currentYear: Int, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let year = comps.year ?? currentYear
        let monthIdx = max(1, min(12, comps.month ?? 1)) - 1
        let day = comps.day ?? 1
        let month = monthAbbrev[monthIdx]
        if year == currentYear {
            return "\(month) \(day)"
        }
        return "\(month) \(day), \(year)"
    }

    /// Consecutive days with >= 1 play ending at today (or yesterday if nothing has been played yet today).
    private static func computeStreakDays(activeDayKeys: Set<String>, now: Date, calendar: Calendar) -> Int {
        guard !activeDayKeys.isEmpty else { return 0 }
        let todayStart = calendar.startOfDay(for: now)
        let todayKey = dayKey(for: todayStart, calendar: calendar)

        var cursor: Date
        if activeDayKeys.contains(todayKey) {
            cursor = todayStart
        } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: todayStart),
                  activeDayKeys.contains(dayKey(for: yesterday, calendar: calendar)) {
            cursor = yesterday
        } else {
            return 0
        }

        var streak = 0
        while activeDayKeys.contains(dayKey(for: cursor, calendar: calendar)) {
            streak += 1
            guard let prev = calendar.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = prev
        }
        return streak
    }

    private static func escapeLike(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }
}

// MARK: - Content Filters (Hide / Dislike / Block Artist)

/// SQLite-backed user content filters (`content_filters` table) for hiding/disliking tracks and blocking artists.
public final class ContentFilterStore: Sendable {
    public let db: SQLiteDatabase
    public let clock: any Clock
    public let changes: ChangeBroadcaster?

    public init(db: SQLiteDatabase, clock: any Clock = SystemClock(), changes: ChangeBroadcaster? = nil) {
        self.db = db
        self.clock = clock
        self.changes = changes
    }

    public func hideTrack(_ track: Track) {
        guard !track.videoId.isEmpty else { return }
        let label = track.artist.isEmpty ? track.title : "\(track.title) — \(track.artist)"
        upsert(kind: .hiddenTrack, key: track.videoId, label: label)
    }

    public func dislikeTrack(_ track: Track) {
        guard !track.videoId.isEmpty else { return }
        let label = track.artist.isEmpty ? track.title : "\(track.title) — \(track.artist)"
        upsert(kind: .dislikedTrack, key: track.videoId, label: label)
    }

    public func blockArtist(_ artistName: String) {
        let display = DiscoveryText.firstListedArtist(artistName)
        let key = Self.artistKey(display.isEmpty ? artistName : display)
        guard !key.isEmpty else { return }
        let label = display.isEmpty ? artistName.trimmingCharacters(in: .whitespacesAndNewlines) : display
        upsert(kind: .blockedArtist, key: key, label: label)
    }

    public func remove(kind: ContentFilterRule.Kind, key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if kind == .blockedArtist {
            let normalized = Self.artistKey(trimmed)
            _ = try? db.execute(
                "DELETE FROM content_filters WHERE kind = ?1 AND (key = ?2 OR key = ?3)",
                [kind.rawValue, trimmed, normalized]
            )
        } else {
            _ = try? db.execute(
                "DELETE FROM content_filters WHERE kind = ?1 AND key = ?2",
                [kind.rawValue, trimmed]
            )
        }
        changes?.publish(.contentFilters)
    }

    public func clearAll() {
        _ = try? db.execute("DELETE FROM content_filters")
        changes?.publish(.contentFilters)
    }

    public func allRules() -> [ContentFilterRule] {
        let rows = (try? db.query(
            "SELECT kind, key, label, created_at FROM content_filters ORDER BY created_at DESC, label ASC"
        )) ?? []
        return rows.compactMap { row in
            guard let kindRaw = row[0].text,
                  let kind = ContentFilterRule.Kind(rawValue: kindRaw),
                  let key = row[1].text,
                  let label = row[2].text else { return nil }
            return ContentFilterRule(kind: kind, key: key, label: label, createdAt: Int(row[3].int ?? 0))
        }
    }

    public func isHiddenOrDisliked(videoId: String) -> Bool {
        guard !videoId.isEmpty else { return false }
        let row = try? db.queryOne("""
            SELECT 1 FROM content_filters
            WHERE kind IN (?1, ?2) AND key = ?3
            LIMIT 1
            """, [ContentFilterRule.Kind.hiddenTrack.rawValue, ContentFilterRule.Kind.dislikedTrack.rawValue, videoId])
        return row != nil
    }

    public func isArtistBlocked(_ artist: String) -> Bool {
        let keys = Self.artistKeys(for: artist)
        guard !keys.isEmpty else { return false }
        let placeholders = keys.indices.map { "?\($0 + 2)" }.joined(separator: ",")
        var params: [any SQLBindable] = [ContentFilterRule.Kind.blockedArtist.rawValue]
        params.append(contentsOf: keys)
        let row = try? db.queryOne(
            "SELECT 1 FROM content_filters WHERE kind = ?1 AND key IN (\(placeholders)) LIMIT 1",
            params
        )
        return row != nil
    }

    public func shouldExclude(_ track: Track) -> Bool {
        isHiddenOrDisliked(videoId: track.videoId) || isArtistBlocked(track.artist)
    }

    /// Batch-filters tracks in a single SQLite read.
    public func filter(_ tracks: [Track]) -> [Track] {
        guard !tracks.isEmpty else { return [] }
        let rows = (try? db.query("SELECT kind, key FROM content_filters")) ?? []
        guard !rows.isEmpty else { return tracks }

        var blockedTrackIds = Set<String>()
        var blockedArtists = Set<String>()
        for row in rows {
            guard let kind = row[0].text, let key = row[1].text else { continue }
            if kind == ContentFilterRule.Kind.blockedArtist.rawValue {
                blockedArtists.insert(key)
            } else {
                blockedTrackIds.insert(key)
            }
        }
        guard !blockedTrackIds.isEmpty || !blockedArtists.isEmpty else { return tracks }

        return tracks.filter { track in
            if blockedTrackIds.contains(track.videoId) { return false }
            if !blockedArtists.isEmpty {
                for key in Self.artistKeys(for: track.artist) where blockedArtists.contains(key) {
                    return false
                }
            }
            return true
        }
    }

    private func upsert(kind: ContentFilterRule.Kind, key: String, label: String) {
        _ = try? db.execute("""
            INSERT INTO content_filters(kind, key, label, created_at) VALUES(?1, ?2, ?3, ?4)
            ON CONFLICT(kind, key) DO UPDATE SET label = excluded.label, created_at = excluded.created_at
            """, [kind.rawValue, key, label, clock.unixNow()])
        changes?.publish(.contentFilters)
    }

    public static func artistKey(_ name: String) -> String {
        let primary = Matching.primaryArtist(name)
        if !primary.isEmpty { return primary }
        return name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Extracts normalized artist keys for all credited artists in a string (e.g. `"A, B & C"` -> `["a", "b", "c"]`).
    static func artistKeys(for artistString: String) -> [String] {
        let trimmed = artistString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var seen = Set<String>()
        var out: [String] = []
        let primary = artistKey(trimmed)
        if !primary.isEmpty && seen.insert(primary).inserted { out.append(primary) }
        for part in DiscoveryText.splitArtists(trimmed) {
            let norm = Matching.normalize(part)
            let k = norm.isEmpty ? part.lowercased() : norm
            if !k.isEmpty && seen.insert(k).inserted { out.append(k) }
        }
        return out
    }
}

// MARK: - Followed Artists & New Releases ("What's New")

/// SQLite-backed followed artists and discovered new releases (`followed_artists` & `new_releases` tables).
public final class FollowedArtistsStore: Sendable {
    public let db: SQLiteDatabase
    public let clock: any Clock
    public let changes: ChangeBroadcaster?

    public init(db: SQLiteDatabase, clock: any Clock = SystemClock(), changes: ChangeBroadcaster? = nil) {
        self.db = db
        self.clock = clock
        self.changes = changes
    }

    public func follow(name: String, artistId: String? = nil, thumbnail: String? = nil) {
        let display = DiscoveryText.firstListedArtist(name)
        let cleanName = display.isEmpty ? name.trimmingCharacters(in: .whitespacesAndNewlines) : display
        let key = Self.artistKey(cleanName)
        guard !key.isEmpty else { return }
        let now = clock.unixNow()
        let cleanId = artistId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validId = (cleanId?.isEmpty == false) ? cleanId : nil
        let cleanThumb = (thumbnail?.isEmpty == false) ? thumbnail : nil

        _ = try? db.execute("""
            INSERT INTO followed_artists(artist_key, artist_id, name, thumbnail, followed_at, last_checked_at)
            VALUES(?1, ?2, ?3, ?4, ?5, 0)
            ON CONFLICT(artist_key) DO UPDATE SET
                artist_id = COALESCE(excluded.artist_id, followed_artists.artist_id),
                name = excluded.name,
                thumbnail = COALESCE(excluded.thumbnail, followed_artists.thumbnail)
            """, [key, validId, cleanName, cleanThumb, now])
        changes?.publish(.followedArtists)
    }

    public func unfollow(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let key = Self.artistKey(trimmed)
        _ = try? db.execute(
            "DELETE FROM followed_artists WHERE artist_key = ?1 OR artist_key = ?2",
            [key, trimmed]
        )
        changes?.publish(.followedArtists)
    }

    public func isFollowing(name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let key = Self.artistKey(trimmed)
        let row = try? db.queryOne(
            "SELECT 1 FROM followed_artists WHERE artist_key = ?1 OR artist_key = ?2 LIMIT 1",
            [key, trimmed]
        )
        return row != nil
    }

    public func followedArtists() -> [FollowedArtist] {
        let rows = (try? db.query("""
            SELECT artist_key, artist_id, name, thumbnail, followed_at, last_checked_at
            FROM followed_artists
            ORDER BY followed_at DESC, name ASC
            """)) ?? []
        return rows.compactMap { row in
            guard let key = row[0].text, let name = row[2].text else { return nil }
            return FollowedArtist(
                artistKey: key,
                artistId: row[1].text,
                name: name,
                thumbnail: row[3].text,
                followedAt: Int(row[4].int ?? 0),
                lastCheckedAt: Int(row[5].int ?? 0)
            )
        }
    }

    /// Seeds followed artists from the user's top artists in `liked` and `history`. Returns count of newly followed artists.
    @discardableResult
    public func autoFollowLibraryArtists(limit: Int = 25) -> Int {
        guard limit > 0 else { return 0 }
        let rows = (try? db.query("""
            SELECT artist, thumbnail FROM (
                SELECT t.artist AS artist, t.thumbnail AS thumbnail
                FROM history h JOIN tracks t ON t.video_id = h.video_id
                UNION ALL
                SELECT l.artist AS artist, t.thumbnail AS thumbnail
                FROM liked l LEFT JOIN tracks t ON t.video_id = l.video_id
            )
            WHERE artist IS NOT NULL AND artist <> ''
            """)) ?? []

        struct Candidate {
            var key: String
            var name: String
            var thumbnail: String?
            var count: Int
        }
        var counts: [String: Candidate] = [:]
        for row in rows {
            guard let raw = row[0].text else { continue }
            let display = DiscoveryText.firstListedArtist(raw)
            let key = Self.artistKey(display)
            guard !key.isEmpty else { continue }
            let thumb = row[1].text
            if var c = counts[key] {
                c.count += 1
                if c.thumbnail == nil, let thumb, !thumb.isEmpty { c.thumbnail = thumb }
                counts[key] = c
            } else {
                counts[key] = Candidate(key: key, name: display, thumbnail: (thumb?.isEmpty == false) ? thumb : nil, count: 1)
            }
        }

        let existingKeys = Set(followedArtists().map(\.artistKey))
        let ranked = counts.values
            .filter { !existingKeys.contains($0.key) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .prefix(limit)

        let now = clock.unixNow()
        var added = 0
        _ = try? db.transaction {
            for item in ranked {
                let changed = try db.execute("""
                    INSERT OR IGNORE INTO followed_artists(artist_key, artist_id, name, thumbnail, followed_at, last_checked_at)
                    VALUES(?1, NULL, ?2, ?3, ?4, 0)
                    """, [item.key, item.name, item.thumbnail, now])
                if changed > 0 { added += 1 }
            }
        }
        if added > 0 { changes?.publish(.followedArtists) }
        return added
    }

    /// Returns discovered releases, newest first.
    public func releases(limit: Int = 50) -> [NewReleaseItem] {
        guard limit > 0 else { return [] }
        let rows = (try? db.query("""
            SELECT id, title, artist_name, artist_id, kind, thumbnail, year, discovered_at, seen
            FROM new_releases
            ORDER BY discovered_at DESC, COALESCE(year, '') DESC, rowid DESC
            LIMIT ?1
            """, [limit])) ?? []
        return rows.compactMap { row in
            guard let id = row[0].text, let title = row[1].text, let artistName = row[2].text else { return nil }
            return NewReleaseItem(
                id: id,
                title: title,
                artistName: artistName,
                artistId: row[3].text,
                kind: row[4].text ?? "album",
                thumbnail: row[5].text,
                year: row[6].text,
                discoveredAt: Int(row[7].int ?? 0),
                seen: row[8].int == 1
            )
        }
    }

    public func unseenCount() -> Int {
        Int((try? db.queryOne("SELECT COUNT(*) FROM new_releases WHERE seen = 0"))?[0].int ?? 0)
    }

    public func markAllSeen() {
        let changed = (try? db.execute("UPDATE new_releases SET seen = 1 WHERE seen = 0")) ?? 0
        if changed > 0 { changes?.publish(.followedArtists) }
    }

    public func markSeen(id: String) {
        let changed = (try? db.execute("UPDATE new_releases SET seen = 1 WHERE id = ?1 AND seen = 0", [id])) ?? 0
        if changed > 0 { changes?.publish(.followedArtists) }
    }

    /// Inserts a release if not already stored. Returns `true` if newly inserted.
    @discardableResult
    public func recordRelease(_ item: NewReleaseItem) -> Bool {
        guard !item.id.isEmpty, !item.title.isEmpty else { return false }
        let ts = item.discoveredAt > 0 ? item.discoveredAt : clock.unixNow()
        let changed = (try? db.execute("""
            INSERT OR IGNORE INTO new_releases(id, title, artist_name, artist_id, kind, thumbnail, year, discovered_at, seen)
            VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
            """, [item.id, item.title, item.artistName, item.artistId, item.kind, item.thumbnail, item.year, ts, item.seen ? 1 : 0])) ?? 0
        return changed > 0
    }

    /// Checks up to 12 followed artists (least-recently checked first) for albums & singles via `MusicService`,
    /// stores newly discovered items in `new_releases`, and returns the count of newly discovered releases.
    @discardableResult
    public func refreshReleases(using music: any MusicService) async -> Int {
        let rows = (try? db.query("""
            SELECT artist_key, artist_id, name, thumbnail, followed_at, last_checked_at
            FROM followed_artists
            ORDER BY last_checked_at ASC, followed_at DESC
            LIMIT 12
            """)) ?? []

        let targets: [FollowedArtist] = rows.compactMap { row in
            guard let key = row[0].text, let name = row[2].text else { return nil }
            return FollowedArtist(
                artistKey: key,
                artistId: row[1].text,
                name: name,
                thumbnail: row[3].text,
                followedAt: Int(row[4].int ?? 0),
                lastCheckedAt: Int(row[5].int ?? 0)
            )
        }
        guard !targets.isEmpty else { return 0 }

        var newlyDiscovered = 0
        for artist in targets {
            if Task.isCancelled { break }
            var resolvedId = artist.artistId
            if resolvedId == nil || resolvedId?.isEmpty == true {
                resolvedId = try? await music.artistLookup(name: artist.name)
            }
            let now = clock.unixNow()
            guard let artistId = resolvedId, !artistId.isEmpty else {
                _ = try? db.execute("UPDATE followed_artists SET last_checked_at = ?1 WHERE artist_key = ?2", [now, artist.artistKey])
                continue
            }
            guard let page = try? await music.artist(id: artistId) else {
                _ = try? db.execute(
                    "UPDATE followed_artists SET artist_id = ?1, last_checked_at = ?2 WHERE artist_key = ?3",
                    [artistId, now, artist.artistKey]
                )
                continue
            }
            _ = try? db.execute("""
                UPDATE followed_artists
                SET artist_id = ?1,
                    thumbnail = COALESCE(?2, thumbnail),
                    last_checked_at = ?3
                WHERE artist_key = ?4
                """, [artistId, page.thumbnail, now, artist.artistKey])

            let releaseShelves = page.shelves.filter { shelf in
                let t = shelf.title.lowercased()
                return t.contains("album") || t.contains("single") || t.contains("ep") || t.contains("release")
                    || shelf.items.contains { $0.kind == .album }
            }

            for shelf in releaseShelves {
                let shelfLower = shelf.title.lowercased()
                let isSinglesShelf = shelfLower.contains("single") || shelfLower.contains("ep")
                for item in shelf.items.prefix(8) {
                    guard let releaseId = item.browseId ?? item.playlistId ?? item.videoId, !releaseId.isEmpty else { continue }
                    let kind: String
                    if item.kind == .song || item.kind == .video {
                        kind = "song"
                    } else if isSinglesShelf || item.subtitle.lowercased().contains("single") || item.subtitle.lowercased().contains("ep") {
                        kind = "single"
                    } else {
                        kind = "album"
                    }
                    let year = Self.extractYear(from: item.subtitle)
                    let release = NewReleaseItem(
                        id: releaseId,
                        title: item.title,
                        artistName: page.name.isEmpty ? artist.name : page.name,
                        artistId: artistId,
                        kind: kind,
                        thumbnail: item.thumbnail ?? page.thumbnail,
                        year: year,
                        discoveredAt: clock.unixNow(),
                        seen: false
                    )
                    if recordRelease(release) {
                        newlyDiscovered += 1
                    }
                }
            }
        }

        if newlyDiscovered > 0 {
            changes?.publish(.followedArtists)
        }
        return newlyDiscovered
    }

    public static func artistKey(_ name: String) -> String {
        let primary = Matching.primaryArtist(name)
        if !primary.isEmpty { return primary }
        return name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Extracts a 4-digit release year (`19xx` / `20xx`) from a subtitle such as `"Album · 2026"` or `"2025"`.
    static func extractYear(from subtitle: String) -> String? {
        let tokens = subtitle.components(separatedBy: CharacterSet.decimalDigits.inverted)
        for token in tokens where token.count == 4 {
            if let y = Int(token), (1900...2099).contains(y) {
                return token
            }
        }
        return nil
    }
}

// MARK: - Shared Text Helpers

enum DiscoveryText {
    /// First listed artist preserving original display casing (`"Daft Punk, Pharrell Williams"` -> `"Daft Punk"`).
    static func firstListedArtist(_ s: String) -> String {
        var first = s.split(separator: ",", omittingEmptySubsequences: false).first.map(String.init) ?? s
        first = first.split(separator: ";", omittingEmptySubsequences: false).first.map(String.init) ?? first
        first = first.split(separator: "/", omittingEmptySubsequences: false).first.map(String.init) ?? first
        if let r = first.range(of: " & ") { first = String(first[..<r.lowerBound]) }
        if let r = first.range(of: " feat. ", options: .caseInsensitive) { first = String(first[..<r.lowerBound]) }
        if let r = first.range(of: " ft. ", options: .caseInsensitive) { first = String(first[..<r.lowerBound]) }
        if let r = first.range(of: " featuring ", options: .caseInsensitive) { first = String(first[..<r.lowerBound]) }
        return first.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Splits a multi-artist string into individual credited artist display names.
    static func splitArtists(_ s: String) -> [String] {
        var working = s
        for sep in [" feat. ", " ft. ", " featuring ", " & ", " x ", " X "] {
            working = working.replacingOccurrences(of: sep, with: ",", options: .caseInsensitive)
        }
        working = working.replacingOccurrences(of: ";", with: ",")
        working = working.replacingOccurrences(of: "/", with: ",")
        return working
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
