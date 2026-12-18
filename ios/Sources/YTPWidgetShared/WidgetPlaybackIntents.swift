#if os(iOS)
import AppIntents
import Foundation
import WidgetKit

/// Runtime bridge registered by the main `YTP` app at launch (`AppDelegate -> PlaybackIntents.register`).
///
/// Interactive WidgetKit buttons (`Button(intent:)`) and Control Center controls (`ControlWidgetToggle` /
/// `ControlWidgetButton`) use `AudioPlaybackIntent` types defined in `YTPWidgetShared` so both `YTP` and
/// `YTPWidgets` can reference them without linking SQLite/YouTube/Python into the memory-limited widget
/// extension. Because they conform to `AudioPlaybackIntent`, iOS executes `perform()` inside the main
/// `YTP.app` process where this bridge is wired to `PlayerEngine`.
@MainActor
public final class YTPWidgetPlaybackBridge {
    public static let shared = YTPWidgetPlaybackBridge()

    public var onToggle: (@MainActor () async -> Bool)?
    public var onSetPlaying: (@MainActor (Bool) async -> Bool)?
    public var onNext: (@MainActor () async -> Void)?
    public var onPrevious: (@MainActor () async -> Void)?

    private init() {}

    /// Waits briefly for `AppDelegate` to install the handlers on a cold background launch.
    private func waitForRegistration() async {
        for _ in 0..<40 where onToggle == nil {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    public func performToggle() async {
        await waitForRegistration()
        _ = await onToggle?()
        Self.reloadWidgetsAndControls()
    }

    public func performSetPlaying(_ playing: Bool) async {
        await waitForRegistration()
        _ = await onSetPlaying?(playing)
        Self.reloadWidgetsAndControls()
    }

    public func performNext() async {
        await waitForRegistration()
        await onNext?()
        Self.reloadWidgetsAndControls()
    }

    public func performPrevious() async {
        await waitForRegistration()
        await onPrevious?()
        Self.reloadWidgetsAndControls()
    }

    public static func reloadWidgetsAndControls() {
        WidgetCenter.shared.reloadAllTimelines()
        if #available(iOS 18.0, *) {
            ControlCenter.shared.reloadAllControls()
        }
    }
}

public struct TogglePlaybackYTPIntent: AudioPlaybackIntent {
    public static let title: LocalizedStringResource = "Play or Pause YTP Music"
    public static let description = IntentDescription(
        "Toggles playback in YTP Music in the background.",
        categoryName: "Playback"
    )

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        await YTPWidgetPlaybackBridge.shared.performToggle()
        return .result()
    }
}

public struct NextTrackYTPIntent: AudioPlaybackIntent {
    public static let title: LocalizedStringResource = "Next Song in YTP Music"
    public static let description = IntentDescription(
        "Skips to the next song in YTP Music.",
        categoryName: "Playback"
    )

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        await YTPWidgetPlaybackBridge.shared.performNext()
        return .result()
    }
}

public struct PreviousTrackYTPIntent: AudioPlaybackIntent {
    public static let title: LocalizedStringResource = "Previous Song in YTP Music"
    public static let description = IntentDescription(
        "Restarts the current song or goes back to the previous song in YTP Music.",
        categoryName: "Playback"
    )

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        await YTPWidgetPlaybackBridge.shared.performPrevious()
        return .result()
    }
}

@available(iOS 18.0, *)
public struct SetPlayingYTPIntent: SetValueIntent, AudioPlaybackIntent {
    public static let title: LocalizedStringResource = "Set YTP Music Playing"
    public static let description = IntentDescription(
        "Plays or pauses YTP Music from Control Center.",
        categoryName: "Playback"
    )

    @Parameter(title: "Playing")
    public var value: Bool

    public init() {
        self.value = true
    }

    public init(value: Bool) {
        self.value = value
    }

    @MainActor
    public func perform() async throws -> some IntentResult {
        await YTPWidgetPlaybackBridge.shared.performSetPlaying(value)
        return .result()
    }
}

public struct YTPWidgetIntentsPackage: AppIntentsPackage {}

public enum WidgetIntentsRegistry {
    @MainActor private static var retainedIntents: [any AudioPlaybackIntent.Type] = []
    @MainActor private static var retainedPackage: (any AppIntentsPackage.Type)?

    @MainActor
    @inline(never)
    public static func retain() {
        var list: [any AudioPlaybackIntent.Type] = [
            TogglePlaybackYTPIntent.self,
            NextTrackYTPIntent.self,
            PreviousTrackYTPIntent.self,
        ]
        if #available(iOS 18.0, *) {
            list.append(SetPlayingYTPIntent.self)
        }
        retainedIntents = list
        retainedPackage = YTPWidgetIntentsPackage.self
    }
}
#endif
