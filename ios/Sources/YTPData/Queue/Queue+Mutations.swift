import Foundation
import YTPCore

/// Pure queue mutations, ported verbatim from services/queue.rs (spec-server 5.2, spec-playback 1.9).
public extension Queue {
    /// Songs-left threshold below which autoplay tops the queue up.
    /// Autoplay tops the queue up only when it is nearly empty (one song or less after the current one), so radio
    /// recommendations cost YouTube requests only when they are about to be played (docs/YOUTUBE-BUDGET.md).
    static let autofillWhenRemaining = 2

    private static func item(_ track: Track, auto: Bool, uid: () -> String) -> QueueItem {
        QueueItem(uid: uid(), track: track, auto: auto)
    }

    mutating func add(_ tracks: [Track], at: InsertAt, uid: () -> String) {
        guard !tracks.isEmpty else { return }
        let new = tracks.map { Queue.item($0, auto: false, uid: uid) }
        if items.isEmpty {
            items = new
            index = 0
            return
        }
        switch at {
        case .next:
            let pos = min(index + 1, items.count)
            items.insert(contentsOf: new, at: pos)
        case .now:
            let pos = min(index + 1, items.count)
            items.insert(contentsOf: new, at: pos)
            index = pos
        case .end:
            var pos = items.count
            while pos > index + 1 && items[pos - 1].auto { pos -= 1 }
            items.insert(contentsOf: new, at: pos)
        }
    }

    mutating func replace(_ tracks: [Track], index: Int, uid: () -> String) {
        items = tracks.map { Queue.item($0, auto: false, uid: uid) }
        self.index = max(0, min(index, max(items.count - 1, 0)))
    }

    /// Song radio on the song that is playing: the current item (same uid, so the player keeps it untouched) and what
    /// came before it stay; everything after it becomes `tracks` (the seed and repeats dropped).
    mutating func replaceUpcoming(with tracks: [Track], uid: () -> String) {
        guard items.indices.contains(index) else {
            replace(tracks, index: 0, uid: uid)
            return
        }
        if items.count > index + 1 { items.removeSubrange((index + 1)...) }
        var seen: Set<String> = [items[index].track.videoId]
        for t in tracks where seen.insert(t.videoId).inserted {
            items.append(Queue.item(t, auto: false, uid: uid))
        }
    }

    /// Appends auto items, skipping tracks whose videoId is already queued.
    mutating func appendAuto(_ tracks: [Track], uid: () -> String) {
        var existing = Set(items.map(\.track.videoId))
        for t in tracks where existing.insert(t.videoId).inserted {
            items.append(Queue.item(t, auto: true, uid: uid))
        }
    }

    /// Moves an item; the playing item keeps playing.
    mutating func moveItem(from: Int, to: Int) {
        guard items.indices.contains(from), items.indices.contains(to), from != to else { return }
        let it = items.remove(at: from)
        items.insert(it, at: to)
        if index == from {
            index = to
        } else if from < index && to >= index {
            index -= 1
        } else if from > index && to <= index {
            index += 1
        }
    }

    mutating func remove(uid: String) {
        guard let pos = items.firstIndex(where: { $0.uid == uid }) else { return }
        items.remove(at: pos)
        if pos < index { index -= 1 }
        if index >= items.count { index = max(items.count - 1, 0) }
    }

    /// Drops everything after the current track.
    mutating func clearUpcoming() {
        if items.count > index + 1 { items.removeSubrange((index + 1)...) }
    }

    mutating func clearAll() {
        items.removeAll()
        index = 0
    }

    /// Uniform shuffle of `items[min(index+1, count)...]` only.
    mutating func shuffleUpcoming(using random: any RandomSource) {
        let start = min(index + 1, items.count)
        guard items.count - start > 1 else { return }
        let tail = random.shuffled(Array(items[start...]))
        items.replaceSubrange(start..., with: tail)
    }

    /// Turning autoplay off also drops pending auto items after the current one.
    mutating func setAutoplay(_ enabled: Bool) {
        autoplay = enabled
        if !enabled {
            let keep = index + 1
            var i = 0
            items = items.filter { it in
                defer { i += 1 }
                return i < keep || !it.auto
            }
        }
    }
}
