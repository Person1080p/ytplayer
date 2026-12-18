#if os(iOS)
import SwiftUI

@main
struct YTPApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(AppEnvironment.shared.model)
                .environment(AppEnvironment.shared.player)
                .environment(AppEnvironment.shared.downloads)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .onOpenURL { AppEnvironment.shared.model.handle(url: $0) }
                .task {
                    // Test hook for scripts/mac-sim-run.sh: `simctl launch ... -ytpOpenURL ytp://queue` opens a
                    // deep link without the simulator's "Open in ...?" prompt that `simctl openurl` triggers.
                    if let s = UserDefaults.standard.string(forKey: "ytpOpenURL"), let url = URL(string: s) {
                        try? await Task.sleep(for: .seconds(1))
                        AppEnvironment.shared.model.handle(url: url)
                    }
                    await Self.screenshotHooks()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            sceneChanged(phase)
        }
    }

    /// Test hooks for scripts/mac-sim-run.sh (`--now-playing`, `--toast TEXT`), inert unless the launch argument is
    /// passed: `-ytpNowPlaying YES` opens Now Playing once something is loaded (the restored queue or a played link),
    /// `-ytpToast TEXT` keeps showing a toast for about 25 s, so the screenshots can reach those states.
    @MainActor private static func screenshotHooks() async {
        let defaults = UserDefaults.standard
        let model = AppEnvironment.shared.model
        if defaults.bool(forKey: "ytpLandscape") {
            // `--landscape`: the simulator cannot be rotated from the command line, so ask the scene to rotate.
            try? await Task.sleep(for: .milliseconds(500))
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { _ in }
            // A deep link that presents a sheet can land after the first request; ask again once it is up.
            try? await Task.sleep(for: .seconds(3))
            scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { _ in }
        }
        if defaults.bool(forKey: "ytpNowPlaying") {
            for _ in 0..<40 where AppEnvironment.shared.player.queue.current == nil {
                try? await Task.sleep(for: .milliseconds(250))
            }
            try? await Task.sleep(for: .milliseconds(500))
            withAnimation(NowPlayingPanel.toggleAnimation) { model.nowPlayingOpen = true }
        }
        if let toast = defaults.string(forKey: "ytpToast"), !toast.isEmpty {
            // Re-shown for a while so a screenshot taken a few seconds after launch still catches it.
            for _ in 0..<10 {
                try? await Task.sleep(for: .seconds(1))
                model.showToast(toast)
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    private func sceneChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            Task { await BackgroundJobs.foreground() }
            Task { await AppEnvironment.shared.sync.setForeground(true); await AppEnvironment.shared.sync.trigger(.resume) }
        case .background:
            BackgroundJobs.scheduleAll()
            Task { await BackupManager.shared.autoBackupIfDue() }
            Task { await AppEnvironment.shared.sync.setForeground(false) }
        default: break
        }
    }
}
#endif
