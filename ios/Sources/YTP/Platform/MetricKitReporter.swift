#if os(iOS)
import Foundation
import MetricKit
import YTPCore
import YTPPlayback

/// Puts MetricKit's crash, hang, CPU and disk diagnostics, and the daily background exit counts (memory limit /
/// jetsam, watchdog, background task timeouts), into the playback diagnostics log on the launch after they happened,
/// so a playback stop that was really a dead process shows up in the user's export with its cause.
///
/// MetricKit calls the subscriber on a background queue: this class is deliberately not main-actor isolated (a
/// main-actor subscriber would trap there under Swift 6). `PlaybackDiagnostics` is thread safe.
final class MetricKitReporter: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = MetricKitReporter()

    private let lock = NSLock()
    private var started = false
    private static let seenKey = "metrickit.seen"

    /// Subscribes and logs the diagnostics iOS already holds from earlier sessions (once each).
    func start() {
        let first = lock.withLock { () -> Bool in
            defer { started = true }
            return !started
        }
        guard first else { return }
        let manager = MXMetricManager.shared
        manager.add(self)
        log(manager.pastDiagnosticPayloads)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        log(payloads)
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        for p in payloads {
            guard let exits = p.applicationExitMetrics, firstTime(key(p.timeStampEnd, "exit")) else { continue }
            let bg = exits.backgroundExitData
            let line = CrashDigest.exitLine([
                ("memory limit (jetsam)", bg.cumulativeMemoryResourceLimitExitCount),
                ("memory pressure (jetsam)", bg.cumulativeMemoryPressureExitCount),
                ("watchdog", bg.cumulativeAppWatchdogExitCount),
                ("background task timeout", bg.cumulativeBackgroundTaskAssertionTimeoutExitCount),
                ("CPU limit", bg.cumulativeCPUResourceLimitExitCount),
                ("locked file", bg.cumulativeSuspendedWithLockedFileExitCount),
                ("crash (abnormal)", bg.cumulativeAbnormalExitCount),
                ("bad access", bg.cumulativeBadAccessExitCount),
                ("illegal instruction", bg.cumulativeIllegalInstructionExitCount),
            ])
            if let line {
                record("background exits \(Self.day(p.timeStampBegin))–\(Self.day(p.timeStampEnd)): \(line)")
            }
        }
    }

    private func log(_ payloads: [MXDiagnosticPayload]) {
        for p in payloads {
            for (i, c) in (p.crashDiagnostics ?? []).enumerated()
            where firstTime(key(p.timeStampEnd, "crash\(i)", c.metaData.applicationBuildVersion, c.signal, c.exceptionType)) {
                var line = "CRASH (MetricKit, \(Self.day(p.timeStampBegin))–\(Self.day(p.timeStampEnd))) build \(c.metaData.applicationBuildVersion)"
                    + " iOS \(c.metaData.osVersion): \(CrashDigest.exceptionName(c.exceptionType?.intValue))"
                    + " (\(CrashDigest.signalName(c.signal?.intValue)))"
                if let code = c.exceptionCode { line += " code \(code)" }
                if let reason = c.terminationReason { line += " · termination \(reason)" }
                if let objc = c.exceptionReason {
                    line += " · \(objc.exceptionName) \(objc.className): \(objc.composedMessage)"
                }
                if let vm = c.virtualMemoryRegionInfo { line += " · vm \(vm.prefix(120))" }
                line += " · frames: " + CrashDigest.topFrames(callStackTreeJSON: c.callStackTree.jsonRepresentation(), limit: 10)
                    .joined(separator: " ← ")
                record(line)
            }
            for h in p.hangDiagnostics ?? [] where firstTime(key(p.timeStampEnd, "hang", h.metaData.applicationBuildVersion, nil, nil)) {
                record("HANG \(Int(h.hangDuration.converted(to: .seconds).value)) s (MetricKit, \(Self.day(p.timeStampEnd))) build "
                    + "\(h.metaData.applicationBuildVersion): "
                    + CrashDigest.topFrames(callStackTreeJSON: h.callStackTree.jsonRepresentation(), limit: 8).joined(separator: " ← "))
            }
            for d in p.cpuExceptionDiagnostics ?? [] where firstTime(key(p.timeStampEnd, "cpu", d.metaData.applicationBuildVersion, nil, nil)) {
                record("CPU exception \(Int(d.totalCPUTime.converted(to: .seconds).value)) s CPU in "
                    + "\(Int(d.totalSampledTime.converted(to: .seconds).value)) s (MetricKit, \(Self.day(p.timeStampEnd))): "
                    + CrashDigest.topFrames(callStackTreeJSON: d.callStackTree.jsonRepresentation(), limit: 6).joined(separator: " ← "))
            }
            for d in p.diskWriteExceptionDiagnostics ?? [] where firstTime(key(p.timeStampEnd, "disk", d.metaData.applicationBuildVersion, nil, nil)) {
                record("disk write exception \(Int(d.totalWritesCaused.converted(to: .megabytes).value)) MB (MetricKit, \(Self.day(p.timeStampEnd)))")
            }
        }
    }

    private func record(_ text: String) {
        PlaybackDiagnostics.shared.record("metrickit", text, important: true)
        Log.warn("metrickit: \(text)")
    }

    // MARK: once each (pastDiagnosticPayloads returns the same payloads on every launch)

    private func key(_ end: Date, _ kind: String, _ build: String? = nil, _ signal: NSNumber? = nil, _ type: NSNumber? = nil) -> String {
        "\(kind)|\(Int(end.timeIntervalSince1970))|\(build ?? "")|\(signal?.intValue ?? -1)|\(type?.intValue ?? -1)"
    }

    private func firstTime(_ key: String) -> Bool {
        lock.withLock {
            let d = UserDefaults.standard
            var seen = d.stringArray(forKey: Self.seenKey) ?? []
            guard !seen.contains(key) else { return false }
            seen.append(key)
            d.set(Array(seen.suffix(200)), forKey: Self.seenKey)
            return true
        }
    }

    private static func day(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }
}
#endif
