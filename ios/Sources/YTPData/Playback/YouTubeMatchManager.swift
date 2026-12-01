import Foundation
import YTPCore

/// `YouTubeMatchService` (spec-server 1.1 `/tracks/{id}/youtube`).
public final class YouTubeMatchManager: YouTubeMatchService, Sendable {
    let db: SQLiteDatabase
    let deferred: DeferredResolver
    let missing: MissingAudioRepository
    let tracks: any TrackStore
    let clock: any Clock

    public init(db: SQLiteDatabase, deferred: DeferredResolver, missing: MissingAudioRepository, tracks: any TrackStore, clock: any Clock) {
        self.db = db; self.deferred = deferred; self.missing = missing; self.tracks = tracks; self.clock = clock
    }

    private func requireYouTube() throws {
        if !deferred.youtubeEnabled { throw YTPError.notConfigured(DeferredResolver.youtubeOffMessage) }
    }

    private func stored(_ videoId: String) throws -> Track {
        guard let t = tracks.track(videoId) else { throw YTPError.notFound("not found") }
        return t
    }

    private func compute(_ videoId: String) -> YoutubeMatch {
        let miss = missing.all().contains(videoId)
        if MediaID.isPlexId(videoId) { return YoutubeMatch(kind: .plex, missing: miss) }
        if MediaID.isLibraryOnlyId(videoId) { return YoutubeMatch(kind: .library, missing: miss) }
        if !MediaID.isDeferredId(videoId) {
            if let target = deferred.videoOverride(videoId) { return YoutubeMatch(kind: .picked, track: tracks.track(target), missing: miss) }
            return YoutubeMatch(kind: .selfVideo, track: tracks.track(videoId), missing: miss)
        }
        guard let t = tracks.track(videoId) else { return YoutubeMatch(kind: .unknown, missing: miss) }
        switch deferred.remembered(artist: t.artist, title: t.title) {
        case .some(.some(let id)): return YoutubeMatch(kind: .matched, track: tracks.track(id), missing: miss)
        case .some(.none): return YoutubeMatch(kind: .none, missing: miss)
        case .none: return YoutubeMatch(kind: .unknown, missing: miss)
        }
    }

    public func youtubeMatch(videoId: String) async -> YoutubeMatch { compute(videoId) }

    public func setYouTubeMatch(videoId: String, track: Track) async throws -> YoutubeMatch {
        try requireYouTube()
        if let own = MediaID.ownLibrary(videoId) { throw YTPError.badRequest("This song is only in \(own.sourceId.displayName)") }
        if MediaID.isDeferredId(track.videoId) || MediaID.isLibraryOnlyId(track.videoId) { throw YTPError.badRequest("Pick a YouTube video") }
        tracks.upsert([track])
        if MediaID.isDeferredId(videoId) {
            let t = try stored(videoId)
            deferred.remember(artist: t.artist, title: t.title, videoId: track.videoId)
        } else {
            deferred.setVideoOverride(videoId, target: track.videoId)
        }
        missing.clear(videoId)
        return compute(videoId)
    }

    public func retryYouTubeMatch(videoId: String) async throws -> YoutubeMatch {
        try requireYouTube()
        if let own = MediaID.ownLibrary(videoId) { throw YTPError.badRequest("This song is only in \(own.sourceId.displayName)") }
        if !MediaID.isDeferredId(videoId) {
            deferred.setVideoOverride(videoId, target: nil)
            missing.clear(videoId)
            return compute(videoId)
        }
        let t = try stored(videoId)
        let found = try await deferred.resolve(artist: t.artist, title: t.title, duration: t.duration, force: true)
        if found != nil { missing.clear(videoId) } else { missing.mark(videoId, reason: "no match on YouTube") }
        return compute(videoId)
    }
}
