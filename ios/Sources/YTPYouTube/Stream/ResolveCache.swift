import Foundation
import YTPCore

/// Resolve cache keyed `videoId|level|client` with TTL `min(4 h, expiresAt − now)` (the URL expiry already has the
/// 5 min margin), plus single-flight: concurrent resolves of the same key share one task (spec-playback 3.2.7).
public actor ResolveCache {
    let clock: any Clock
    private var entries: [String: (value: ResolvedAudio, until: Date)] = [:]
    private var flights: [String: Task<ResolvedAudio, Error>] = [:]

    public init(clock: any Clock) { self.clock = clock }

    public func get(_ key: String) -> ResolvedAudio? {
        guard let e = entries[key] else { return nil }
        if e.until > clock.now() { return e.value }
        entries[key] = nil
        return nil
    }

    public func put(_ key: String, _ value: ResolvedAudio) {
        let until = min(clock.now().addingTimeInterval(4 * 3600), value.expiresAt)
        entries[key] = (value, until)
    }

    public func invalidate(videoId: String) {
        entries = entries.filter { !$0.key.hasPrefix(videoId + "|") }
    }

    /// Runs `work` once per key while in flight; later callers await the same task.
    public func flight(_ key: String, _ work: @escaping @Sendable () async throws -> ResolvedAudio) async throws -> ResolvedAudio {
        if let t = flights[key] { return try await t.value }
        let t = Task { try await work() }
        flights[key] = t
        defer { flights[key] = nil }
        return try await t.value
    }
}
