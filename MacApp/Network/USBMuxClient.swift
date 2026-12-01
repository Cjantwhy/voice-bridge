import Darwin
import Foundation
import VoiceBridgeShared

final class USBMuxClient: @unchecked Sendable {
    private static let socketPath = "/var/run/usbmuxd"
    private static let headerSize = 16
    private static let protocolPlistVersion: UInt32 = 1
    private static let messagePlist: UInt32 = 8

    struct Callbacks: Sendable {
        var onSessionConnected: @Sendable (_ muxDeviceID: Int, _ sendFrame: @escaping @Sendable (Data) -> Void, _ disconnect: @escaping @Sendable () -> Void) -> Void
        var onControlMessage: @Sendable (_ muxDeviceID: Int, _ message: ControlMessage) -> Void
        var onAudioPacket: @Sendable (_ muxDeviceID: Int, _ packet: AudioPacket) -> Void
        var onSessionDisconnected: @Sendable (_ muxDeviceID: Int) -> Void
    }

    private let callbacks: Callbacks
    private let queue = DispatchQueue(label: "com.voicebridge.usbmux.listener")
    private let lock = NSLock()
    private var isRunning = false
    private var listenerFD: Int32 = -1
    private var deviceWorkers: [Int: USBDeviceWorker] = [:]
    private var tagCounter: UInt32 = 1

    init(callbacks: Callbacks) {
        self.callbacks = callbacks
    }

    func start() {
        lock.lock()
        guard !isRunning else {
            lock.unlock()
            return
        }
        isRunning = true
        lock.unlock()

        queue.async { [weak self] in
            self?.runListenLoop()
        }
    }

    func stop() {
        lock.lock()
        isRunning = false
        let fd = listenerFD
        listenerFD = -1
        let workers = Array(deviceWorkers.values)
        deviceWorkers.removeAll()
        lock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        workers.forEach { $0.stop() }
    }

    private func shouldContinue() -> Bool {
        lock.lock()
        let running = isRunning
        lock.unlock()
        return running
    }

    private func nextTag() -> UInt32 {
        lock.lock()
        let tag = tagCounter
        tagCounter &+= 1
        if tagCounter == 0 { tagCounter = 1 }
        lock.unlock()
        return tag
    }

    private func runListenLoop() {
        while shouldContinue() {
            guard let fd = Self.connectUnixSocket() else {
                Thread.sleep(forTimeInterval: 2.0)
                continue
            }

            lock.lock()
            listenerFD = fd
            lock.unlock()

            let listenPlist: [String: Any] = [
                "MessageType": "Listen",
                "ClientVersionString": "VoiceBridgeMac",
                "ProgName": "VoiceBridgeMac"
            ]

            guard Self.sendPlistMessage(fd: fd, tag: nextTag(), plist: listenPlist),
                  let firstReply = Self.readPlistMessage(fd: fd),
                  (firstReply["MessageType"] as? String) == "Result",
                  (firstReply["Number"] as? Int) == 0 else {
                Self.closeFD(fd)
                lock.lock()
                if listenerFD == fd { listenerFD = -1 }
                lock.unlock()
                Thread.sleep(forTimeInterval: 2.0)
                continue
            }

            while shouldContinue(), let event = Self.readPlistMessage(fd: fd) {
                guard let msgType = event["MessageType"] as? String else { continue }
                if msgType == "Attached", let muxID = event["DeviceID"] as? Int {
                    let props = event["Properties"] as? [String: Any]
                    let connType = (props?["ConnectionType"] as? String) ?? "USB"
                    if connType == "USB" {
                        startWorkerIfNeeded(for: muxID)
                    }
                } else if msgType == "Detached", let muxID = event["DeviceID"] as? Int {
                    stopWorker(for: muxID)
                }
            }

            Self.closeFD(fd)
            lock.lock()
            if listenerFD == fd { listenerFD = -1 }
            let workers = Array(deviceWorkers.values)
            deviceWorkers.removeAll()
            lock.unlock()
            workers.forEach { $0.stop() }

            if shouldContinue() {
                Thread.sleep(forTimeInterval: 1.0)
            }
        }
    }

    private func startWorkerIfNeeded(for muxDeviceID: Int) {
        lock.lock()
        guard isRunning, deviceWorkers[muxDeviceID] == nil else {
            lock.unlock()
            return
        }
        let worker = USBDeviceWorker(muxDeviceID: muxDeviceID, callbacks: callbacks, tagProvider: { [weak self] in
            self?.nextTag() ?? 1
        })
        deviceWorkers[muxDeviceID] = worker
        lock.unlock()
        worker.start()
    }

    private func stopWorker(for muxDeviceID: Int) {
        lock.lock()
        let worker = deviceWorkers.removeValue(forKey: muxDeviceID)
        lock.unlock()
        worker?.stop()
    }

    // MARK: - Low-level usbmuxd Framing

