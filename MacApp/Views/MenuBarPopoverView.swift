import SwiftUI
import VoiceBridgeShared

struct MenuBarPopoverView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var manager: BridgeConnectionManager
    @State private var showSettings = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection

            if !manager.isDriverInstalled {
                driverMissingCard
            }

            if let pending = manager.pendingPairing {
                pairingRequestCard(pending)
            }

            connectionStatusCard

            if let msg = appState.driverAlertMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            controlsSection

            if showSettings {
                Divider()
                settingsSection
            }
        }
        .padding(14)
        .frame(width: 320)
    }

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("VoiceBridge")
                    .font(.headline)
                Text(manager.isDriverInstalled ? "虚拟麦克风：VoiceBridge Mic" : "虚拟麦克风未安装")
                    .font(.caption)
                    .foregroundStyle(manager.isDriverInstalled ? Color.secondary : Color.orange)
            }

            Spacer()

            if manager.isMicInUseByApp {
                Label("Voxt/应用使用中", systemImage: "waveform")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.green.opacity(0.15))
                    .foregroundStyle(.green)
                    .clipShape(Capsule())
            }
        }
    }

    private var driverMissingCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("尚未检测到虚拟麦克风驱动")
                    .font(.subheadline.weight(.semibold))
            }
            Text("需要先将 VoiceBridgeDriver.driver 安装到系统音频插件目录，Voxt 才能看到 VoiceBridge Mic。")
                .font(.caption)
                .foregroundStyle(.secondary)

            Button {
                appState.installDriver()
            } label: {
                HStack {
                    if appState.isInstallingDriver {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(appState.isInstallingDriver ? "正在安装..." : "一键安装虚拟麦克风驱动")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(appState.isInstallingDriver)
        }
        .padding(10)
        .background(Color.orange.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func pairingRequestCard(_ pending: PendingPairingRequest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "iphone.radiowaves.left.and.right")
                    .foregroundStyle(.blue)
                Text("新设备请求配对")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("配对码 \(pending.pairingCode)")
                    .font(.caption.monospacedDigit().bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.blue.opacity(0.15))
                    .clipShape(Capsule())
            }

            Text("设备“\(pending.deviceName)”请求将语音发送到此 Mac。")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button("拒绝") {
                    manager.rejectPendingPairing()
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity)

                Button("信任并连接") {
                    manager.approvePendingPairing()
                }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)
            }
        }
        .padding(10)
        .background(Color.blue.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var connectionStatusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if let transport = manager.activeTransport {
                    Image(systemName: transport == .usb ? "cable.connector" : "wifi")
                        .foregroundStyle(transport == .usb ? .green : .blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(manager.connectedDeviceName ?? "已连接 iPhone")
                            .font(.subheadline.weight(.medium))
                        Text(transport == .usb ? "USB 数据线直连 · 48 kHz Mono" : "Wi-Fi 无线直连 · 48 kHz Mono")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let rtt = manager.latencyMs {
                        Text("\(rtt) ms")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Image(systemName: "iphone.slash")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("等待 iPhone 连接")
                            .font(.subheadline.weight(.medium))
                        Text("请打开 iPhone 上的 VoiceBridge，或直接插上 USB 线")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(manager.isMuted ? "已静音" : "实时输入电平")
                        .font(.caption)
                        .foregroundStyle(manager.isMuted ? .red : .secondary)
                    Spacer()
                }
                LevelMeterView(level: manager.audioLevel, isMuted: manager.isMuted || manager.activeTransport == nil)
            }

            HStack(spacing: 8) {
                Button {
                    manager.toggleMute()
                } label: {
                    Label(manager.isMuted ? "取消静音" : "一键静音", systemImage: manager.isMuted ? "mic.slash.fill" : "mic.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(manager.isMuted ? .red : .accentColor)
                .disabled(manager.activeTransport == nil)

                if manager.activeTransport != nil {
                    Button {
                        manager.disconnectCurrentDevice()
                    } label: {
                        Text("断开")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var controlsSection: some View {
        HStack {
            Button {
                showSettings.toggle()
            } label: {
                Label("设置与设备", systemImage: showSettings ? "chevron.up" : "gearshape")
            }
            .buttonStyle(.plain)

            Spacer()

            Button("退出") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .font(.subheadline)
    }

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(
                "登录时自动启动",
                isOn: Binding(
                    get: { appState.launchAtLogin },
                    set: { appState.setLaunchAtLogin($0) }
                )
            )
            .font(.subheadline)

            VStack(alignment: .leading, spacing: 4) {
                Text("已信任设备")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                if manager.trustedDevices.isEmpty {
                    Text("暂无已信任设备")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(manager.trustedDevices) { device in
                        HStack {
                            Image(systemName: "iphone")
                                .foregroundStyle(.secondary)
                            Text(device.name)
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            Button {
                                manager.removeTrustedDevice(id: device.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                Button("重新安装驱动") {
                    appState.installDriver()
                }
                .font(.caption)
                .disabled(appState.isInstallingDriver)

                if manager.isDriverInstalled {
                    Button("卸载驱动") {
                        appState.uninstallDriver()
                    }
                    .font(.caption)
                    .foregroundStyle(.red)
                    .disabled(appState.isInstallingDriver)
                }

                Spacer()

                Button("刷新状态") {
                    manager.refreshDriverStatus()
                }
                .font(.caption)
            }
        }
    }
}
