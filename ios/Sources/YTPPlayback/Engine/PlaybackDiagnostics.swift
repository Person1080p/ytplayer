import Foundation
import YTPCore

/// Always-on ring buffer of player and track-boundary events (the last `capacity`), kept in memory and mirrored to a
/// small text file so the events before a suspension or a relaunch survive. Independent of the YouTube request log.
/// Settings → Advanced → Playback diagnostics shows it and shares it as a .txt (tokens redacted).
///
/// The file is append-only: an important event (app state changes, track boundaries, loads, background-task begin/end,
/// errors; `isImportant`) is written synchronously together with everything recorded before it, so the last events
/// before the process dies are on disk (device crash 2026-12: the events before the abort were lost when the file was
/// only rewritten every 5 s). Other events are appended within `flushInterval`. The file is compacted back to the last
/// `capacity` events (an atomic rewrite) once it holds twice that.
///
/// At `attach`, a previous session that ended without a clean stop while playback was wanted is reported
/// (`uncleanEnd`): "previous session ended unexpectedly at …".
public final class PlaybackDiagnostics: @unchecked Sendable {
    public static let shared = PlaybackDiagnostics()

    public struct Event: Hashable, Sendable {
        public var at: Date
        /// `fg` / `bg` (app state when it was recorded).
        public var state: String
        public var kind: String
        public var text: String
        public init(at: Date, state: String, kind: String, text: String) {
            self.at = at; self.state = state; self.kind = kind; self.text = text
        }
    }

    public let capacity: Int
    public static let flushInterval: TimeInterval = 1
    /// Text of the `app` event that marks a deliberate end (app terminating): a session ending on it ended cleanly.
    public static let cleanStopPrefix = "clean stop"
    /// Kind of the play-intent events (`on …` / `off …`): a session whose last intent was `off` may be suspended and
    /// ended by iOS at any time without that being unexpected.
    public static let intentKind = "intent"

    private let lock = NSLock()
    private var ring: [Event] = []
    /// Index of the oldest event once the ring is full.
    private var head = 0
    private var file: URL?
    private var flushPending = false
    /// Events recorded but not in the file yet (oldest first).
    private var unwritten: [Event] = []
    /// Serialises file writes (taken before `lock`, never inside it).
    private let fileLock = NSLock()
    private var handle: FileHandle?
    private var linesInFile = 0
    private var appState = "fg"
    private var secrets: [String] = []
    private let io = DispatchQueue(label: "ytp.playback-diagnostics", qos: .utility)

    public init(capacity: Int = 500) {
        self.capacity = max(10, capacity)
    }

    /// Mirrors the buffer to `url` (the events already there from earlier runs are loaded first).
    public func attach(file url: URL) {
        let previous = (try? String(contentsOf: url, encoding: .utf8)).map(Self.parse) ?? []
        let unclean = Self.uncleanEnd(previous)
        fileLock.withLock {
            lock.withLock {
                file = url
                let current = orderedLocked()
                ring = Array((previous + current).suffix(capacity))
                head = 0
                // Events recorded before the attach go to the file with the next write.
                unwritten = current
            }
            linesInFile = previous.count
            closeHandleLocked()
        }
        record("app", "diagnostics attached")
        if let e = unclean {
            record("app", "previous session ended unexpectedly at \(Self.timeFormatter.string(from: e.at)) while playback was wanted "
                + "(no clean stop; last event: [\(e.state)] \(e.kind) \(e.text.prefix(160))). A crash report follows if MetricKit has one.")
        }
    }

    /// The last event of a previous session that ended without a clean stop while playback was wanted (its last play
    /// intent was on), nil when it ended cleanly, paused (iOS may suspend and end a paused app at will), never played
    /// or is empty. Only the last session counts (from its `diagnostics attached`).
    public static func uncleanEnd(_ previous: [Event]) -> Event? {
        guard let last = previous.last else { return nil }
        if last.kind == "app" && last.text.hasPrefix(cleanStopPrefix) { return nil }
        let start = previous.lastIndex { $0.kind == "app" && $0.text.hasPrefix("diagnostics attached") } ?? previous.startIndex
        let session = previous[start...]
        if let intent = session.last(where: { $0.kind == intentKind }) {
            return intent.text.hasPrefix("off") ? nil : last
        }
        // A log from a build without intent events: playing if a song was loaded with play intent after the last pause.
        guard let load = session.lastIndex(where: { ($0.kind == "load" || $0.kind == "gapless") && !$0.text.hasSuffix(" paused") })
        else { return nil }
        if let pause = session.lastIndex(where: { $0.kind == "pause" }), pause > load { return nil }
        return last
    }

    /// Events written synchronously with everything before them (see the type's comment).
    public static func isImportant(kind: String) -> Bool {
        if kind.contains("[") || kind.contains("failed") { return true }
        return importantKinds.contains(kind)
    }

    static let importantKinds: Set<String> = [
        "app", "boundary", "ended", "bgtask", "advance", "gapless", "load", "rebuild", "recovery", "recover", "pipeline",
        "session", "queue", "intent", "halted", "crash", "metrickit", "item failed", "load failed", "preload failed",
    ]

    /// The app moved to the foreground (`fg`) or the background (`bg`): stamped on every later event.
    public func setAppState(_ state: String) {
        lock.withLock { appState = state }
    }

    /// Values (tokens, keys) that must never appear in an export, whatever text carried them.
    public func addSecret(_ value: String?) {
        guard let value, value.count >= 4 else { return }
        lock.withLock { if !secrets.contains(value) { secrets.append(value) } }
    }

