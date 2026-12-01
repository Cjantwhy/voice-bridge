import Foundation
import os
import VoiceBridgeShared

struct TrustedDevice: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var authToken: String
    var lastConnectedAt: Date
}

struct PendingPairingRequest: Identifiable, Equatable, Sendable {
    let id: String // deviceID
    let deviceName: String
    let pairingCode: String
}

@MainActor
final class BridgeConnectionManager: ObservableObject {
    @Published private(set) var isDriverInstalled: Bool = false
    @Published private(set) var activeTransport: TransportKind?
    @Published private(set) var connectedDeviceName: String?
    @Published private(set) var connectedDeviceID: String?
    @Published private(set) var isMuted: Bool = false
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var latencyMs: Int?
    @Published private(set) var isMicInUseByApp: Bool = false
    @Published private(set) var pendingPairing: PendingPairingRequest?
    @Published private(set) var trustedDevices: [TrustedDevice] = []
    @Published var statusMessage: String?

    let sinkWriter = CoreAudioSinkWriter()

    private let trustedStoreKey = "voicebridge.trustedDevices.v1"
    private var usbSessions: [Int: USBSession] = [:]
    private var wifiSessions: [ObjectIdentifier: WiFiSession] = [:]
    private var activeUSBMuxID: Int?
    private var activeWiFiClientID: ObjectIdentifier?

    private var usbClient: USBMuxClient?
    private var wifiServer: WiFiAudioServer?
    private var uiRefreshTimer: Timer?
    private var pingTimer: Timer?

    // Atomic/locked fast path for audio thread -> sink writer without waiting on MainActor
    private let fastStateLock = OSAllocatedUnfairLock(initialState: FastAudioState())

    private struct FastAudioState: Sendable {
        var activeTransport: TransportKind?
        var activeUSBMuxID: Int?
        var authorizedWiFiHost: String?
        var isMuted: Bool = false
        var latestLevel: Float = 0
        var lastLevelTimestamp: CFAbsoluteTime = 0
    }

    private struct USBSession {
        let muxDeviceID: Int
        let sendFrame: @Sendable (Data) -> Void
        let disconnect: @Sendable () -> Void
        var deviceID: String?
        var deviceName: String?
        var isAuthenticated: Bool = false
    }

    private struct WiFiSession {
        let clientID: ObjectIdentifier
        let remoteHost: String?
        let sendFrame: @Sendable (Data) -> Void
        let disconnect: @Sendable () -> Void
        var deviceID: String?
        var deviceName: String?
        var isAuthenticated: Bool = false
        var pendingCode: String?
    }

