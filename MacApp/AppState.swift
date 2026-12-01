import Foundation
import ServiceManagement
import SwiftUI
import VoiceBridgeShared

@MainActor
final class AppState: ObservableObject {
    let connectionManager = BridgeConnectionManager()

    @Published var launchAtLogin: Bool = false
    @Published var isInstallingDriver: Bool = false
    @Published var driverAlertMessage: String?

    init() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    var menuBarSymbolName: String {
        if !connectionManager.isDriverInstalled {
            return "exclamationmark.triangle"
        }
        guard let transport = connectionManager.activeTransport else {
            return "mic.slash"
        }
        if connectionManager.isMuted {
            return "mic.slash.fill"
        }
        switch transport {
        case .usb:
            return "mic.fill"
        case .wifi:
            return "mic.badge.plus"
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = SMAppService.mainApp.status == .enabled
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            driverAlertMessage = "设置开机自启失败：\(error.localizedDescription)"
        }
    }

    func installDriver() {
        isInstallingDriver = true
        driverAlertMessage = nil

        Task.detached {
            do {
                try DriverManager.installDriver()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await MainActor.run {
                    self.isInstallingDriver = false
                    self.connectionManager.refreshDriverStatus()
                    if self.connectionManager.isDriverInstalled {
                        self.driverAlertMessage = "虚拟麦克风“VoiceBridge Mic”已安装就绪。"
                    } else {
                        self.driverAlertMessage = "驱动已复制，若未立即出现请稍等片刻或重启音频服务。"
                    }
                }
            } catch {
                await MainActor.run {
                    self.isInstallingDriver = false
                    self.driverAlertMessage = error.localizedDescription
                }
            }
        }
    }

    func uninstallDriver() {
        isInstallingDriver = true
        driverAlertMessage = nil

        Task.detached {
            do {
                try DriverManager.uninstallDriver()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await MainActor.run {
                    self.isInstallingDriver = false
                    self.connectionManager.refreshDriverStatus()
                    self.driverAlertMessage = "已卸载 VoiceBridge 虚拟麦克风驱动。"
                }
            } catch {
                await MainActor.run {
                    self.isInstallingDriver = false
                    self.driverAlertMessage = error.localizedDescription
                }
            }
        }
    }
}
