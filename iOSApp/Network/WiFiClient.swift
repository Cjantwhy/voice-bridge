import Foundation
import Network
import VoiceBridgeShared

struct DiscoveredMac: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let endpoint: NWEndpoint
}

final class WiFiClient: @unchecked Sendable {
    struct Callbacks: Sendable {
        var onDiscoveredMacsChanged: @Sendable ([DiscoveredMac]) -> Void
        var onTCPConnected: @Sendable (_ macID: String, _ macName: String) -> Void
        var onControlMessage: @Sendable (_ macID: String, _ message: ControlMessage) -> Void
        var onDisconnected: @Sendable (_ macID: String?) -> Void
    }

    private let callbacks: Callbacks
    private let queue = DispatchQueue(label: "com.voicebridge.ios.wificlient")
    private let lock = NSLock()

    private var browser: NWBrowser?
    private var tcpConnection: NWConnection?
    private var udpConnection: NWConnection?
    private var decoder = StreamFrameDecoder()
    private let jsonDecoder = JSONDecoder()
    private var connectedMac: DiscoveredMac?
    private var discoveredMacs: [DiscoveredMac] = []
    private var isStarted = false

    init(callbacks: Callbacks) {
        self.callbacks = callbacks
    }

    func startBrowsing() {
        lock.lock()
        guard !isStarted else {
            lock.unlock()
            return
        }
        isStarted = true
        lock.unlock()

        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjour(type: ProtocolConstants.bonjourServiceType, domain: "local.")
        let browser = NWBrowser(for: descriptor, using: params)

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            let list: [DiscoveredMac] = results.compactMap { result in
                guard case let .service(name, type, domain, _) = result.endpoint else {
                    return nil
                }
                let id = "\(name).\(type).\(domain)"
                return DiscoveredMac(id: id, name: name, endpoint: result.endpoint)
            }.sorted { $0.name < $1.name }

            self.lock.lock()
            self.discoveredMacs = list
            self.lock.unlock()
            self.callbacks.onDiscoveredMacsChanged(list)
        }

        lock.lock()
        self.browser = browser
        lock.unlock()
        browser.start(queue: queue)
    }

    func stop() {
        lock.lock()
        isStarted = false
        let currentBrowser = browser
        browser = nil
        discoveredMacs.removeAll()
        lock.unlock()

        currentBrowser?.cancel()
        disconnect()
    }

    func connect(to mac: DiscoveredMac) {
        disconnect()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.includePeerToPeer = true

        let conn = NWConnection(to: mac.endpoint, using: params)

        lock.lock()
        tcpConnection = conn
        connectedMac = mac
        decoder.reset()
        lock.unlock()

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            switch state {
            case .ready:
                self.callbacks.onTCPConnected(mac.id, mac.name)
                self.receiveNext(on: conn, macID: mac.id)
            case .failed, .cancelled:
                self.handleTCPClosed(conn)
            default:
                break
            }
        }

        conn.start(queue: queue)
    }

    func disconnect() {
        lock.lock()
        let tcp = tcpConnection
        let udp = udpConnection
        let macID = connectedMac?.id
        tcpConnection = nil
        udpConnection = nil
        connectedMac = nil
        decoder.reset()
        lock.unlock()

        tcp?.cancel()
        udp?.cancel()
        if macID != nil {
            callbacks.onDisconnected(macID)
        }
    }

    func openUDPAudioStream(port: UInt16) {
        lock.lock()
        let tcp = tcpConnection
        let existingUDP = udpConnection
        lock.unlock()

        existingUDP?.cancel()

        guard let remoteEndpoint = tcp?.currentPath?.remoteEndpoint,
              case let .hostPort(host, _) = remoteEndpoint,
              let nwPort = NWEndpoint.Port(rawValue: port) else {
            return
        }

        let params = NWParameters.udp
        params.includePeerToPeer = true
        let udpEndpoint = NWEndpoint.hostPort(host: host, port: nwPort)
        let udp = NWConnection(to: udpEndpoint, using: params)

        lock.lock()
        udpConnection = udp
        lock.unlock()
        udp.start(queue: queue)
    }

    func closeUDPAudioStream() {
        lock.lock()
        let udp = udpConnection
        udpConnection = nil
        lock.unlock()
        udp?.cancel()
    }

    func sendControl(_ message: ControlMessage) {
        guard let data = try? message.encodeFrame() else { return }
        lock.lock()
        let conn = tcpConnection
        lock.unlock()
        conn?.send(content: data, completion: .contentProcessed { _ in })
    }

    func sendUDPAudioPacket(_ packet: AudioPacket) {
        lock.lock()
        let udp = udpConnection
        lock.unlock()
        guard let udp else { return }
        udp.send(content: packet.encode(), completion: .contentProcessed { _ in })
    }

    private func receiveNext(on connection: NWConnection, macID: String) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                do {
                    self.lock.lock()
                    let frames = try self.decoder.append(data)
                    self.lock.unlock()

                    for (frameType, payload) in frames where frameType == .controlJSON {
                        if let msg = try? self.jsonDecoder.decode(ControlMessage.self, from: payload) {
                            self.callbacks.onControlMessage(macID, msg)
                        }
                    }
                } catch {
                    self.handleTCPClosed(connection)
                    return
                }
            }

            if isComplete || error != nil {
                self.handleTCPClosed(connection)
            } else {
                self.receiveNext(on: connection, macID: macID)
            }
        }
    }

    private func handleTCPClosed(_ connection: NWConnection) {
        lock.lock()
        let isCurrent = (tcpConnection === connection)
        let macID = connectedMac?.id
        let udp = udpConnection
        if isCurrent {
            tcpConnection = nil
            udpConnection = nil
            connectedMac = nil
            decoder.reset()
        }
        lock.unlock()

        connection.cancel()
        if isCurrent {
            udp?.cancel()
            callbacks.onDisconnected(macID)
        }
    }
}
