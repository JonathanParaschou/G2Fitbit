import SwiftUI

@main
@MainActor
struct AirHUDApp: App {
    @StateObject private var store = WorkoutStore()
    @StateObject private var spotify = SpotifyNowPlaying()
    @Environment(\.scenePhase) private var scenePhase

    private var shouldMonitorSpotify: Bool { spotify.connected && (scenePhase == .active || store.active) }
    var body: some Scene {
        WindowGroup {
            DashboardView(store: store, spotify: spotify)
                .preferredColorScheme(.dark)
                .task(id: shouldMonitorSpotify) {
                    if shouldMonitorSpotify { await spotify.monitor() }
                }
                .onReceive(spotify.$track.combineLatest(spotify.$artwork)) { track, artwork in
                    let nowPlaying = track.map { track in
                        HUDNowPlaying(text: .init(title: track.title, artist: track.artists),
                                      cover: track.artwork == artwork?.url ? artwork?.monochrome : nil)
                    }
                    store.setNowPlaying(nowPlaying)
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background { store.persist() }
                    if phase == .active {
                        store.refreshDisplay()
                        store.refreshFitbitSteps(checkSource: store.stepSource == .fitbit)
                        Task { await store.refreshFitbitHistory() }
                    }
                }
        }
    }
}
