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
        let hostKeys = HostKeyPrompt()
        let backend = AppBackend(demoHost: DemoHost(), hostKeys: hostKeys)
        _model = State(initialValue: AppModel(backend: backend, authenticator: auth, launch: launch, hostKeys: hostKeys))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
    }
}
