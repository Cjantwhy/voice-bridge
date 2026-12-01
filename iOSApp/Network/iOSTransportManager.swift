import Foundation
import os
import UIKit
import VoiceBridgeShared

enum ConnectionPhase: Equatable, Sendable {
    case searching
    case pairing(macName: String, code: String)
    case connected(macName: String, transport: TransportKind)
    case rejected(macName: String)
}

@MainActor
final class iOSTransportManager: ObservableObject {
    @Published private(set) var phase: ConnectionPhase = .searching
    @Published private(set) var discoveredMacs: [DiscoveredMac] = []
    @Published private(set) var isMuted: Bool = false
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var latencyMs: Int?
    @Published private(set) var lastError: String?
    @Published var isNoiseSuppressionEnabled: Bool = true {
        didSet {
            captureEngine.setNoiseSuppression(isNoiseSuppressionEnabled)
        }
    }

    private let deviceIDKey = "voicebridge.ios.deviceID"
    private let tokensStoreKey = "voicebridge.ios.macTokens"
    private let lastMacIDKey = "voicebridge.ios.lastMacID"

    private let deviceID: String
    private let deviceName: String
    private var macTokens: [String: String] = [:]
    private var lastMacID: String?

    private let captureEngine = AudioCaptureEngine()
    private var usbServer: USBServer?
    private var wifiClient: WiFiClient?

    private var usbAuthenticated = false
    private var wifiAuthenticated = false
    private var connectedWiFiMacID: String?
    private var connectedWiFiMacName: String?
    private var wifiUDPPort: UInt16?
    private var pingTimer: Timer?
    private var heartbeatPingTimer: Timer?
    private var reconnectWorkItem: DispatchWorkItem?

    private let fastLock = OSAllocatedUnfairLock(initialState: FastRoutingState())

    private struct FastRoutingState: Sendable {
        var useUSB = false
        var canSendWiFiUDP = false
        var isMuted = false
        var latestLevel: Float = 0
        var lastLevelTimestamp: CFAbsoluteTime = 0
    }

    init() {
        if let savedID = UserDefaults.standard.string(forKey: deviceIDKey) {
            deviceID = savedID
        } else {
            let newID = UUID().uuidString
            UserDefaults.standard.set(newID, forKey: deviceIDKey)
            deviceID = newID
        }
        deviceName = UIDevice.current.name
        macTokens = (UserDefaults.standard.dictionary(forKey: tokensStoreKey) as? [String: String]) ?? [:]
        lastMacID = UserDefaults.standard.string(forKey: lastMacIDKey)

        setupNetworking()
        setupAudioEngine()
        startTimers()
    }

    deinit {
        pingTimer?.invalidate()
        heartbeatPingTimer?.invalidate()
        reconnectWorkItem?.cancel()
        captureEngine.stop()
        usbServer?.stop()
        wifiClient?.stop()
    }

    func start() {
        captureEngine.start(noiseSuppression: isNoiseSuppressionEnabled)
        usbServer?.start()
        wifiClient?.startBrowsing()
    }

    func toggleMute() {
        setMuted(!isMuted)
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        captureEngine.setMuted(muted)
        fastLock.withLock { state in
            state.isMuted = muted
            if muted { state.latestLevel = 0 }
        }
        if muted { audioLevel = 0 }

        if usbAuthenticated {
            usbServer?.sendControl(.muteState(isMuted: muted))
        }
        if wifiAuthenticated {
            wifiClient?.sendControl(.muteState(isMuted: muted))
        }
    }

    func selectMac(_ mac: DiscoveredMac) {
        lastMacID = mac.id
        UserDefaults.standard.set(mac.id, forKey: lastMacIDKey)
        wifiClient?.connect(to: mac)
    }

    func disconnectWiFi() {
        wifiClient?.disconnect()
    }

    // MARK: - Audio Capture

