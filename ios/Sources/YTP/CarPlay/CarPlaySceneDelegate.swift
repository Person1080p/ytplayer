#if os(iOS)
import CarPlay
import UIKit

/// CarPlay audio app (CPTemplate): tab bar with Home / Library / Playlists / Queue, CPNowPlayingTemplate.
/// Info.plist refers to this class by the literal name `YTP.CarPlaySceneDelegate`.
///
/// CarPlay can launch the app in the background (phone locked, app never opened): the environment is started here
/// too (idempotent), so the queue restores and playback works without the phone UI.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var controller: CarPlayController?

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController) {
        AppEnvironment.shared.start()
        let c = CarPlayController(interfaceController: interfaceController, environment: AppEnvironment.shared)
        controller = c
        c.connect()
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        controller?.disconnect()
        controller = nil
    }
}
#endif
