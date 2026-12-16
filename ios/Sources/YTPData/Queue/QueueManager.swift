import Foundation
import YTPCore

/// `QueueService` (spec-server 5): pure mutations in `Queue+Mutations`, persisted per profile under
/// `queue.state` / `queue.state.fresh`, autofill (remaining < 2 -> 15 recommendations) in the background; a top-up
/// that found nothing (offline, YouTube resting) isn't retried for `autofillRetry` seconds.
public actor QueueManager: QueueService, QueueProfileHandling {
    let settings: any KeyValueStore
    let tracks: any TrackStore
    let recommender: Recommender
    let history: HistoryRepository
    let random: any RandomSource
    let changes: ChangeBroadcaster
    let clock: any Clock
    static let autofillRetry: TimeInterval = 120
    private var queue: Queue
    private var filling = false
    private var autofillAfter: Date?

    public init(settings: any KeyValueStore, tracks: any TrackStore, recommender: Recommender, history: HistoryRepository,
                random: any RandomSource, changes: ChangeBroadcaster, clock: any Clock = SystemClock()) {
        self.settings = settings; self.tracks = tracks; self.recommender = recommender; self.history = history
        self.random = random; self.changes = changes; self.clock = clock
        let active = settings.string(SettingsKey.profileActive).flatMap(ListenerProfile.init(rawValue:)) ?? .main
        queue = QueueManager.load(settings, profile: active)
    }

    // MARK: Persistence

    static func load(_ settings: any KeyValueStore, profile: ListenerProfile) -> Queue {
        var q = settings.string(SettingsKey.queue(profile)).flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode(Queue.self, from: $0) } ?? Queue()
        q.profile = profile
        return q
    }

    private func persist(_ q: Queue) {
        guard let data = try? JSONEncoder().encode(q), let s = String(data: data, encoding: .utf8) else { return }
        settings.set(SettingsKey.queue(q.profile), s)
    }

    /// Bump the version, persist, publish.
    private func save() -> Queue {
        queue.version += 1
        persist(queue)
        changes.publish(.queue(queue))
        return queue
    }

    private func commit() -> Queue {
        let snapshot = save()
        maybeAutofill()
        return snapshot
    }

    // MARK: QueueService

    public func current() async -> Queue { queue }

    public func add(_ newTracks: [Track], at: InsertAt) async -> Queue {
        guard !newTracks.isEmpty else { return queue }
        tracks.upsert(newTracks)
        queue.add(newTracks, at: at, uid: { random.queueUID() })
        return commit()
    }

    public func replace(_ newTracks: [Track], index: Int) async -> Queue {
        if newTracks.count <= 50 {
            tracks.upsert(newTracks)
        } else {
            // Large lists (e.g. tapping a song in Library or shuffling Library): upsert only the immediate neighborhood
            // synchronously so playback starts at once, and finish upserting the rest in the background.
            let clamped = max(0, min(index, newTracks.count - 1))
            let lo = max(0, clamped - 5)
            let hi = min(newTracks.count - 1, clamped + 5)
            tracks.upsert(Array(newTracks[lo...hi]))
            let rest = Array(newTracks[..<lo]) + Array(newTracks[(hi + 1)...])
            let store = tracks
            Task.detached(priority: .utility) { store.upsert(rest) }
        }
        queue.replace(newTracks, index: index, uid: { random.queueUID() })
        return commit()
    }

    public func startRadio(from track: Track) async throws -> Queue {
        tracks.upsert([track])
        let exclude = Set(history.recent(limit: 20))
        // Nothing changes until the radio is in: a failed fetch leaves the queue (and playback) as they were.
        let recs = try await recommender.forTrack(track, limit: 30, exclude: exclude)
        if queue.current?.track.videoId == track.videoId {
            // Radio on the song that is playing: it keeps playing (same queue item), only up next is replaced. An
            // empty answer (the recommender swallows network errors) must not wipe up next.
            guard !recs.isEmpty else { throw YTPError.unavailable("No radio songs came back") }
            queue.replaceUpcoming(with: recs, uid: { random.queueUID() })
        } else {
            queue.replace([track] + recs.filter { $0.videoId != track.videoId }, index: 0, uid: { random.queueUID() })
        }
        tracks.upsert(recs)
        queue.autoplay = true
        return commit()
    }

    public func setIndex(_ index: Int) async throws -> Queue {
        guard queue.items.indices.contains(index) else { throw YTPError.badRequest("index out of range") }
        queue.index = index
        return commit()
    }

    public func move(from: Int, to: Int) async -> Queue {
        queue.moveItem(from: from, to: to)
        return commit()
    }

    public func remove(uid: String) async -> Queue {
        queue.remove(uid: uid)
        return commit()
    }

    public func clear(all: Bool) async -> Queue {
        if all { queue.clearAll() } else { queue.clearUpcoming() }
        return commit()
    }

    public func shuffleUpcoming() async -> Queue {
        queue.shuffleUpcoming(using: random)
        return commit()
    }

    public func setAutoplay(_ enabled: Bool) async -> Queue {
        queue.setAutoplay(enabled)
        return commit()
    }

    public func setRepeat(_ mode: RepeatMode) async -> Queue {
        queue.repeatMode = mode
        return commit()
    }

    public func updateTrackArt(videoId: String, thumbnail: String) async {
        var changed = false
        for i in queue.items.indices where queue.items[i].track.videoId == videoId && queue.items[i].track.thumbnail != thumbnail {
            queue.items[i].track.thumbnail = thumbnail
            changed = true
        }
        if changed { _ = save() }
    }

    // MARK: Autofill

    private func maybeAutofill() {
        guard queue.autoplay, !queue.items.isEmpty, queue.remaining < Queue.autofillWhenRemaining, !filling,
              let seed = queue.items.last?.track else { return }
        if let after = autofillAfter, after > clock.now() { return }
        filling = true
        var exclude = Set(queue.items.map(\.track.videoId))
        let recommender = self.recommender
        let history = self.history
        Task.detached(priority: .utility) { [weak self] in
            exclude.formUnion(history.recent(limit: 30))
            let recs = await RequestContext.$priority.withValue(.background) {
                await RequestContext.$origin.withValue("autofill") {
                    (try? await recommender.forTrack(seed, limit: 15, exclude: exclude)) ?? []
                }
            }
            await self?.finishAutofill(recs)
        }
    }

    private func finishAutofill(_ recs: [Track]) {
        filling = false
        autofillAfter = recs.isEmpty ? clock.now().addingTimeInterval(Self.autofillRetry) : nil
        guard !recs.isEmpty, queue.autoplay, queue.remaining < Queue.autofillWhenRemaining else { return }
        tracks.upsert(recs)
        queue.appendAuto(recs, uid: { random.queueUID() })
        _ = save()
    }

    // MARK: QueueProfileHandling

    public func switchProfile(to target: ListenerProfile, persist persistActive: @Sendable () -> Void) async {
        guard queue.profile != target else { return }
        _ = save()
        persistActive()
        var next = QueueManager.load(settings, profile: target)
        next.version = max(next.version, queue.version) + 1
        queue = next
        changes.publish(.queue(queue))
    }

    public func reloadAfterFreshReset() async {
        guard queue.profile == .fresh else { return }
        let version = queue.version + 1
        queue = QueueManager.load(settings, profile: .fresh)
        queue.version = version
        changes.publish(.queue(queue))
    }
}
