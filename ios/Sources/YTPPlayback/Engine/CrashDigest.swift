import Foundation

/// Turns MetricKit diagnostics into short diagnostics-log lines (the app side is `MetricKitReporter`, iOS only).
/// MetricKit frames are not symbolicated: `binary +offset` (offset into the binary's text segment), enough to tell an
/// AVFoundation exception from a YTP trap and to symbolicate later against the build.
public enum CrashDigest {
    /// The first `limit` frames of the attributed thread (the crashing one; else the first thread) of an
    /// `MXCallStackTree.jsonRepresentation()`, innermost first. Each root frame's first sub-frame is its caller.
    public static func topFrames(callStackTreeJSON data: Data, limit: Int = 8) -> [String] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let stacks = root["callStacks"] as? [[String: Any]], !stacks.isEmpty else { return [] }
        let stack = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks[0]
        guard var frame = (stack["callStackRootFrames"] as? [[String: Any]])?.first else { return [] }
        var out: [String] = []
        while out.count < limit {
            let name = frame["binaryName"] as? String ?? "?"
            let offset = (frame["offsetIntoBinaryTextSegment"] as? NSNumber)?.int64Value
            out.append(offset.map { "\(name) +\($0)" } ?? name)
            guard let next = (frame["subFrames"] as? [[String: Any]])?.first else { break }
            frame = next
        }
        return out
    }

    /// `EXC_CRASH (SIGABRT)`-style names for the Mach exception type and signal MetricKit reports as numbers.
    public static func exceptionName(_ type: Int?) -> String {
        guard let type else { return "?" }
        let names = [1: "EXC_BAD_ACCESS", 2: "EXC_BAD_INSTRUCTION", 3: "EXC_ARITHMETIC", 4: "EXC_EMULATION",
                     5: "EXC_SOFTWARE", 6: "EXC_BREAKPOINT", 10: "EXC_CRASH", 11: "EXC_RESOURCE", 12: "EXC_GUARD"]
        return names[type] ?? "exception \(type)"
    }

    public static func signalName(_ signal: Int?) -> String {
        guard let signal else { return "?" }
        let names = [4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT", 8: "SIGFPE", 9: "SIGKILL", 10: "SIGBUS", 11: "SIGSEGV",
                     13: "SIGPIPE", 15: "SIGTERM"]
        return names[signal] ?? "signal \(signal)"
    }

    /// One line per non-zero background exit reason of an `MXAppExitMetric` (jetsam = memory pressure / limit,
    /// watchdog, a background task held too long, ...), e.g. `memory limit 2`.
    public static func exitLine(_ counts: [(String, Int)]) -> String? {
        let parts = counts.filter { $0.1 > 0 }.map { "\($0.0) \($0.1)" }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}
