#if os(iOS)
import AppIntents
import Foundation
import YTPCore
import YTPWidgetShared

// Shortcuts / Siri actions (docs/CAR.md) and voice search ("Play Oblivion by Grimes on YTP Music").
// `AudioPlaybackIntent` lets iOS run them in the background (the app is launched or woken without coming to
// the screen) and start audio from there, with no special Siri entitlement needed.
//
// Shortcuts & Siri only see them through the build-time `Metadata.appintents` folder in the .app, which
// Xcode's `appintentsmetadataprocessor` writes; the Linux xtool build doesn't, so scripts/package-ipa.sh
// fetches it from the Mac mini (scripts/mac-appintents-metadata.sh). Keep titles, phrases and parameters
// literal: the processor reads them from the compiler's const values, not by running the code.
//
// The types must be `public` and referenced from live code (`PlaybackIntents.register()` in `AppDelegate`):
// `YTP` is built as a SwiftPM library and linked into the app in release mode (`-O -whole-module-optimization`),
// where unreferenced `internal` types are stripped out of the binary along with `AppIntents.framework` itself,
// leaving Shortcuts with metadata pointing at types that don't exist at runtime.

// MARK: - Song Entity & Voice Search Query

public struct YTPSongEntity: AppEntity, Sendable {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Song")
    public static let defaultQuery = YTPSongQuery()

    public let id: String
    public let title: String
    public let artist: String

    public init(id: String, title: String, artist: String) {
        self.id = id
        self.title = title
        self.artist = artist
    }

    init(track: Track) {
        self.id = track.videoId
        self.title = track.title
        self.artist = track.artist
    }

    public var displayRepresentation: DisplayRepresentation {
        let subtitle: LocalizedStringResource? = artist.isEmpty ? nil : "\(artist)"
        return DisplayRepresentation(title: "\(title)", subtitle: subtitle)
    }
}

public struct YTPSongQuery: EntityStringQuery, Sendable {
    public init() {}

    @MainActor
    public func entities(for identifiers: [String]) async throws -> [YTPSongEntity] {
        let env = AppEnvironment.shared
        var out: [YTPSongEntity] = []
        for id in identifiers {
            if let track = env.store.tracks.track(id) {
                out.append(YTPSongEntity(track: track))
            } else if let track = try? await env.data.music.track(videoId: id) {
                out.append(YTPSongEntity(track: track))
            }
        }
        return out
    }

    @MainActor
    public func entities(matching string: String) async throws -> [YTPSongEntity] {
        let (_, tracks) = await AppEnvironment.shared.player.voiceSearchTracks(query: string, limit: 8)
        return tracks.map(YTPSongEntity.init(track:))
    }

    @MainActor
    public func suggestedEntities() async throws -> [YTPSongEntity] {
        let tracks = await AppEnvironment.shared.player.suggestedVoiceTracks(limit: 12)
        return tracks.map(YTPSongEntity.init(track:))
    }
}

// MARK: - Playback & Voice Search Intents

public struct PlayYTPIntent: AudioPlaybackIntent {
    public static let title: LocalizedStringResource = "Play YTP Music"
    public static let description = IntentDescription(
        "Resumes the last song in YTP Music, or shuffles your library when nothing is queued. Runs in the background, so it can start the music when the phone connects to the car.",
        categoryName: "Playback")

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        switch await AppEnvironment.shared.player.playFromIntent() {
        case .resumed, .shuffledLibrary: return .result()
        case .nothingToPlay: throw IntentError.nothingToPlay
        }
    }
}

public struct PauseYTPIntent: AudioPlaybackIntent {
    public static let title: LocalizedStringResource = "Pause YTP Music"
    public static let description = IntentDescription("Pauses YTP Music.", categoryName: "Playback")

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        AppEnvironment.shared.player.pause(from: "shortcut")
        return .result()
    }
}

public struct PlaySongYTPIntent: AudioPlaybackIntent {
    public static let title: LocalizedStringResource = "Play Song on YTP Music"
    public static let description = IntentDescription(
        "Finds and plays a song on YTP Music in the background (for example, \"Play Oblivion by Grimes on YTP Music\").",
        categoryName: "Playback")

    @Parameter(title: "Song", requestValueDialog: "Which song would you like to play?")
    public var song: YTPSongEntity

    public static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$song) on YTP Music")
    }

    public init() {}

    public init(song: YTPSongEntity) {
        self.song = song
    }

    @MainActor
    public func perform() async throws -> some IntentResult & ProvidesDialog {
        let track = await AppEnvironment.shared.player.playFromVoiceEntity(
            videoId: song.id,
            fallbackTitle: song.title,
            fallbackArtist: song.artist
        )
        let spoken = track.artist.isEmpty ? "Playing \(track.title)" : "Playing \(track.title) by \(track.artist)"
        return .result(dialog: "\(spoken)")
    }
}

public struct SearchAndPlayYTPIntent: AudioPlaybackIntent {
    public static let title: LocalizedStringResource = "Search and Play on YTP Music"
    public static let description = IntentDescription(
        "Searches YTP Music for a song or artist (for example, \"Oblivion by Grimes\") and starts playing immediately.",
        categoryName: "Playback")

