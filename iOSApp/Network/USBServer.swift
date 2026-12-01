import Foundation
import Network
import VoiceBridgeShared

final class USBServer: @unchecked Sendable {
    struct Callbacks: Sendable {
        var onConnected: @Sendable () -> Void
        var onControlMessage: @Sendable (ControlMessage) -> Void
        var onDisconnected: @Sendable () -> Void
    }

    private let callbacks: Callbacks
    private let queue = DispatchQueue(label: "com.voicebridge.ios.usbserver")
    private let lock = NSLock()
    private var listener: NWListener?
    private var activeConnection: NWConnection?
    private var decoder = StreamFrameDecoder()
    private let jsonDecoder = JSONDecoder()
    private var isStarted = false

    init(callbacks: Callbacks) {
        self.callbacks = callbacks
    }

    var isConnected: Bool {
        lock.lock()
        let connected = activeConnection != nil
        lock.unlock()
        return connected
    }

    func start() {
        lock.lock()
        guard !isStarted else {
            lock.unlock()
            return
        }
        isStarted = true
        lock.unlock()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true

        guard let port = NWEndpoint.Port(rawValue: ProtocolConstants.usbPort),
              let listener = try? NWListener(using: params, on: port) else {
            return
        }

        listener.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                self?.restartListenerAfterDelay()
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.acceptConnection(connection)
        }

        lock.lock()
        self.listener = listener
        lock.unlock()
        listener.start(queue: queue)
    }

    func stop() {
        lock.lock()
        isStarted = false
        let currentListener = listener
        let conn = activeConnection
        listener = nil
        activeConnection = nil
        decoder.reset()
        lock.unlock()

        currentListener?.cancel()
        conn?.cancel()
    }

    func sendControl(_ message: ControlMessage) {
        guard let data = try? message.encodeFrame() else { return }
        sendRawFrame(data)
    }

    func sendAudioPacket(_ packet: AudioPacket) {
        let frame = StreamFrameCodec.encode(type: .audioPacket, payload: packet.encode())
        sendRawFrame(frame)
    }

    private func sendRawFrame(_ data: Data) {
        lock.lock()
        let conn = activeConnection
        lock.unlock()
        guard let conn else { return }
        conn.send(content: data, completion: .contentProcessed { _ in })
    }

    private func acceptConnection(_ connection: NWConnection) {
        lock.lock()
        let previous = activeConnection
        activeConnection = connection
        decoder.reset()
        lock.unlock()

        previous?.cancel()

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                self.callbacks.onConnected()
                self.receiveNext(on: connection)
            case .failed, .cancelled:
                self.handleConnectionClosed(connection)
            default:
                break
            }
        }

        connection.start(queue: queue)
    }

    private func receiveNext(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                do {
                    self.lock.lock()
                    let frames = try self.decoder.append(data)
                    self.lock.unlock()

                    for (frameType, payload) in frames where frameType == .controlJSON {
                        if let msg = try? self.jsonDecoder.decode(ControlMessage.self, from: payload) {
                            self.callbacks.onControlMessage(msg)
                        }
                    }
                } catch {
                    connection.cancel()
                    self.handleConnectionClosed(connection)
                    return
                }
            }

            if isComplete || error != nil {
                connection.cancel()
                self.handleConnectionClosed(connection)
            } else {
                self.receiveNext(on: connection)
            }
        }
    }

    private func handleConnectionClosed(_ connection: NWConnection) {
        lock.lock()
        let wasActive = (activeConnection === connection)
        if wasActive {
            activeConnection = nil
            decoder.reset()
        }
        lock.unlock()

        if wasActive {
            callbacks.onDisconnected()
        }
    }

    private func restartListenerAfterDelay() {
        queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let shouldRestart = self.isStarted
            self.listener?.cancel()
            self.listener = nil
            self.isStarted = false
            self.lock.unlock()
            if shouldRestart {
                self.start()
            }
        }
    }
}
