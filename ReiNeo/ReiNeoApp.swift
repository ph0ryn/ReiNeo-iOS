import ReiNeoKit
import SwiftUI

@main
struct ReiNeoApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            RootView(runtime: delegate.runtime)
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    let runtime = GlassesRuntime()
}
