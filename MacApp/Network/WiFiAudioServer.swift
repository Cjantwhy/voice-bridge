import Foundation
import Network
import VoiceBridgeShared

final class WiFiAudioServer: @unchecked Sendable {
    struct Callbacks: Sendable {
        var onClientConnected: @Sendable (_ clientID: ObjectIdentifier, _ remoteHost: String?, _ sendFrame: @escaping @Sendable (Data) -> Void, _ disconnect: @escaping @Sendable () -> Void) -> Void
        var onControlMessage: @Sendable (_ clientID: ObjectIdentifier, _ message: ControlMessage) -> Void
        var onClientDisconnected: @Sendable (_ clientID: ObjectIdentifier) -> Void
        var onUDPAudioPacket: @Sendable (_ packet: AudioPacket, _ sourceHost: String?) -> Void
        var onUDPPortReady: @Sendable (_ port: UInt16) -> Void
    }

    private let callbacks: Callbacks
    private let queue = DispatchQueue(label: "com.voicebridge.wifi.server")
    private let lock = NSLock()
    private var tcpListener: NWListener?
    private var udpListener: NWListener?
    private var tcpClients: [ObjectIdentifier: TCPClientSession] = [:]
    private var currentUDPPort: UInt16?
    private var isStarted = false

    init(callbacks: Callbacks) {
        self.callbacks = callbacks
    }

    var udpPort: UInt16? {
        lock.lock()
        let port = currentUDPPort
        lock.unlock()
        return port
    }

    func start() {
        lock.lock()
        guard !isStarted else {
            lock.unlock()
            return
        }
        isStarted = true
        lock.unlock()

        startUDPListener()
        startTCPListener()
    }

    func stop() {
        lock.lock()
        isStarted = false
        let tcp = tcpListener
        let udp = udpListener
        tcpListener = nil
        udpListener = nil
        currentUDPPort = nil
        let sessions = Array(tcpClients.values)
        tcpClients.removeAll()
        lock.unlock()

        tcp?.cancel()
        udp?.cancel()
        sessions.forEach { $0.cancel() }
    }

    private func startTCPListener() {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        params.allowLocalEndpointReuse = true

        guard let listener = try? NWListener(using: params) else { return }
        let serviceName = Host.current().localizedName ?? "Mac Studio"
        listener.service = NWListener.Service(name: serviceName, type: ProtocolConstants.bonjourServiceType)

        listener.stateUpdateHandler = { state in
            if case .failed = state {
                listener.cancel()
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.handleNewTCPConnection(connection)
        }

        lock.lock()
        tcpListener = listener
        lock.unlock()
        listener.start(queue: queue)
    }

    private func startUDPListener() {
        let params = NWParameters.udp
        params.includePeerToPeer = true
        params.allowLocalEndpointReuse = true

        guard let listener = try? NWListener(using: params) else { return }

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            if case .ready = state, let port = listener.port?.rawValue {
                self.lock.lock()
                self.currentUDPPort = port
                self.lock.unlock()
                self.callbacks.onUDPPortReady(port)
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.handleNewUDPConnection(connection)
        }

        lock.lock()
        udpListener = listener
        lock.unlock()
        listener.start(queue: queue)
    }

    private func handleNewTCPConnection(_ connection: NWConnection) {
        let clientID = ObjectIdentifier(connection)
        let session = TCPClientSession(
            id: clientID,
            connection: connection,
            onMessage: { [weak self] msg in
                self?.callbacks.onControlMessage(clientID, msg)
            },
            onClosed: { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self.tcpClients.removeValue(forKey: clientID)
                self.lock.unlock()
                self.callbacks.onClientDisconnected(clientID)
            }
        )

        lock.lock()
        tcpClients[clientID] = session
        lock.unlock()

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                let remoteHost = Self.extractHost(from: connection.currentPath?.remoteEndpoint ?? connection.endpoint)
                self.callbacks.onClientConnected(
                    clientID,
                    remoteHost,
                    { data in session.send(data) },
                    { session.cancel() }
                )
                session.startReceiving()
            case .failed, .cancelled:
                session.closeOnce()
            default:
                break
            }
        }

        connection.start(queue: queue)
    }

    private func handleNewUDPConnection(_ connection: NWConnection) {
        let remoteHost = Self.extractHost(from: connection.endpoint)

        connection.stateUpdateHandler = { state in
            if case .failed = state {
                connection.cancel()
            }
        }

        func receiveNext() {
            connection.receiveMessage { [weak self] data, _, _, error in
                if let data, !data.isEmpty, let packet = AudioPacket.decode(from: data) {
                    let resolvedHost = Self.extractHost(from: connection.currentPath?.remoteEndpoint ?? connection.endpoint) ?? remoteHost
                    self?.callbacks.onUDPAudioPacket(packet, resolvedHost)
                }
                if error == nil {
                    receiveNext()
                } else {
                    connection.cancel()
                }
            }
        }

        connection.start(queue: queue)
        receiveNext()
    }

    static func extractHost(from endpoint: NWEndpoint?) -> String? {
        guard let endpoint else { return nil }
        if case let .hostPort(host, _) = endpoint {
            switch host {
            case .ipv4(let addr):
                return addr.debugDescription.components(separatedBy: "%").first
            case .ipv6(let addr):
                return addr.debugDescription.components(separatedBy: "%").first
            case .name(let name, _):
                return name
            @unknown default:
                return nil
            }
        }
        return nil
    }
}

private final class TCPClientSession: @unchecked Sendable {
    let id: ObjectIdentifier
    private let connection: NWConnection
    private let onMessage: @Sendable (ControlMessage) -> Void
    private let onClosed: @Sendable () -> Void
    private let lock = NSLock()
    private var decoder = StreamFrameDecoder()
    private let jsonDecoder = JSONDecoder()
    private var didClose = false

    init(
        id: ObjectIdentifier,
        connection: NWConnection,
        onMessage: @escaping @Sendable (ControlMessage) -> Void,
        onClosed: @escaping @Sendable () -> Void
    ) {
        self.id = id
        self.connection = connection
        self.onMessage = onMessage
        self.onClosed = onClosed
    }

    func startReceiving() {
        receiveNext()
    }

    func send(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func cancel() {
        connection.cancel()
        closeOnce()
    }

    func closeOnce() {
        lock.lock()
        let shouldNotify = !didClose
        didClose = true
        lock.unlock()
        if shouldNotify {
            onClosed()
        }
    }

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                do {
                    let frames = try self.decoder.append(data)
                    for (frameType, payload) in frames where frameType == .controlJSON {
                        if let msg = try? self.jsonDecoder.decode(ControlMessage.self, from: payload) {
                            self.onMessage(msg)
                        }
                    }
                } catch {
                    self.cancel()
                    return
                }
            }

            if isComplete || error != nil {
                self.cancel()
            } else {
                self.receiveNext()
            }
        }
    }
}
