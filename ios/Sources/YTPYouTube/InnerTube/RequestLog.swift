import Foundation
import YTPCore

/// In-memory ring buffer of YouTube requests for the optional diagnostics panel (spec-ui 4.8.13, checklist 92).
/// Records only while `prefs.log_youtube` is on. Never stores cookies or headers.
public final class YouTubeRequestLog: @unchecked Sendable {
    public struct Stats: Hashable, Sendable {
        public var requests = 0
        public var cached = 0
        public var timedOut = 0
        public var rateLimited = 0
        public var failed = 0
        public var avgMs = 0
        public var maxMs = 0

        public init(requests: Int = 0, cached: Int = 0, timedOut: Int = 0, rateLimited: Int = 0,
                    failed: Int = 0, avgMs: Int = 0, maxMs: Int = 0) {
            self.requests = requests
            self.cached = cached
            self.timedOut = timedOut
            self.rateLimited = rateLimited
            self.failed = failed
            self.avgMs = avgMs
            self.maxMs = maxMs
        }
    }

    public struct CountRow: Hashable, Sendable, Identifiable {
        public let key: String
        public let count: Int
        public var id: String { key }
        public init(key: String, count: Int) {
            self.key = key
            self.count = count
        }
    }

    public struct Summary: Hashable, Sendable {
        public var lastMinute: Stats
        public var last10Minutes: Stats
        public var lastHour: Stats
        public var peakPerMinute: Int
        public var byOrigin: [CountRow]
        public var byEndpoint: [CountRow]
        public var repeated: [CountRow]

        public init(lastMinute: Stats = Stats(), last10Minutes: Stats = Stats(), lastHour: Stats = Stats(),
                    peakPerMinute: Int = 0, byOrigin: [CountRow] = [], byEndpoint: [CountRow] = [],
                    repeated: [CountRow] = []) {
            self.lastMinute = lastMinute
            self.last10Minutes = last10Minutes
            self.lastHour = lastHour
            self.peakPerMinute = peakPerMinute
            self.byOrigin = byOrigin
            self.byEndpoint = byEndpoint
            self.repeated = repeated
        }
    }

    private let lock = NSLock()
    private var entries: [YtLogEntry] = []
    private let capacity: Int
    private let settings: (any KeyValueStore)?

    public init(settings: (any KeyValueStore)? = nil, capacity: Int = 2000) {
        self.settings = settings
        self.capacity = capacity
    }

    public var isEnabled: Bool { settings?.bool(SettingsKey.logYoutube) ?? true }

    public func record(_ e: YtLogEntry) {
        guard isEnabled else { return }
        lock.withLock {
            entries.append(e)
            if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        }
    }

    func record(kind: String, endpoint: String, detail: String, outcome: String, status: Int?, ms: Int, attempt: Int,
                error: String?, at ts: Int) {
        record(YtLogEntry(ts: ts, kind: kind, endpoint: endpoint, detail: detail, origin: RequestContext.origin,
                          outcome: outcome, status: status, ms: ms, attempt: attempt, error: error))
    }

    /// Newest last.
    public func recent(_ limit: Int = 200) -> [YtLogEntry] { lock.withLock { Array(entries.suffix(limit)) } }

    public func clear() { lock.withLock { entries.removeAll() } }

    /// Stats over entries with `ts >= since` (cooldown waits excluded).
    public func stats(since: Int) -> Stats {
        let list = lock.withLock { entries.filter { $0.ts >= since && $0.kind != "cooldown" } }
        return Self.computeStats(list)
    }

    /// Full analytics summary (matching Web Settings → YouTube Request Log).
    public func summary(now: Int = Int(Date().timeIntervalSince1970)) -> Summary {
        let snapshot = lock.withLock { entries }
        let nonCooldown = snapshot.filter { $0.kind != "cooldown" }
        let hourCutoff = now - 3600
        let lastHourEntries = nonCooldown.filter { $0.ts >= hourCutoff }
        let last10MinEntries = lastHourEntries.filter { $0.ts >= now - 600 }
        let lastMinEntries = last10MinEntries.filter { $0.ts >= now - 60 }

        var perMinuteBuckets: [Int: Int] = [:]
        var originCounts: [String: Int] = [:]
        var endpointCounts: [String: Int] = [:]
        var repeatedCounts: [String: Int] = [:]

        for e in lastHourEntries {
            if e.outcome == "hit" || e.outcome == "stale" { continue }
            let bucket = e.ts / 60
            perMinuteBuckets[bucket, default: 0] += 1
            let origin = e.origin.isEmpty ? "unknown" : e.origin
            originCounts[origin, default: 0] += 1
            let endpoint = "\(e.kind)/\(e.endpoint)"
            endpointCounts[endpoint, default: 0] += 1
            let repeatKey = e.detail.isEmpty ? endpoint : "\(endpoint) \(e.detail)"
            repeatedCounts[repeatKey, default: 0] += 1
        }

        func sortedRows(_ dict: [String: Int], minCount: Int = 1, limit: Int = 15) -> [CountRow] {
            dict.filter { $0.value >= minCount }
                .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                .prefix(limit)
                .map { CountRow(key: $0.key, count: $0.value) }
        }

        return Summary(
            lastMinute: Self.computeStats(lastMinEntries),
            last10Minutes: Self.computeStats(last10MinEntries),
            lastHour: Self.computeStats(lastHourEntries),
            peakPerMinute: perMinuteBuckets.values.max() ?? 0,
            byOrigin: sortedRows(originCounts),
            byEndpoint: sortedRows(endpointCounts),
            repeated: sortedRows(repeatedCounts, minCount: 3)
        )
    }

    /// Formats all buffered entries as newline-separated `.log` lines (oldest first).
    public func formattedLogText() -> String {
        let snapshot = lock.withLock { entries }
        guard !snapshot.isEmpty else { return "# YTP YouTube Request Log (empty)\n" }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        var lines: [String] = []
        lines.reserveCapacity(snapshot.count)
        for e in snapshot {
            let ts = iso.string(from: Date(timeIntervalSince1970: TimeInterval(e.ts)))
            var parts = [
                ts,
                "\(e.kind)/\(e.endpoint)",
                e.outcome + (e.status.map { "(\($0))" } ?? ""),
                "\(e.ms)ms",
            ]
            if e.attempt > 1 { parts.append("try=\(e.attempt)") }
            if !e.origin.isEmpty { parts.append("origin=\(e.origin)") }
            if !e.detail.isEmpty { parts.append("detail=\(e.detail)") }
            if let err = e.error, !err.isEmpty { parts.append("error=\(err)") }
            lines.append(parts.joined(separator: " "))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func computeStats(_ list: [YtLogEntry]) -> Stats {
        var s = Stats()
        var total = 0
        for e in list {
            if e.outcome == "hit" || e.outcome == "stale" { s.cached += 1; continue }
            s.requests += 1
            total += e.ms
            s.maxMs = max(s.maxMs, e.ms)
            switch e.outcome {
            case "timeout": s.timedOut += 1
            case "rate-limited": s.rateLimited += 1
            case "ok", "waited": break
            default: s.failed += 1
            }
        }
        s.avgMs = s.requests > 0 ? total / s.requests : 0
        return s
    }
}
