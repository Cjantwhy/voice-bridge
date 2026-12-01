import Foundation
import UIKit

@MainActor
final class iOSAppState: ObservableObject {
    let transportManager = iOSTransportManager()

    @Published var keepScreenAwake: Bool = false {
        didSet {
            UIApplication.shared.isIdleTimerDisabled = keepScreenAwake
        }
    }

    init() {
        transportManager.start()
    }
}
