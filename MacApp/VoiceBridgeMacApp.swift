import SwiftUI

@main
struct VoiceBridgeMacApp: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(
                appState: appState,
                manager: appState.connectionManager
            )
        } label: {
            Image(systemName: appState.menuBarSymbolName)
        }
        .menuBarExtraStyle(.window)
    }
}
