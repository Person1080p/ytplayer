import Foundation

/// How a backend puts a prepared item into an `AVPlayer` / `AVQueuePlayer`.
///
/// AVFoundation raises an Objective-C exception (`-[AVPlayerItem _attachToPlayer:]`, "An AVPlayerItem cannot be
/// associated with more than one instance of AVPlayer" / "already in the queue") when an `AVPlayerItem` that was ever
/// associated with a player is inserted again: into another player (the crossfade spare handing the next song to the
/// queue player), or into the same queue player while it already holds or just advanced into it (a song boundary where
/// the engine's load raced the queue player's own advance). Swift can't catch it: the app aborts. Device crash
/// 2026-12 (build 1.0.57, iOS 27): every background song change. The rule here: never insert an item twice; an item
/// that was attached before is replaced by a fresh `AVPlayerItem` on the same asset (the asset keeps its resource
/// loader, so the stream and the cache copy carry on).
public enum ItemAttachPlan: Equatable, Sendable {
    /// The item already is the player's current item (the queue player advanced into it by itself): adopt it, insert
    /// nothing, remove nothing in front of it.
    case keepCurrent
    /// The item already waits in the player's queue: nothing to insert.
    case keepQueued
    /// Never attached to any player: the item itself goes in.
    case insert
    /// Attached before (to this player or another, maybe still detaching): a fresh item on the same asset goes in.
    case insertFresh

    public static func plan(isCurrent: Bool, isQueued: Bool, everAttached: Bool) -> ItemAttachPlan {
        if isCurrent { return .keepCurrent }
        if isQueued { return .keepQueued }
        return everAttached ? .insertFresh : .insert
    }

    /// At the end of an item: the queue player moved on into the prepared next item when that item is now its current
    /// item, or still in its queue (the advance is under way), and hasn't failed. Checked through `currentItem` first:
    /// on iOS 27 the queue player lives in mediaplaybackd and `items()` can be mid-update at the boundary.
    public static func advancedInto(isCurrent: Bool, isQueued: Bool, failed: Bool) -> Bool {
        !failed && (isCurrent || isQueued)
    }
}
