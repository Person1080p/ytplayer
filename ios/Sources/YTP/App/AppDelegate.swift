#if os(iOS)
import UIKit
import CarPlay

/// Routes the CarPlay scene role to `CarPlaySceneDelegate` (the phone window scene is SwiftUI's).
/// Info.plist declares the same with the literal class name `YTP.CarPlaySceneDelegate`; this is the
/// belt-and-braces path in case the manifest lookup fails.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BackgroundJobs.register()
        PlaybackIntents.register()
        AppEnvironment.shared.start()
        return true
    }

    /// Wakes the app for finished background cache transfers (server sync).
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundCacheTransfer.identifier else { completionHandler(); return }
        BackgroundCacheTransfer.shared.handleEvents(completion: completionHandler)
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if connectingSceneSession.role == .carTemplateApplication {
            let config = UISceneConfiguration(name: "CarPlay", sessionRole: connectingSceneSession.role)
            config.delegateClass = CarPlaySceneDelegate.self
            return config
        }
        return UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
    }
}
#endif