    /// `important`: write it (and everything before it) to the file before returning; nil decides by `isImportant`.
    public func record(_ kind: String, _ text: String, at: Date = Date(), important: Bool? = nil) {
        let now = important ?? Self.isImportant(kind: kind)
        let schedule: Bool = lock.withLock {
            let e = Event(at: at, state: appState, kind: kind, text: Self.oneLine(text))
            if ring.count < capacity {
                ring.append(e)
            } else {
                ring[head] = e
                head = (head + 1) % capacity
            }
            guard file != nil else { return false }
            unwritten.append(e)
            guard !now, !flushPending else { return false }
            flushPending = true
            return true
        }
        if now {
            writePending()
        } else if schedule {
            io.asyncAfter(deadline: .now() + Self.flushInterval) { [weak self] in self?.writePending() }
        }
    }

    /// Oldest first.
    public func events() -> [Event] {
        lock.withLock { orderedLocked() }
    }

    public func clear() {
        fileLock.withLock {
            lock.withLock {
                ring = []
                head = 0
                unwritten = []
            }
            rewriteLocked()
        }
    }

    /// Writes what is pending now, synchronously (on the way to the background, before a possible suspension).
    public func flush() {
        writePending()
    }

    /// The whole log as text for sharing: a header, then one line per event, oldest first, secrets redacted.
    public func exportText(header: String) -> String {
        let (list, secrets) = lock.withLock { (orderedLocked(), self.secrets) }
        var out = header.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        out += "events: \(list.count) (newest last)\n\n"
        for e in list { out += Self.displayLine(e) + "\n" }
        return Self.redact(out, secrets: secrets)
    }

    // MARK: formatting

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()

    /// `12-07 21:04:11.250 [bg] kind  text`
    public static func displayLine(_ e: Event) -> String {
        "\(timeFormatter.string(from: e.at)) [\(e.state)] \(e.kind)  \(e.text)"
    }

    /// Display line with secrets redacted (the list in Settings).
    public func displayLines() -> [String] {
        let (list, secrets) = lock.withLock { (orderedLocked(), self.secrets) }
        return list.map { Self.redact(Self.displayLine($0), secrets: secrets) }
    }

    /// `scheme://host:port/first-path-part…` with no query (where a URL points without its tokens).
    public static func describe(_ url: URL) -> String {
        if url.isFileURL { return "file …/\(url.lastPathComponent)" }
        let port = url.port.map { ":\($0)" } ?? ""
        let parts = url.path.split(separator: "/").prefix(2).joined(separator: "/")
        return "\(url.scheme ?? "?")://\(url.host ?? "?")\(port)/\(parts)\(url.path.split(separator: "/").count > 2 ? "/…" : "")"
    }

    private static let tokenPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(?i)(x-plex-token|x-emby-token|api_key|apikey|access_token|accesstoken|token|authorization|sig|lsig|signature|pot|key)([=:]\\s*)([^&\\s\"',;]+)")

    /// Query/header style secrets (`X-Plex-Token=…`, `api_key=…`, `token: …`) and every registered secret value.
    public static func redact(_ s: String, secrets: [String] = []) -> String {
        var out = s
        for secret in secrets where !secret.isEmpty { out = out.replacingOccurrences(of: secret, with: "‹redacted›") }
        guard let re = tokenPattern else { return out }
        let range = NSRange(out.startIndex..<out.endIndex, in: out)
        return re.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "$1$2‹redacted›")
    }

    static func oneLine(_ s: String) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
        return flat.count > 600 ? String(flat.prefix(600)) + "…" : flat
    }

    // MARK: file

    private func orderedLocked() -> [Event] {
        ring.count < capacity ? ring : Array(ring[head...] + ring[..<head])
    }

    /// Appends the events not in the file yet; compacts the file once it holds twice the capacity.
    private func writePending() {
        fileLock.withLock {
            let (url, batch, secrets): (URL?, [Event], [String]) = lock.withLock {
                flushPending = false
                let b = unwritten
                unwritten = []
                return (file, b, self.secrets)
            }
            guard let url, !batch.isEmpty else { return }
            if linesInFile + batch.count > capacity * 2 {
                rewriteLocked()
                return
            }
            if handle == nil {
                if !FileManager.default.fileExists(atPath: url.path) {
                    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    _ = FileManager.default.createFile(atPath: url.path, contents: nil)
                    linesInFile = 0
                }
                handle = try? FileHandle(forWritingTo: url)
                _ = try? handle?.seekToEnd()
            }
            guard let handle else { return }
            do {
                try handle.write(contentsOf: Data(Self.fileText(batch, secrets: secrets).utf8))
                linesInFile += batch.count
            } catch {
                closeHandleLocked()
            }
        }
    }

    /// Rewrites the file atomically with the ring (fileLock held).
    private func rewriteLocked() {
        let (url, list, secrets): (URL?, [Event], [String]) = lock.withLock {
            unwritten = []
            return (file, orderedLocked(), self.secrets)
        }
        guard let url else { return }
        closeHandleLocked()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(Self.fileText(list, secrets: secrets).utf8).write(to: url, options: .atomic)
        linesInFile = list.count
    }

    private func closeHandleLocked() {
        try? handle?.close()
        handle = nil
    }

    static func fileText(_ list: [Event], secrets: [String]) -> String {
        var text = ""
        text.reserveCapacity(list.count * 120)
        for e in list {
            text += "\(Int64((e.at.timeIntervalSince1970 * 1000).rounded()))\t\(e.state)\t\(e.kind)\t\(Self.redact(e.text, secrets: secrets))\n"
        }
        return text
    }

    /// Lines written by `writeFile` back into events (malformed lines are skipped).
    static func parse(_ text: String) -> [Event] {
        text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard f.count == 4, let ms = Int64(f[0]) else { return nil }
            return Event(at: Date(timeIntervalSince1970: Double(ms) / 1000), state: String(f[1]), kind: String(f[2]), text: String(f[3]))
        }
    }
}