    init() {
        loadTrustedDevices()
        isDriverInstalled = sinkWriter.isDriverInstalled
        sinkWriter.onDriverAvailabilityChanged = { [weak self] installed in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isDriverInstalled = installed
                if installed && self.activeTransport != nil {
                    _ = self.sinkWriter.start()
                }
            }
        }
        setupNetworking()
        startUITimer()
    }

    deinit {
        uiRefreshTimer?.invalidate()
        pingTimer?.invalidate()
        usbClient?.stop()
        wifiServer?.stop()
        sinkWriter.stop()
    }

    func refreshDriverStatus() {
        isDriverInstalled = sinkWriter.isDriverInstalled
        isMicInUseByApp = sinkWriter.isMicActive
        if isDriverInstalled && activeTransport != nil {
            _ = sinkWriter.start()
        }
    }

    func toggleMute() {
        setMuted(!isMuted)
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        fastStateLock.withLock { state in
            state.isMuted = muted
            if muted { state.latestLevel = 0 }
        }
        if muted {
            audioLevel = 0
        }
        broadcastControlMessage(.muteState(isMuted: muted))
    }

    func disconnectCurrentDevice() {
        for session in usbSessions.values {
            session.disconnect()
        }
        for session in wifiSessions.values {
            session.disconnect()
        }
        usbSessions.removeAll()
        wifiSessions.removeAll()
        reconcileActiveTransport()
    }

    func approvePendingPairing() {
        guard let pending = pendingPairing else { return }
        guard let (clientID, session) = wifiSessions.first(where: { $0.value.deviceID == pending.id }) else {
            pendingPairing = nil
            return
        }

        let token = upsertTrustedDevice(id: pending.id, name: pending.deviceName)
        var updated = session
        updated.isAuthenticated = true
        updated.pendingCode = nil
        wifiSessions[clientID] = updated
        pendingPairing = nil

        let udpPort = wifiServer?.udpPort
        sendControl(.pairDecision(approved: true, authToken: token, udpPort: udpPort), via: session.sendFrame)
        reconcileActiveTransport()
    }

    func rejectPendingPairing() {
        guard let pending = pendingPairing else { return }
        pendingPairing = nil

        if let (clientID, session) = wifiSessions.first(where: { $0.value.deviceID == pending.id }) {
            sendControl(.pairDecision(approved: false, authToken: nil, udpPort: nil), via: session.sendFrame)
            session.disconnect()
            wifiSessions.removeValue(forKey: clientID)
        }
    }

    func removeTrustedDevice(id: String) {
        trustedDevices.removeAll { $0.id == id }
        saveTrustedDevices()

        if let (clientID, session) = wifiSessions.first(where: { $0.value.deviceID == id }) {
            session.disconnect()
            wifiSessions.removeValue(forKey: clientID)
        }
        reconcileActiveTransport()
    }

    // MARK: - Networking Setup

    private func setupNetworking() {
        let usbCallbacks = USBMuxClient.Callbacks(
            onSessionConnected: { [weak self] muxID, sendFrame, disconnect in
                Task { @MainActor [weak self] in
                    self?.handleUSBConnected(muxID: muxID, sendFrame: sendFrame, disconnect: disconnect)
                }
            },
            onControlMessage: { [weak self] muxID, msg in
                Task { @MainActor [weak self] in
                    self?.handleUSBControlMessage(muxID: muxID, message: msg)
                }
            },
            onAudioPacket: { [weak self] muxID, packet in
                self?.handleIncomingUSBAudio(muxID: muxID, packet: packet)
            },
            onSessionDisconnected: { [weak self] muxID in
                Task { @MainActor [weak self] in
                    self?.handleUSBDisconnected(muxID: muxID)
                }
            }
        )
        let usb = USBMuxClient(callbacks: usbCallbacks)
        usbClient = usb
        usb.start()

        let wifiCallbacks = WiFiAudioServer.Callbacks(
            onClientConnected: { [weak self] clientID, remoteHost, sendFrame, disconnect in
                Task { @MainActor [weak self] in
                    self?.handleWiFiConnected(clientID: clientID, remoteHost: remoteHost, sendFrame: sendFrame, disconnect: disconnect)
                }
            },
            onControlMessage: { [weak self] clientID, msg in
                Task { @MainActor [weak self] in
                    self?.handleWiFiControlMessage(clientID: clientID, message: msg)
                }
            },
            onClientDisconnected: { [weak self] clientID in
                Task { @MainActor [weak self] in
                    self?.handleWiFiDisconnected(clientID: clientID)
                }
            },
            onUDPAudioPacket: { [weak self] packet, sourceHost in
                self?.handleIncomingWiFiAudio(packet: packet, sourceHost: sourceHost)
            },
            onUDPPortReady: { _ in }
        )
        let wifi = WiFiAudioServer(callbacks: wifiCallbacks)
        wifiServer = wifi
        wifi.start()
    }

    private func startUITimer() {
        uiRefreshTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let now = CFAbsoluteTimeGetCurrent()
                let level = self.fastStateLock.withLock { state -> Float in
                    if state.isMuted || state.activeTransport == nil || (now - state.lastLevelTimestamp) > 0.25 {
                        return 0
                    }
                    return state.latestLevel
                }
                self.audioLevel = level
                self.isMicInUseByApp = self.sinkWriter.isMicActive
            }
        }

        pingTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
                if let muxID = self.activeUSBMuxID, let usb = self.usbSessions[muxID], usb.isAuthenticated {
                    self.sendControl(.ping(sentAtMs: nowMs), via: usb.sendFrame)
                } else if let clientID = self.activeWiFiClientID, let wifi = self.wifiSessions[clientID], wifi.isAuthenticated {
                    self.sendControl(.ping(sentAtMs: nowMs), via: wifi.sendFrame)
                }
            }
        }
    }

    // MARK: - USB Session Handling

    private func handleUSBConnected(
        muxID: Int,
        sendFrame: @escaping @Sendable (Data) -> Void,
        disconnect: @escaping @Sendable () -> Void
    ) {
        usbSessions[muxID] = USBSession(
            muxDeviceID: muxID,
            sendFrame: sendFrame,
            disconnect: disconnect
        )
    }

    private func handleUSBControlMessage(muxID: Int, message: ControlMessage) {
        guard var session = usbSessions[muxID] else { return }

        switch message {
        case let .hello(deviceID, deviceName, _, _, _):
            session.deviceID = deviceID
            session.deviceName = deviceName
            session.isAuthenticated = true
            usbSessions[muxID] = session

            // USB physical trust automatically trusts device and issues token for future Wi-Fi auto-connect
            let token = upsertTrustedDevice(id: deviceID, name: deviceName)
            sendControl(.pairDecision(approved: true, authToken: token, udpPort: wifiServer?.udpPort), via: session.sendFrame)
            sendControl(.muteState(isMuted: isMuted), via: session.sendFrame)
            if pendingPairing?.id == deviceID {
                pendingPairing = nil
            }
            reconcileActiveTransport()

        case let .muteState(muted):
            isMuted = muted
            fastStateLock.withLock { state in
                state.isMuted = muted
                if muted { state.latestLevel = 0 }
            }
            if muted { audioLevel = 0 }

        case let .ping(sentAtMs):
            sendControl(.pong(sentAtMs: sentAtMs), via: session.sendFrame)

        case let .pong(sentAtMs):
            let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
            if nowMs >= sentAtMs {
                latencyMs = Int(nowMs - sentAtMs)
            }

        default:
            break
        }
    }

    private func handleUSBDisconnected(muxID: Int) {
        usbSessions.removeValue(forKey: muxID)
        reconcileActiveTransport()
    }

    // MARK: - Wi-Fi Session Handling

    private func handleWiFiConnected(
        clientID: ObjectIdentifier,
        remoteHost: String?,
        sendFrame: @escaping @Sendable (Data) -> Void,
        disconnect: @escaping @Sendable () -> Void
    ) {
        wifiSessions[clientID] = WiFiSession(
            clientID: clientID,
            remoteHost: remoteHost,
            sendFrame: sendFrame,
            disconnect: disconnect
        )
    }

    private func handleWiFiControlMessage(clientID: ObjectIdentifier, message: ControlMessage) {
        guard var session = wifiSessions[clientID] else { return }

        switch message {
        case let .hello(deviceID, deviceName, _, authToken, _):
            session.deviceID = deviceID
            session.deviceName = deviceName

            if let trusted = trustedDevices.first(where: { $0.id == deviceID }),
               let authToken,
               trusted.authToken == authToken {
                session.isAuthenticated = true
                wifiSessions[clientID] = session
                _ = upsertTrustedDevice(id: deviceID, name: deviceName, existingToken: trusted.authToken)
                sendControl(.pairDecision(approved: true, authToken: trusted.authToken, udpPort: wifiServer?.udpPort), via: session.sendFrame)
                sendControl(.muteState(isMuted: isMuted), via: session.sendFrame)
                reconcileActiveTransport()
            } else {
                let code = String(format: "%04d", Int.random(in: 0...9999))
                session.isAuthenticated = false
                session.pendingCode = code
                wifiSessions[clientID] = session
                pendingPairing = PendingPairingRequest(id: deviceID, deviceName: deviceName, pairingCode: code)
                sendControl(.pairPending(pairingCode: code), via: session.sendFrame)
            }

        case let .muteState(muted):
            guard session.isAuthenticated else { return }
            isMuted = muted
            fastStateLock.withLock { state in
                state.isMuted = muted
                if muted { state.latestLevel = 0 }
            }
            if muted { audioLevel = 0 }

        case let .ping(sentAtMs):
            guard session.isAuthenticated else { return }
            sendControl(.pong(sentAtMs: sentAtMs), via: session.sendFrame)

        case let .pong(sentAtMs):
            guard session.isAuthenticated else { return }
            let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
            if nowMs >= sentAtMs {
                latencyMs = Int(nowMs - sentAtMs)
            }

        default:
            break
        }
    }

    private func handleWiFiDisconnected(clientID: ObjectIdentifier) {
        let removed = wifiSessions.removeValue(forKey: clientID)
        if let devID = removed?.deviceID, pendingPairing?.id == devID {
            pendingPairing = nil
        }
        reconcileActiveTransport()
    }

    // MARK: - Transport Arbitration

    private func reconcileActiveTransport() {
        let prevTransport = activeTransport

        if let (muxID, usb) = usbSessions.first(where: { $0.value.isAuthenticated }) {
            activeTransport = .usb
            activeUSBMuxID = muxID
            activeWiFiClientID = nil
            connectedDeviceID = usb.deviceID
            connectedDeviceName = usb.deviceName

            sinkWriter.configureLatency(for: .usb)
            if prevTransport != .usb {
                sinkWriter.resetBuffer()
            }
            if isDriverInstalled {
                _ = sinkWriter.start()
            }

            // Pause Wi-Fi UDP audio streaming while USB is active
            for wifi in wifiSessions.values where wifi.isAuthenticated {
                sendControl(.streamControl(shouldSendWiFiAudio: false), via: wifi.sendFrame)
            }

            fastStateLock.withLock { state in
                state.activeTransport = .usb
                state.activeUSBMuxID = muxID
                state.authorizedWiFiHost = nil
            }
        } else if let (clientID, wifi) = wifiSessions.first(where: { $0.value.isAuthenticated }) {
            activeTransport = .wifi
            activeUSBMuxID = nil
            activeWiFiClientID = clientID
            connectedDeviceID = wifi.deviceID
            connectedDeviceName = wifi.deviceName

            sinkWriter.configureLatency(for: .wifi)
            if prevTransport != .wifi {
                sinkWriter.resetBuffer()
            }
            if isDriverInstalled {
                _ = sinkWriter.start()
            }

            sendControl(.streamControl(shouldSendWiFiAudio: true), via: wifi.sendFrame)

            fastStateLock.withLock { state in
                state.activeTransport = .wifi
                state.activeUSBMuxID = nil
                state.authorizedWiFiHost = wifi.remoteHost
            }
        } else {
            activeTransport = nil
            activeUSBMuxID = nil
            activeWiFiClientID = nil
            connectedDeviceID = nil
            connectedDeviceName = nil
            latencyMs = nil
            audioLevel = 0
            sinkWriter.stop()

            fastStateLock.withLock { state in
                state.activeTransport = nil
                state.activeUSBMuxID = nil
                state.authorizedWiFiHost = nil
                state.latestLevel = 0
            }
        }
    }

    // MARK: - Hot Audio Ingestion (Background Threads)

    private nonisolated func handleIncomingUSBAudio(muxID: Int, packet: AudioPacket) {
        let (shouldAccept, muted) = fastStateLock.withLock { state in
            (state.activeTransport == .usb && state.activeUSBMuxID == muxID, state.isMuted)
        }
        guard shouldAccept else { return }

        let rms = sinkWriter.pushAudioPacket(packet, isMuted: muted)
        let now = CFAbsoluteTimeGetCurrent()
        fastStateLock.withLock { state in
            state.latestLevel = muted ? 0 : rms
            state.lastLevelTimestamp = now
        }
    }

    private nonisolated func handleIncomingWiFiAudio(packet: AudioPacket, sourceHost: String?) {
        let (shouldAccept, muted) = fastStateLock.withLock { state -> (Bool, Bool) in
            guard state.activeTransport == .wifi else { return (false, state.isMuted) }
            if let expectedHost = state.authorizedWiFiHost, let sourceHost, expectedHost != sourceHost {
                return (false, state.isMuted)
            }
            return (true, state.isMuted)
        }
        guard shouldAccept else { return }

        let rms = sinkWriter.pushAudioPacket(packet, isMuted: muted)
        let now = CFAbsoluteTimeGetCurrent()
        fastStateLock.withLock { state in
            state.latestLevel = muted ? 0 : rms
            state.lastLevelTimestamp = now
        }
    }

    // MARK: - Helpers & Persistence

    private func sendControl(_ message: ControlMessage, via sendFrame: @escaping @Sendable (Data) -> Void) {
        guard let data = try? message.encodeFrame() else { return }
        sendFrame(data)
    }

    private func broadcastControlMessage(_ message: ControlMessage) {
        guard let data = try? message.encodeFrame() else { return }
        for session in usbSessions.values where session.isAuthenticated {
            session.sendFrame(data)
        }
        for session in wifiSessions.values where session.isAuthenticated {
            session.sendFrame(data)
        }
    }

    @discardableResult
    private func upsertTrustedDevice(id: String, name: String, existingToken: String? = nil) -> String {
        if let idx = trustedDevices.firstIndex(where: { $0.id == id }) {
            let token = existingToken ?? trustedDevices[idx].authToken
            trustedDevices[idx].name = name
            trustedDevices[idx].authToken = token
            trustedDevices[idx].lastConnectedAt = Date()
            saveTrustedDevices()
            return token
        } else {
            let token = existingToken ?? UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let entry = TrustedDevice(id: id, name: name, authToken: token, lastConnectedAt: Date())
            trustedDevices.append(entry)
            saveTrustedDevices()
            return token
        }
    }

    private func loadTrustedDevices() {
        guard let data = UserDefaults.standard.data(forKey: trustedStoreKey),
              let decoded = try? JSONDecoder().decode([TrustedDevice].self, from: data) else {
            trustedDevices = []
            return
        }
        trustedDevices = decoded
    }

    private func saveTrustedDevices() {
        if let encoded = try? JSONEncoder().encode(trustedDevices) {
            UserDefaults.standard.set(encoded, forKey: trustedStoreKey)
        }
    }
}
