#if os(iOS)
import Foundation
import YTPCore
import YTPYouTube

/// yt-dlp first, the InnerTube ladder as the fallback (ROUND2 item 2). Exposed as a plain `YouTubeStreamResolver`
/// so it can itself be wrapped (e.g. by a global request pacer).
///
/// Falls back when yt-dlp can't load or fails for any reason except:
/// - `.videoGone`: yt-dlp asked YouTube with the same clients; the ladder would get the same answer;
/// - `.cancelled`: nobody wants the result any more.
/// A rate limit falls back too: after a real 429 the shared `RateGate` is tripped, so the ladder fails fast without
/// a request; after a bot check the ladder (its own visitor id) gets one try.
///
/// Recovery step 1 (`options.startAfter` set: the URL that was playing failed) goes straight to the ladder, which
/// starts after that client, so a broken yt-dlp result is never retried in a loop.
final class CompositeStreamResolver: YouTubeStreamResolver, Sendable {
    let primary: any YouTubeStreamResolver
    let fallback: any YouTubeStreamResolver

    init(primary: any YouTubeStreamResolver, fallback: any YouTubeStreamResolver) {
        self.primary = primary
        self.fallback = fallback
    }

    func resolve(videoId: String, level: AudioLevel, options: ResolveOptions) async throws -> ResolvedAudio {
        if options.startAfter != nil {
            return try await fallback.resolve(videoId: videoId, level: level, options: options)
        }
        do {
            return try await primary.resolve(videoId: videoId, level: level, options: options)
        } catch {
            let e = YTPError.wrap(error)
            switch e {
            case .videoGone, .cancelled, .badRequest:
                throw e
            default:
                Log.info("yt-dlp failed for \(videoId) (\(e.message)); trying the InnerTube resolver")
                return try await fallback.resolve(videoId: videoId, level: level, options: options)
            }
        }
    }

    func invalidate(videoId: String) async {
        await primary.invalidate(videoId: videoId)
        await fallback.invalidate(videoId: videoId)
    }
}

enum YtDlpComposition {
    /// The app's YouTube stream resolver: yt-dlp (embedded Python) first, then `youtube.streams` (InnerTube ladder),
    /// sharing the ladder's `RateGate`. The composition root wraps the result in `youtube.governed(_:)` (one governor
    /// slot per resolve; no extra pacing here).
    static func streams(_ youtube: YouTubeStack, settings: any KeyValueStore) -> any YouTubeStreamResolver {
        CompositeStreamResolver(primary: YtDlpStreamResolver(settings: settings, gate: youtube.innerTubeStreams.gate),
                                fallback: youtube.streams)
    }
}
#endif
