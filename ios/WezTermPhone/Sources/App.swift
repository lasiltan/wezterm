import SwiftUI

@main
struct WezTermPhoneApp: App {
    @StateObject private var settings: Settings
    @StateObject private var core: Core
    @Environment(\.scenePhase) private var phase

    init() {
        let settings = Settings()
        let core = Core(settings: settings)
        core.start()
        _settings = StateObject(wrappedValue: settings)
        _core = StateObject(wrappedValue: core)
    }

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(core)
                .environmentObject(settings)
                .onChange(of: phase, initial: true) { _, phase in
                    if phase == .active { Task { await core.resume() } }
                }
        }
    }
}
