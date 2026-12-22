import Foundation
import Testing
import YTPCore
@testable import YTPYouTube

@Suite struct RequestLogTests {
    @Test func summaryComputesWindowsPeakAndBreakdowns() {
        let log = YouTubeRequestLog()
        let now = 1_700_003_600

        // Last minute: 2 ok + 1 timeout + 1 cache hit + 1 cooldown (ignored)
        log.record(YtLogEntry(ts: now - 10, kind: "innertube", endpoint: "search", detail: "daft", origin: "search", outcome: "ok", status: 200, ms: 100))
        log.record(YtLogEntry(ts: now - 20, kind: "innertube", endpoint: "search", detail: "daft", origin: "search", outcome: "ok", status: 200, ms: 200))
        log.record(YtLogEntry(ts: now - 30, kind: "innertube", endpoint: "search", detail: "daft", origin: "search", outcome: "timeout", status: nil, ms: 3000, error: "timed out"))
        log.record(YtLogEntry(ts: now - 15, kind: "innertube", endpoint: "browse", detail: "home", origin: "home", outcome: "hit", status: nil, ms: 0))
        log.record(YtLogEntry(ts: now - 5, kind: "cooldown", endpoint: "wait", detail: "", origin: "governor", outcome: "waited", status: nil, ms: 5000))

        // 5 minutes ago: 4 requests in the same minute bucket (new busiest minute = 4)
        let peakBucketStart = ((now - 300) / 60) * 60
        for i in 0..<4 {
            log.record(YtLogEntry(ts: peakBucketStart + i, kind: "stream", endpoint: "player", detail: "vid\(i)", origin: "player", outcome: i == 3 ? "rate-limited" : "ok", status: i == 3 ? 429 : 200, ms: 400))
        }

        // 30 minutes ago: 1 error
        log.record(YtLogEntry(ts: now - 1800, kind: "innertube", endpoint: "next", detail: "radio", origin: "autofill", outcome: "error", status: 500, ms: 500, error: "500"))

        // 2 hours ago: excluded from lastHour
        log.record(YtLogEntry(ts: now - 7200, kind: "innertube", endpoint: "browse", detail: "old", origin: "old", outcome: "ok", status: 200, ms: 50))

        let s = log.summary(now: now)
        #expect(s.lastMinute.requests == 3)
        #expect(s.lastMinute.cached == 1)
        #expect(s.lastMinute.timedOut == 1)
        #expect(s.lastMinute.maxMs == 3000)

        #expect(s.last10Minutes.requests == 7)
        #expect(s.last10Minutes.rateLimited == 1)

        #expect(s.lastHour.requests == 8)
        #expect(s.lastHour.failed == 1)
        #expect(s.peakPerMinute == 4)

        #expect(s.byOrigin.first == YouTubeRequestLog.CountRow(key: "player", count: 4))
        #expect(s.byEndpoint.first == YouTubeRequestLog.CountRow(key: "stream/player", count: 4))
        #expect(s.repeated == [YouTubeRequestLog.CountRow(key: "innertube/search daft", count: 3)])

        let exported = log.formattedLogText()
        #expect(exported.contains("innertube/search"))
        #expect(exported.contains("origin=search"))
        #expect(exported.contains("error=timed out"))
    }
}
