import Foundation
import YTPCore

/// Factory for everything YTPYouTube provides. Built by the app's composition root (`AppEnvironment`)
/// after the low-level data stores exist (YTPData `DataStore`).
///
/// Every YouTube request goes through the single `governor` (docs/YOUTUBE-BUDGET.md). InnerTube calls do so by
/// construction; stream resolvers do when wrapped with `governed(_:)`. `streams` is the governed InnerTube
/// ladder; a composition root that builds another resolver (embedded yt-dlp, a fallback chain that ends in
/// `innerTubeStreams`) passes the outermost one through `governed(_:)`.
public struct YouTubeStack: Sendable {
    public let client: InnerTubeClient
    public let api: any YouTubeMusicAPI
    public let auth: any YouTubeAuthService
    /// The global YouTube request governor (spacing, priorities, cooldown).
    public let governor: YouTubeGovernor
    /// The raw InnerTube client ladder. Don't hand it to the player unwrapped: use `governed(_:)` or `streams`.
    public let innerTubeStreams: InnerTubeStreamResolver
    /// `governed(innerTubeStreams)`.
    public let streams: any YouTubeStreamResolver
    /// Optional diagnostics (spec-ui 4.8.13): records while `prefs.log_youtube` is on.
    public let requestLog: YouTubeRequestLog
    let cache: any ResponseCacheStore
    let clock: any Clock

    public init(http: any HTTPTransport, settings: any KeyValueStore, secrets: any SecretStore,
                cache: any ResponseCacheStore, clock: any Clock = SystemClock(), random: any RandomSource = SystemRandom(),
                changes: ChangeBroadcaster, notifier: any UserNotifying = SilentNotifier(),
                limits: YouTubeGovernorLimits = YouTubeGovernorLimits()) {
        let log = YouTubeRequestLog(settings: settings)
        let governor = YouTubeGovernor(clock: clock, random: random, settings: settings, notifier: notifier, limits: limits, log: log)
        let client = InnerTubeClient(http: http, settings: settings, secrets: secrets, clock: clock, random: random,
                                     changes: changes, log: log, governor: governor)
        self.governor = governor
        self.client = client
        self.requestLog = log
        self.cache = cache
        self.clock = clock
        self.api = YouTubeMusicClient(client: client, cache: cache, settings: settings, clock: clock, random: random)
        self.auth = YouTubeAuthManager(client: client, settings: settings, secrets: secrets, clock: clock, changes: changes)
        let ladder = InnerTubeStreamResolver(http: GovernedTransport(http, governor: governor), settings: settings, clock: clock,
                                             random: random, log: log)
        self.innerTubeStreams = ladder
        self.streams = GovernedStreamResolver(ladder, governor: governor, store: cache, clock: clock)
    }

    /// Waits for background cache revalidations (tests, simulations).
    public func drainBackground() async { await (api as? YouTubeMusicClient)?.drainBackground() }

    /// Wraps any stream resolver (yt-dlp, a fallback chain, …) so it obeys the governor and the resolve cache.
    /// Wrapping something that already contains `streams` is fine: nested governed resolvers pass through.
    public func governed(_ resolver: any YouTubeStreamResolver) -> any YouTubeStreamResolver {
        if resolver is GovernedStreamResolver { return resolver }
        return GovernedStreamResolver(resolver, governor: governor, store: cache, clock: clock)
    }
}
