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
                }
        }
        .onChange(of: scenePhase) { _, phase in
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
}
#endif
