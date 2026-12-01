import Foundation

public enum TransportKind: String, Codable, Sendable, Equatable {
    case usb
    case wifi
}

public enum ControlMessage: Codable, Sendable, Equatable {
    case hello(deviceID: String, deviceName: String, appVersion: String, authToken: String?, transport: TransportKind)
    case pairPending(pairingCode: String)
    case pairDecision(approved: Bool, authToken: String?, udpPort: UInt16?)
    case muteState(isMuted: Bool)
    case streamControl(shouldSendWiFiAudio: Bool)
    case ping(sentAtMs: UInt64)
    case pong(sentAtMs: UInt64)

    public func encodeFrame() throws -> Data {
        let jsonData = try JSONEncoder().encode(self)
        return StreamFrameCodec.encode(type: .controlJSON, payload: jsonData)
    }
}

public enum StreamFrameType: UInt8, Sendable, Equatable {
    case controlJSON = 0x01
    case audioPacket = 0x02
}

public enum StreamFrameError: Error, Equatable {
    case unknownFrameType(UInt8)
    case payloadTooLarge(UInt32)
}

public enum StreamFrameCodec {
    public static let headerSize = 5
    public static let maxPayloadSize: UInt32 = 1_048_576 // 1 MB

    public static func encode(type: StreamFrameType, payload: Data) -> Data {
        var data = Data(capacity: headerSize + payload.count)
        data.append(type.rawValue)
        var lengthBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }
}

public struct StreamFrameDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ chunk: Data) throws -> [(StreamFrameType, Data)] {
        if !chunk.isEmpty {
            buffer.append(chunk)
        }

        var frames: [(StreamFrameType, Data)] = []
        var offset = buffer.startIndex

        while buffer.distance(from: offset, to: buffer.endIndex) >= StreamFrameCodec.headerSize {
            let typeByte = buffer[offset]
            guard let frameType = StreamFrameType(rawValue: typeByte) else {
                buffer.removeAll(keepingCapacity: false)
                throw StreamFrameError.unknownFrameType(typeByte)
            }

            let lenStart = buffer.index(offset, offsetBy: 1)
            let lenEnd = buffer.index(offset, offsetBy: 5)
            var lengthBE: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &lengthBE) { dest in
                buffer.copyBytes(to: dest, from: lenStart..<lenEnd)
            }
            let payloadLength = UInt32(bigEndian: lengthBE)

            if payloadLength > StreamFrameCodec.maxPayloadSize {
                buffer.removeAll(keepingCapacity: false)
                throw StreamFrameError.payloadTooLarge(payloadLength)
            }

            let totalFrameBytes = StreamFrameCodec.headerSize + Int(payloadLength)
            guard buffer.distance(from: offset, to: buffer.endIndex) >= totalFrameBytes else {
                break
            }

            let payloadStart = lenEnd
            let payloadEnd = buffer.index(payloadStart, offsetBy: Int(payloadLength))
            let payload = Data(buffer[payloadStart..<payloadEnd])
            frames.append((frameType, payload))
            offset = payloadEnd
        }

        if offset > buffer.startIndex {
            buffer.removeSubrange(buffer.startIndex..<offset)
        }

        return frames
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }
}