    private func setupAudioEngine() {
        captureEngine.onPermissionDenied = { [weak self] in
            Task { @MainActor [weak self] in
                self?.lastError = "麦克风权限被拒绝，请在 iPhone“设置 -> VoiceBridge”中开启麦克风权限。"
            }
        }

        captureEngine.onError = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.lastError = message
            }
        }

        let usb = usbServer
        let wifi = wifiClient
        captureEngine.onAudioPacket = { [weak self] packet, rms in
            guard let self else { return }
            let routing = self.fastLock.withLock { state -> (Bool, Bool, Bool) in
                state.latestLevel = state.isMuted ? 0 : rms
                state.lastLevelTimestamp = CFAbsoluteTimeGetCurrent()
                return (state.useUSB, state.canSendWiFiUDP, state.isMuted)
            }

            if routing.2 {
                return
            }
            if routing.0 {
                usb?.sendAudioPacket(packet)
            } else if routing.1 {
                wifi?.sendUDPAudioPacket(packet)
            }
        }
    }

    // MARK: - Networking

    private func setupNetworking() {
        let usb = USBServer(callbacks: USBServer.Callbacks(
            onConnected: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleUSBConnected()
                }
            },
            onControlMessage: { [weak self] msg in
                Task { @MainActor [weak self] in
                    self?.handleUSBControlMessage(msg)
                }
            },
            onDisconnected: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleUSBDisconnected()
                }
            }
        ))
        usbServer = usb

        let wifi = WiFiClient(callbacks: WiFiClient.Callbacks(
            onDiscoveredMacsChanged: { [weak self] macs in
                Task { @MainActor [weak self] in
                    self?.handleDiscoveredMacsChanged(macs)
                }
            },
            onTCPConnected: { [weak self] macID, macName in
                Task { @MainActor [weak self] in
                    self?.handleWiFiTCPConnected(macID: macID, macName: macName)
                }
            },
            onControlMessage: { [weak self] macID, msg in
                Task { @MainActor [weak self] in
                    self?.handleWiFiControlMessage(macID: macID, message: msg)
                }
            },
            onDisconnected: { [weak self] macID in
                Task { @MainActor [weak self] in
                    self?.handleWiFiDisconnected(macID: macID)
                }
            }
        ))
        wifiClient = wifi
    }

    private func startTimers() {
        pingTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let now = CFAbsoluteTimeGetCurrent()
                self.audioLevel = self.fastLock.withLock { state in
                    if state.isMuted || (now - state.lastLevelTimestamp) > 0.25 {
                        return 0
                    }
                    return state.latestLevel
                }
            }
        }

        heartbeatPingTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
                if self.usbAuthenticated {
                    self.usbServer?.sendControl(.ping(sentAtMs: nowMs))
                } else if self.wifiAuthenticated {
                    self.wifiClient?.sendControl(.ping(sentAtMs: nowMs))
                }
            }
        }
    }

    // MARK: - USB Callbacks

    private func handleUSBConnected() {
        usbAuthenticated = false
        let hello = ControlMessage.hello(
            deviceID: deviceID,
            deviceName: deviceName,
            appVersion: "1.0.0",
            authToken: nil,
            transport: .usb
        )
        usbServer?.sendControl(hello)
    }

    private func handleUSBControlMessage(_ message: ControlMessage) {
        switch message {
        case let .pairDecision(approved, authToken, _):
            guard approved else { return }
            usbAuthenticated = true
            if let authToken, let targetMacID = connectedWiFiMacID ?? lastMacID {
                macTokens[targetMacID] = authToken
                UserDefaults.standard.set(macTokens, forKey: tokensStoreKey)
            }
            // Also store universal fallback token for USB-first pairing
            if let authToken {
                macTokens["_default"] = authToken
                UserDefaults.standard.set(macTokens, forKey: tokensStoreKey)
            }
            updatePhaseAndRouting()

        case let .muteState(muted):
            isMuted = muted
            captureEngine.setMuted(muted)
            fastLock.withLock { state in
                state.isMuted = muted
                if muted { state.latestLevel = 0 }
            }
            if muted { audioLevel = 0 }

        case let .ping(sentAtMs):
            usbServer?.sendControl(.pong(sentAtMs: sentAtMs))

        case let .pong(sentAtMs):
            let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
            if nowMs >= sentAtMs {
                latencyMs = Int(nowMs - sentAtMs)
            }

        default:
            break
        }
    }

    private func handleUSBDisconnected() {
        usbAuthenticated = false
        latencyMs = nil
        updatePhaseAndRouting()
    }

    // MARK: - Wi-Fi Callbacks

    private func handleDiscoveredMacsChanged(_ macs: [DiscoveredMac]) {
        discoveredMacs = macs

        // Auto-connect if not currently connected/connecting over Wi-Fi
        if connectedWiFiMacID == nil {
            if let preferred = macs.first(where: { $0.id == lastMacID }) {
                wifiClient?.connect(to: preferred)
            } else if macs.count == 1, let onlyMac = macs.first {
                selectMac(onlyMac)
            }
        }
    }

    private func handleWiFiTCPConnected(macID: String, macName: String) {
        reconnectWorkItem?.cancel()
        connectedWiFiMacID = macID
        connectedWiFiMacName = macName
        wifiAuthenticated = false

        let token = macTokens[macID] ?? macTokens["_default"]
        let hello = ControlMessage.hello(
            deviceID: deviceID,
            deviceName: deviceName,
            appVersion: "1.0.0",
            authToken: token,
            transport: .wifi
        )
        wifiClient?.sendControl(hello)
    }

    private func handleWiFiControlMessage(macID: String, message: ControlMessage) {
        switch message {
        case let .pairPending(code):
            wifiAuthenticated = false
            if !usbAuthenticated {
                phase = .pairing(macName: connectedWiFiMacName ?? "Mac Studio", code: code)
            }

        case let .pairDecision(approved, authToken, udpPort):
            if approved {
                wifiAuthenticated = true
                wifiUDPPort = udpPort
                if let authToken {
                    macTokens[macID] = authToken
                    macTokens["_default"] = authToken
                    UserDefaults.standard.set(macTokens, forKey: tokensStoreKey)
                }
                lastMacID = macID
                UserDefaults.standard.set(macID, forKey: lastMacIDKey)

                if let udpPort {
                    wifiClient?.openUDPAudioStream(port: udpPort)
                }
                updatePhaseAndRouting()
            } else {
                wifiAuthenticated = false
                phase = .rejected(macName: connectedWiFiMacName ?? "Mac Studio")
                wifiClient?.disconnect()
            }

        case let .streamControl(shouldSendWiFiAudio):
            let canSend = wifiAuthenticated && shouldSendWiFiAudio && !usbAuthenticated
            fastLock.withLock { state in
                state.canSendWiFiUDP = canSend
            }

        case let .muteState(muted):
            isMuted = muted
            captureEngine.setMuted(muted)
            fastLock.withLock { state in
                state.isMuted = muted
                if muted { state.latestLevel = 0 }
            }
            if muted { audioLevel = 0 }

        case let .ping(sentAtMs):
            wifiClient?.sendControl(.pong(sentAtMs: sentAtMs))

        case let .pong(sentAtMs):
            if !usbAuthenticated {
                let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
                if nowMs >= sentAtMs {
                    latencyMs = Int(nowMs - sentAtMs)
                }
            }

        default:
            break
        }
    }

    private func handleWiFiDisconnected(macID: String?) {
        if connectedWiFiMacID == macID {
            connectedWiFiMacID = nil
            connectedWiFiMacName = nil
        }
        wifiAuthenticated = false
        wifiUDPPort = nil
        if !usbAuthenticated {
            latencyMs = nil
        }
        updatePhaseAndRouting()
        scheduleWiFiReconnect()
    }

    private func scheduleWiFiReconnect() {
        reconnectWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.connectedWiFiMacID == nil else { return }
            if let preferred = self.discoveredMacs.first(where: { $0.id == self.lastMacID }) ?? self.discoveredMacs.first {
                self.wifiClient?.connect(to: preferred)
            }
        }
        reconnectWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    private func updatePhaseAndRouting() {
        if usbAuthenticated {
            let name = connectedWiFiMacName ?? "Mac Studio"
            phase = .connected(macName: name, transport: .usb)
            fastLock.withLock { state in
                state.useUSB = true
                state.canSendWiFiUDP = false
            }
        } else if wifiAuthenticated {
            let name = connectedWiFiMacName ?? "Mac Studio"
            phase = .connected(macName: name, transport: .wifi)
            if let udpPort = wifiUDPPort {
                wifiClient?.openUDPAudioStream(port: udpPort)
            }
            fastLock.withLock { state in
                state.useUSB = false
                state.canSendWiFiUDP = true
            }
        } else {
            if case .rejected = phase {
                // Keep rejection feedback until user picks another Mac
            } else {
                phase = .searching
            }
            fastLock.withLock { state in
                state.useUSB = false
                state.canSendWiFiUDP = false
            }
        }
    }
}
