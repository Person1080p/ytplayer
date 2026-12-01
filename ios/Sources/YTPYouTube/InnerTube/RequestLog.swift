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
