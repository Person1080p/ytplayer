#if os(iOS)
import AppIntents
import SwiftUI
import WidgetKit
import YTPWidgetShared

public struct YTPWidgetsAppIntentsPackage: AppIntentsPackage {
    public static var includedPackages: [any AppIntentsPackage.Type] {
        [YTPWidgetIntentsPackage.self]
    }
}

@main
struct YTPWidgetBundle: WidgetBundle {
    init() {
        Task { @MainActor in
            WidgetIntentsRegistry.retain()
        }
    }

    var body: some Widget {
        YTPNowPlayingWidget()
        if #available(iOS 18.0, *) {
            YTPPlayPauseControl()
            YTPNextTrackControl()
            YTPPreviousTrackControl()
        }
    }
}
#endif