    @Parameter(title: "Query", requestValueDialog: "What would you like to play?")
    public var query: String

    @Parameter(title: "Artist")
    public var artist: String?

    public static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$query) on YTP Music") {
            \.$artist
        }
    }

    public init() {}

    public init(query: String, artist: String? = nil) {
        self.query = query
        self.artist = artist
    }

    @MainActor
    public func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let result = await AppEnvironment.shared.player.playFromVoiceSearch(query: query, artist: artist) else {
            throw IntentError.noSearchResults(query)
        }
        let track = result.played
        let spoken: String
        if result.artistMix, !track.artist.isEmpty {
            spoken = "Playing songs by \(track.artist)"
        } else if !track.artist.isEmpty {
            spoken = "Playing \(track.title) by \(track.artist)"
        } else {
            spoken = "Playing \(track.title)"
        }
        return .result(dialog: "\(spoken)")
    }
}

public enum IntentError: Error, CustomLocalizedStringResourceConvertible {
    case nothingToPlay
    case noSearchResults(String)

    public var localizedStringResource: LocalizedStringResource {
        switch self {
        case .nothingToPlay:
            "Nothing to play yet. Play a song in YTP Music or add songs to your library first."
        case .noSearchResults(let query):
            "Couldn't find \"\(query)\" on YTP Music."
        }
    }
}

// MARK: - App Shortcuts & Package Registration

public struct YTPMainIntentsPackage: AppIntentsPackage {
    public static var includedPackages: [any AppIntentsPackage.Type] {
        [YTPWidgetIntentsPackage.self]
    }
}

public struct YTPShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PlayYTPIntent(),
                    phrases: ["Play \(.applicationName)", "Resume \(.applicationName)", "Play music in \(.applicationName)"],
                    shortTitle: "Play",
                    systemImageName: "play.fill")
        AppShortcut(intent: PauseYTPIntent(),
                    phrases: ["Pause \(.applicationName)", "Stop \(.applicationName)"],
                    shortTitle: "Pause",
                    systemImageName: "pause.fill")
        AppShortcut(intent: PlaySongYTPIntent(),
                    phrases: [
                        "Play \(\.$song) on \(.applicationName)",
                        "Play \(\.$song) in \(.applicationName)",
                        "Listen to \(\.$song) on \(.applicationName)"
                    ],
                    shortTitle: "Play Song",
                    systemImageName: "music.note")
        AppShortcut(intent: SearchAndPlayYTPIntent(),
                    phrases: [
                        "Search and play on \(.applicationName)",
                        "Search \(.applicationName)"
                    ],
                    shortTitle: "Voice Search",
                    systemImageName: "magnifyingglass")
        AppShortcut(intent: NextTrackYTPIntent(),
                    phrases: ["Next song on \(.applicationName)", "Skip song on \(.applicationName)", "Next track in \(.applicationName)"],
                    shortTitle: "Next Song",
                    systemImageName: "forward.fill")
        AppShortcut(intent: PreviousTrackYTPIntent(),
                    phrases: ["Previous song on \(.applicationName)", "Go back in \(.applicationName)"],
                    shortTitle: "Previous Song",
                    systemImageName: "backward.fill")
        AppShortcut(intent: TogglePlaybackYTPIntent(),
                    phrases: ["Toggle \(.applicationName)"],
                    shortTitle: "Play/Pause",
                    systemImageName: "playpause.fill")
    }

    public static let shortcutTileColor: ShortcutTileColor = .red
}

enum PlaybackIntents {
    /// Kept alive across the process lifetime so release WMO + linker dead-stripping cannot drop the
    /// `AudioPlaybackIntent` / `AppEntity` / `AppShortcutsProvider` / `AppIntentsPackage` conformances
    /// or `AppIntents.framework`.
    @MainActor private static var retainedIntents: [any AudioPlaybackIntent.Type] = []
    @MainActor private static var retainedEntities: [any AppEntity.Type] = []
    @MainActor private static var retainedQueries: [any EntityStringQuery.Type] = []
    @MainActor private static var retainedProvider: (any AppShortcutsProvider.Type)?
    @MainActor private static var retainedPackage: (any AppIntentsPackage.Type)?

    @MainActor
    @inline(never)
    static func register() {
        let bridge = YTPWidgetPlaybackBridge.shared
        bridge.onToggle = { await AppEnvironment.shared.player.toggleFromWidget() }
        bridge.onSetPlaying = { playing in await AppEnvironment.shared.player.setPlayingFromWidget(playing) }
        bridge.onNext = { await AppEnvironment.shared.player.nextFromWidget() }
        bridge.onPrevious = { await AppEnvironment.shared.player.previousFromWidget() }

        WidgetIntentsRegistry.retain()
        retainedIntents = [
            PlayYTPIntent.self,
            PauseYTPIntent.self,
            PlaySongYTPIntent.self,
            SearchAndPlayYTPIntent.self,
        ]
        retainedEntities = [YTPSongEntity.self]
        retainedQueries = [YTPSongQuery.self]
        retainedProvider = YTPShortcuts.self
        retainedPackage = YTPMainIntentsPackage.self
        YTPShortcuts.updateAppShortcutParameters()
    }
}
#endif
