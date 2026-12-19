import SwiftUI
import KanbanCore

@main
struct WorktreeKanbanApp: App {
    @State private var model: AppModel

    init() {
        let launch = LaunchOptions.fromDefaults()
        let auth: any Authenticating
        #if DEBUG
        auth = launch.skipLock ? AlwaysAuthenticator() : DeviceAuthenticator()
        #else
        auth = DeviceAuthenticator()
        #endif
        let backend = DefaultBackend(demoHost: DemoHost())
        _model = State(initialValue: AppModel(backend: backend, authenticator: auth, launch: launch))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
    }
}
