import ReiNeoKit
import SwiftUI

@main
struct ReiNeoApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(runtime: delegate.controller.runtime)
        }
        .onChange(of: scenePhase, initial: true) {
            let active = scenePhase == .active
            Task { await delegate.controller.runtime.setForeground(active) }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    let controller = GlassesController()

    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        controller.start()
        return true
    }
}
