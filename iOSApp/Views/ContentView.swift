import SwiftUI
import VoiceBridgeShared

struct ContentView: View {
    @ObservedObject var appState: iOSAppState
    @ObservedObject var manager: iOSTransportManager

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    statusHeaderCard

                    if case let .pairing(macName, code) = manager.phase {
                        pairingBanner(macName: macName, code: code)
                    }

                    if let error = manager.lastError {
                        errorBanner(error)
                    }

                    micControlSection

                    audioOptionsSection

                    discoveredMacsSection
                }
                .padding()
            }
            .navigationTitle("VoiceBridge")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var statusHeaderCard: some View {
        HStack(spacing: 12) {
            statusIcon
                .font(.title2)
                .frame(width: 40, height: 40)
                .background(statusTint.opacity(0.15))
                .foregroundStyle(statusTint)
                .clipShape(Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text(statusTitle)
                    .font(.headline)
                Text(statusSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if let rtt = manager.latencyMs {
                Text("\(rtt) ms")
                    .font(.caption.monospacedDigit().bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.12))
                    .clipShape(Capsule())
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var statusIcon: Image {
        switch manager.phase {
        case .searching:
            return Image(systemName: "antenna.radiowaves.left.and.right")
        case .pairing:
            return Image(systemName: "lock.shield")
        case let .connected(_, transport):
            return Image(systemName: transport == .usb ? "cable.connector" : "wifi")
        case .rejected:
            return Image(systemName: "xmark.shield")
        }
    }

    private var statusTint: Color {
        switch manager.phase {
        case .searching:
            return .orange
        case .pairing:
            return .blue
        case let .connected(_, transport):
            return transport == .usb ? .green : .blue
        case .rejected:
            return .red
        }
    }

    private var statusTitle: String {
        switch manager.phase {
        case .searching:
            return "正在寻找 Mac Studio..."
        case let .pairing(macName, _):
            return "等待 \(macName) 确认"
        case let .connected(macName, transport):
            return transport == .usb ? "已通过 USB 连接" : "已连接 \(macName)"
        case let .rejected(macName):
            return "被 \(macName) 拒绝连接"
        }
    }

    private var statusSubtitle: String {
        switch manager.phase {
        case .searching:
            return "可插上 USB 数据线或保持同一 Wi-Fi"
        case .pairing:
            return "请在 Mac 菜单栏 VoiceBridge 中点击“信任并连接”"
        case let .connected(_, transport):
            return transport == .usb ? "USB 有线直连 · 48 kHz 无损" : "Wi-Fi 无线直连 · 48 kHz 无损"
        case .rejected:
            return "请在下方重新选择设备或在 Mac 端允许"
        }
    }

    private func pairingBanner(macName: String, code: String) -> some View {
        VStack(spacing: 8) {
            Text("配对验证码")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(code)
                .font(.system(size: 32, weight: .bold, design: .monospaced))
                .foregroundStyle(.blue)
            Text("请在 \(macName) 菜单栏弹出的提示中核对并点击信任")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding()
        .background(Color.blue.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer()
        }
        .padding(12)
        .background(Color.red.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var micControlSection: some View {
        let levelScale = manager.isMuted ? 0.0 : min(1.0, max(0.0, Double(manager.audioLevel) * 3.5))

        return VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(manager.isMuted ? Color.red.opacity(0.08) : Color.green.opacity(0.12))
                    .frame(width: 190, height: 190)
                    .scaleEffect(1.0 + levelScale * 0.25)
                    .animation(.easeOut(duration: 0.08), value: levelScale)

                Circle()
                    .stroke(manager.isMuted ? Color.red.opacity(0.4) : Color.green.opacity(0.5), lineWidth: 3)
                    .frame(width: 156, height: 156)

                Button {
                    manager.toggleMute()
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: manager.isMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 46))
                        Text(manager.isMuted ? "已静音" : "收音中")
                            .font(.headline)
                    }
                    .frame(width: 144, height: 144)
                    .background(manager.isMuted ? Color.red : Color.accentColor)
                    .foregroundStyle(.white)
                    .clipShape(Circle())
                    .shadow(color: (manager.isMuted ? Color.red : Color.accentColor).opacity(0.3), radius: 12, y: 6)
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 8)

            Text(manager.isMuted ? "点击按钮恢复向 Mac 发送语音" : "常驻桌面麦模式（支持息屏与后台持续待命）")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var audioOptionsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text("收音前处理")
                    .font(.subheadline.weight(.semibold))

                Picker("收音模式", selection: $manager.isNoiseSuppressionEnabled) {
                    Text("人声降噪 + 自动增益").tag(true)
                    Text("原始自然收音").tag(false)
                }
                .pickerStyle(.segmented)

                Text(
                    manager.isNoiseSuppressionEnabled
                    ? "已开启系统级人声降噪，有效过滤桌面键盘声与风扇底噪，适合 Voxt 识别。"
                    : "已关闭降噪与自动增益，保留麦克风原始声音细节。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Divider()

            Toggle("保持屏幕常亮", isOn: $appState.keepScreenAwake)
                .font(.subheadline)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var discoveredMacsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("局域网发现的 Mac")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if manager.discoveredMacs.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if manager.discoveredMacs.isEmpty {
                Text("暂未发现 Mac Studio，请确认 Mac 端 VoiceBridge 已启动。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(manager.discoveredMacs) { mac in
                    Button {
                        manager.selectMac(mac)
                    } label: {
                        HStack {
                            Image(systemName: "desktopcomputer")
                                .foregroundStyle(Color.accentColor)
                            Text(mac.name)
                                .foregroundStyle(.primary)
                            Spacer()
                            if case let .connected(macName, transport) = manager.phase,
                               transport == .wifi,
                               macName == mac.name {
                                Text("当前连接")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            } else {
                                Text("连接")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}
