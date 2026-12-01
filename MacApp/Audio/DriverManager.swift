import Foundation
import VoiceBridgeShared

enum DriverManagerError: LocalizedError {
    case driverBundleNotFound
    case authorizationFailed(String)

    var errorDescription: String? {
        switch self {
        case .driverBundleNotFound:
            return "未在应用资源目录或构建目录找到 VoiceBridgeDriver.driver。"
        case .authorizationFailed(let msg):
            return "安装或卸载驱动失败：\(msg)"
        }
    }
}

enum DriverManager {
    static func locateBundledDriver() -> URL? {
        if let resourceURL = Bundle.main.resourceURL {
            let candidate = resourceURL.appendingPathComponent(ProtocolConstants.driverBundleName)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }

        // Development fallback when launched next to built driver
        let execDir = Bundle.main.executableURL?.deletingLastPathComponent()
        if let path = execDir?.appendingPathComponent(ProtocolConstants.driverBundleName).path,
           FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    static func installDriver() throws {
        guard let driverURL = locateBundledDriver() else {
            throw DriverManagerError.driverBundleNotFound
        }

        let src = shellQuote(driverURL.path)
        let dst = shellQuote(ProtocolConstants.driverInstallPath)
        let command = "rm -rf \(dst) && cp -R \(src) \(dst) && chown -R root:wheel \(dst) && killall -9 coreaudiod || true"
        try runAsAdmin(command)
    }

    static func uninstallDriver() throws {
        let dst = shellQuote(ProtocolConstants.driverInstallPath)
        let command = "rm -rf \(dst) && killall -9 coreaudiod || true"
        try runAsAdmin(command)
    }

    static func restartCoreAudio() throws {
        try runAsAdmin("killall -9 coreaudiod || true")
    }

    private static func runAsAdmin(_ shellCommand: String) throws {
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let scriptSource = "do shell script \"\(escaped)\" with administrator privileges"

        var errorInfo: NSDictionary?
        guard let script = NSAppleScript(source: scriptSource) else {
            throw DriverManagerError.authorizationFailed("无法创建 AppleScript")
        }
        _ = script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            let msg = (errorInfo[NSAppleScript.errorMessage] as? String) ?? "用户取消或权限不足"
            throw DriverManagerError.authorizationFailed(msg)
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
