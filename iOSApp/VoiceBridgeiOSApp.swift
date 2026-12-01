import SwiftUI

@main
struct VoiceBridgeiOSApp: App {
    @StateObject private var appState = iOSAppState()

    var body: some Scene {
        WindowGroup {
            ContentView(
                appState: appState,
                manager: appState.transportManager
            )
        }
    }
}