    fileprivate static func connectUnixSocket() -> Int32? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(fd)
            return nil
        }

        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            let rawPtr = UnsafeMutableRawPointer(sunPathPtr).assumingMemoryBound(to: UInt8.self)
            for (index, byte) in pathBytes.enumerated() {
                rawPtr[index] = byte
            }
            rawPtr[pathBytes.count] = 0
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, addrLen)
            }
        }

        guard result == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    fileprivate static func closeFD(_ fd: Int32) {
        guard fd >= 0 else { return }
        Darwin.shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }

    fileprivate static func sendPlistMessage(fd: Int32, tag: UInt32, plist: [String: Any]) -> Bool {
        guard let body = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) else {
            return false
        }
        let totalLength = UInt32(headerSize + body.count)
        var packet = Data(capacity: Int(totalLength))

        appendLE(totalLength, to: &packet)
        appendLE(protocolPlistVersion, to: &packet)
        appendLE(messagePlist, to: &packet)
        appendLE(tag, to: &packet)
        packet.append(body)

        return writeAll(fd: fd, data: packet)
    }

    fileprivate static func readPlistMessage(fd: Int32) -> [String: Any]? {
        guard let headerData = readExact(fd: fd, count: headerSize) else { return nil }
        let totalLength = readLE(headerData, offset: 0)
        guard totalLength >= UInt32(headerSize), totalLength <= 1_048_576 else { return nil }
        let bodyLength = Int(totalLength) - headerSize
        guard bodyLength > 0, let bodyData = readExact(fd: fd, count: bodyLength) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: bodyData, options: [], format: nil)) as? [String: Any]
    }

    fileprivate static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var sent = 0
            while sent < rawBuffer.count {
                let n = Darwin.send(fd, base.advanced(by: sent), rawBuffer.count - sent, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        var data = Data(count: count)
        var received = 0
        let ok = data.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return false }
            while received < count {
                let n = Darwin.recv(fd, base.advanced(by: received), count - received, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                received += n
            }
            return true
        }
        return ok ? data : nil
    }

    private static func appendLE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func readLE(_ data: Data, offset: Int) -> UInt32 {
        var raw: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &raw) { dest in
            data.copyBytes(to: dest, from: offset..<(offset + 4))
        }
        return UInt32(littleEndian: raw)
    }
}

private final class USBDeviceWorker: @unchecked Sendable {
    private let muxDeviceID: Int
    private let callbacks: USBMuxClient.Callbacks
    private let tagProvider: () -> UInt32
    private let readQueue: DispatchQueue
    private let writeQueue: DispatchQueue
    private let lock = NSLock()
    private var isStopped = false
    private var activeFD: Int32 = -1

    init(
        muxDeviceID: Int,
        callbacks: USBMuxClient.Callbacks,
        tagProvider: @escaping () -> UInt32
    ) {
        self.muxDeviceID = muxDeviceID
        self.callbacks = callbacks
        self.tagProvider = tagProvider
        self.readQueue = DispatchQueue(label: "com.voicebridge.usbmux.read.\(muxDeviceID)")
        self.writeQueue = DispatchQueue(label: "com.voicebridge.usbmux.write.\(muxDeviceID)")
    }

    func start() {
        readQueue.async { [weak self] in
            self?.runConnectLoop()
        }
    }

    func stop() {
        lock.lock()
        isStopped = true
        let fd = activeFD
        activeFD = -1
        lock.unlock()

        if fd >= 0 {
            USBMuxClient.closeFD(fd)
        }
    }

    private func shouldStop() -> Bool {
        lock.lock()
        let stopped = isStopped
        lock.unlock()
        return stopped
    }

    private func runConnectLoop() {
        while !shouldStop() {
            guard let fd = USBMuxClient.connectUnixSocket() else {
                Thread.sleep(forTimeInterval: 1.5)
                continue
            }

            let connectPlist: [String: Any] = [
                "MessageType": "Connect",
                "ClientVersionString": "VoiceBridgeMac",
                "ProgName": "VoiceBridgeMac",
                "DeviceID": muxDeviceID,
                "PortNumber": Int(ProtocolConstants.usbPort.bigEndian)
            ]

            guard USBMuxClient.sendPlistMessage(fd: fd, tag: tagProvider(), plist: connectPlist),
                  let reply = USBMuxClient.readPlistMessage(fd: fd),
                  (reply["MessageType"] as? String) == "Result",
                  (reply["Number"] as? Int) == 0 else {
                USBMuxClient.closeFD(fd)
                Thread.sleep(forTimeInterval: 1.5)
                continue
            }

            lock.lock()
            if isStopped {
                lock.unlock()
                USBMuxClient.closeFD(fd)
                return
            }
            activeFD = fd
            lock.unlock()

            let sendFrame: @Sendable (Data) -> Void = { [weak self] data in
                self?.writeQueue.async {
                    guard let self else { return }
                    self.lock.lock()
                    let currentFD = self.activeFD
                    self.lock.unlock()
                    guard currentFD >= 0 else { return }
                    if !USBMuxClient.writeAll(fd: currentFD, data: data) {
                        USBMuxClient.closeFD(currentFD)
                    }
                }
            }

            let disconnect: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let currentFD = self.activeFD
                self.activeFD = -1
                self.lock.unlock()
                if currentFD >= 0 {
                    USBMuxClient.closeFD(currentFD)
                }
            }

            callbacks.onSessionConnected(muxDeviceID, sendFrame, disconnect)

            var decoder = StreamFrameDecoder()
            var readBuffer = [UInt8](repeating: 0, count: 16_384)
            let jsonDecoder = JSONDecoder()

            while !shouldStop() {
                let n = Darwin.recv(fd, &readBuffer, readBuffer.count, 0)
                if n > 0 {
                    let chunk = Data(readBuffer[0..<n])
                    do {
                        let frames = try decoder.append(chunk)
                        for (frameType, payload) in frames {
                            switch frameType {
                            case .controlJSON:
                                if let msg = try? jsonDecoder.decode(ControlMessage.self, from: payload) {
                                    callbacks.onControlMessage(muxDeviceID, msg)
                                }
                            case .audioPacket:
                                if let packet = AudioPacket.decode(from: payload) {
                                    callbacks.onAudioPacket(muxDeviceID, packet)
                                }
                            }
                        }
                    } catch {
                        break
                    }
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }

            lock.lock()
            if activeFD == fd {
                activeFD = -1
            }
            lock.unlock()
            USBMuxClient.closeFD(fd)
            callbacks.onSessionDisconnected(muxDeviceID)

            if !shouldStop() {
                Thread.sleep(forTimeInterval: 1.0)
            }
        }
    }
}
