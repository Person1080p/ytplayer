import Foundation

// Contracts PROVIDED by agent B (YTPPlayback + app engine), consumed by C (cache ids for offline search) and D (UI).

/// The on-device audio cache (original AAC m4a copies, spec-playback 3.4). Implemented by `AudioCacheStore` (YTPPlayback).
public protocol AudioCacheService: Sendable {
    func stats() async -> AudioCacheStats
    /// videoIds with a fresh (offered) copy: used by search fallback and the "Cached" source.
    func freshVideoIDs() async -> Set<String>
    /// Applies the retention (`audioCacheHours`) now; never deletes the current/next item's file.
    func purge() async
    func clear() async
}

/// What server cache sync needs from the audio cache (docs/SYNC.md 7): list finished files, adopt a downloaded MP3 into
/// `audio-cache/pinned/`, evict pinned files. Implemented by `AudioCacheStore` (YTPPlayback).
public protocol AudioCacheSyncing: Sendable {
    /// Every finished file in the cache root and in `pinned/`.
    func syncInventory() async -> [LocalCacheFile]
    /// Moves a verified download into `pinned/` under `fileName` (already sanitized, ends `[videoId].mp3`).
    func adoptPinned(videoId: String, from file: URL, fileName: String) async throws -> URL
    /// nil removes every pinned file.
    func removePinned(_ videoIds: Set<String>?) async
    func pinnedStats() async -> (files: Int, bytes: Int64)
}

/// Access to the picked music folder (security-scoped bookmark + scanner). Implemented in the app target (B).
public protocol FolderAccess: Sendable {
    func state() async -> FolderState
    /// Root URL of the picked folder while access is open, nil otherwise.
    func rootURL() async -> URL?
    /// Saves the bookmark of a folder picked with `UIDocumentPickerViewController` and scans it.
    func pick(folder url: URL) async throws
    func rescan() async
    /// "Stop using this folder": clears the index, picks and art (the files stay).
    func remove() async
}

/// What the UI asks of the player. The app's `PlayerEngine` (B) conforms and is `@Observable`, so screens read
/// `snapshot` directly; D's previews can use a fake.
@MainActor
public protocol PlayerControlling: AnyObject {
    var snapshot: PlayerSnapshot { get }
    var queue: Queue { get }

    func play()
    func pause()
    func toggle()
    /// User "next" (toast "End of queue" at the end).
    func next()
    /// 4 s rule: restart if past 4 s or at index 0.
    func previous()
    /// Clamped to `duration - 0.5`; `snapshot.position` is pinned to the target until the seek completes.
    func seek(to seconds: Double)

    /// List contexts (album, playlist, library, queue, quick-picks): replace the queue and play from `index`.
    func play(tracks: [Track], startingAt index: Int) async
    /// Search/history/radio surfaces: song + automatic radio.
    func playRadio(from track: Track) async
    /// Track menu "Play now / Play next / Add to queue".
    func enqueue(_ tracks: [Track], at: InsertAt) async
    /// Queue screen: tap a row.
    func jump(toIndex index: Int) async
    /// After a source change for this song (audio source sheet): drop cached resolution and reload if it's playing.
    func reloadSource(videoId: String) async
}
