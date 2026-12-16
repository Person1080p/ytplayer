#if os(iOS)
import AppIntents
import Foundation

// Shortcuts / Siri actions (docs/CAR.md). The car use: a personal automation "When iPhone connects to <car>" →
// "Play YTP Music", run immediately. `AudioPlaybackIntent` lets iOS run them in the background (the app is launched
// or woken without coming to the screen) and start audio from there.
//
// Shortcuts only sees them through the build-time `Metadata.appintents` folder in the .app, which Xcode's
// `appintentsmetadataprocessor` writes; the Linux xtool build doesn't, so scripts/package-ipa.sh fetches it from
// the Mac mini (scripts/mac-appintents-metadata.sh). Keep titles, phrases and parameters literal: the processor
// reads them from the compiler's const values, not by running the code.
//
// The types must be `public` and referenced from live code (`PlaybackIntents.register()` in `AppDelegate`):
// `YTP` is built as a SwiftPM library and linked into the app in release mode (`-O -whole-module-optimization`),
// where unreferenced `internal` types are stripped out of the binary along with `AppIntents.framework` itself,
// leaving Shortcuts with metadata pointing at types that don't exist at runtime.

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

public enum IntentError: Error, CustomLocalizedStringResourceConvertible {
    case nothingToPlay

    public var localizedStringResource: LocalizedStringResource {
        switch self {
        case .nothingToPlay: "Nothing to play yet. Play a song in YTP Music or add songs to your library first."
        }
    }
}

public struct YTPShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PlayYTPIntent(),
                    phrases: ["Play \(.applicationName)", "Resume \(.applicationName)", "Play music in \(.applicationName)"],
                    shortTitle: "Play",
                    systemImageName: "play.fill")
        AppShortcut(intent: PauseYTPIntent(),
                    phrases: ["Pause \(.applicationName)"],
                    shortTitle: "Pause",
                    systemImageName: "pause.fill")
    }

    public static let shortcutTileColor: ShortcutTileColor = .red
}

enum PlaybackIntents {
    /// Kept alive across the process lifetime so release WMO + linker dead-stripping cannot drop the
    /// `AudioPlaybackIntent` / `AppShortcutsProvider` conformances or `AppIntents.framework`.
    @MainActor private static var retainedIntents: [any AudioPlaybackIntent.Type] = []
    @MainActor private static var retainedProvider: (any AppShortcutsProvider.Type)?

    @MainActor
    @inline(never)
    static func register() {
        retainedIntents = [PlayYTPIntent.self, PauseYTPIntent.self]
        retainedProvider = YTPShortcuts.self
        YTPShortcuts.updateAppShortcutParameters()
    }
}
#endif
