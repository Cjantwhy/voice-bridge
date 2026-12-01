import Foundation

public struct AudioPacket: Sendable, Equatable {
    public static let headerSize = 20
    public static let magicBytes: (UInt8, UInt8, UInt8, UInt8) = (0x56, 0x42, 0x41, 0x31) // "VBA1"
    public static let flagMuted: UInt16 = 0x0001

    public let sequence: UInt32
    public let timestampMs: UInt64
    public let frameCount: UInt16
    public let flags: UInt16
    public let pcmData: Data

    public var isMuted: Bool {
        (flags & Self.flagMuted) != 0
    }

    public init(
        sequence: UInt32,
        timestampMs: UInt64,
        frameCount: UInt16,
        flags: UInt16 = 0,
        pcmData: Data
    ) {
        self.sequence = sequence
        self.timestampMs = timestampMs
        self.frameCount = frameCount
        self.flags = flags
        self.pcmData = pcmData
    }

    public func encode() -> Data {
        var data = Data(capacity: Self.headerSize + pcmData.count)
        data.append(Self.magicBytes.0)
        data.append(Self.magicBytes.1)
        data.append(Self.magicBytes.2)
        data.append(Self.magicBytes.3)

        var seqBE = sequence.bigEndian
        withUnsafeBytes(of: &seqBE) { data.append(contentsOf: $0) }

        var tsBE = timestampMs.bigEndian
        withUnsafeBytes(of: &tsBE) { data.append(contentsOf: $0) }

        var fcBE = frameCount.bigEndian
        withUnsafeBytes(of: &fcBE) { data.append(contentsOf: $0) }

        var flBE = flags.bigEndian
        withUnsafeBytes(of: &flBE) { data.append(contentsOf: $0) }

        data.append(pcmData)
        return data
    }

    public static func decode(from data: Data) -> AudioPacket? {
        guard data.count >= headerSize else { return nil }
        let base = data.startIndex
        guard data[base] == magicBytes.0,
              data[base + 1] == magicBytes.1,
              data[base + 2] == magicBytes.2,
              data[base + 3] == magicBytes.3 else {
            return nil
        }

        let seq = readBigEndianUInt32(data, offset: base + 4)
        let ts = readBigEndianUInt64(data, offset: base + 8)
        let fc = readBigEndianUInt16(data, offset: base + 16)
        let fl = readBigEndianUInt16(data, offset: base + 18)

        let expectedBytes = Int(fc) * ProtocolConstants.bytesPerSample
        guard data.count == headerSize + expectedBytes else {
            return nil
        }

        let pcm = Data(data[(base + headerSize)..<data.endIndex])
        return AudioPacket(sequence: seq, timestampMs: ts, frameCount: fc, flags: fl, pcmData: pcm)
    }

    @inlinable
    public static func int16ToFloat32(_ sample: Int16) -> Float {
        Float(sample) / 32768.0
    }

    @inlinable
    public static func float32ToInt16(_ sample: Float) -> Int16 {
        let clamped = max(-1.0, min(1.0, sample))
        let scaled = clamped * 32767.0
        return Int16(scaled.rounded())
    }

    private static func readBigEndianUInt16(_ data: Data, offset: Int) -> UInt16 {
        var raw: UInt16 = 0
        _ = withUnsafeMutableBytes(of: &raw) { dest in
            data.copyBytes(to: dest, from: offset..<(offset + 2))
        }
        return UInt16(bigEndian: raw)
    }

    private static func readBigEndianUInt32(_ data: Data, offset: Int) -> UInt32 {
        var raw: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &raw) { dest in
            data.copyBytes(to: dest, from: offset..<(offset + 4))
        }
        return UInt32(bigEndian: raw)
    }

    private static func readBigEndianUInt64(_ data: Data, offset: Int) -> UInt64 {
        var raw: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &raw) { dest in
            data.copyBytes(to: dest, from: offset..<(offset + 8))
        }
        return UInt64(bigEndian: raw)
    }
}
