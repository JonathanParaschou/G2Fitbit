import SwiftUI

@main
@MainActor
struct AirHUDApp: App {
    @StateObject private var store = WorkoutStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            DashboardView(store: store)
                .preferredColorScheme(.dark)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background { store.persist() }
                    if phase == .active { store.refreshDisplay() }
                }
        }
    }
}
