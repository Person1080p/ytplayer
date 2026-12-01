import Foundation

/// Multi-subscriber fan-out of `DataChange` (replaces SSE). Thread-safe; `publish` never blocks.
public final class ChangeBroadcaster: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<DataChange>.Continuation] = [:]

    public init() {}

    /// A new stream of every change published after this call.
    public func changes() -> AsyncStream<DataChange> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<DataChange>.makeStream(bufferingPolicy: .bufferingNewest(64))
        lock.withLock { continuations[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { _ = self.continuations.removeValue(forKey: id) }
        }
        return stream
    }

    public func publish(_ change: DataChange) {
        let targets = lock.withLock { Array(continuations.values) }
        for c in targets { c.yield(change) }
    }
}
