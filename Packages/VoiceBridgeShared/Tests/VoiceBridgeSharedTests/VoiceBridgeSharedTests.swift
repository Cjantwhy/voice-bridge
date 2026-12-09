import XCTest
@testable import VoiceBridgeShared

final class VoiceBridgeSharedTests: XCTestCase {
    func testAudioPacketRoundTrip() {
        var pcm = Data(capacity: 960)
        for i in 0..<480 {
            let sample = Int16(truncatingIfNeeded: (i * 137) - 16000)
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }

        let packet = AudioPacket(
            sequence: 42,
            timestampMs: 1_700_000_000_123,
            frameCount: 480,
            flags: AudioPacket.flagMuted,
            pcmData: pcm
        )

        let encoded = packet.encode()
        XCTAssertEqual(encoded.count, AudioPacket.headerSize + 960)

        let decoded = AudioPacket.decode(from: encoded)
        XCTAssertEqual(decoded, packet)
        XCTAssertTrue(decoded?.isMuted == true)
    }

    func testAudioPacketRejectsMalformedData() {
        XCTAssertNil(AudioPacket.decode(from: Data([0x00, 0x01, 0x02])))

        var badMagic = AudioPacket(sequence: 1, timestampMs: 2, frameCount: 2, pcmData: Data([0, 0, 0, 0])).encode()
        badMagic[0] = 0x58
        XCTAssertNil(AudioPacket.decode(from: badMagic))

        let truncated = AudioPacket(sequence: 1, timestampMs: 2, frameCount: 4, pcmData: Data(repeating: 0, count: 8)).encode().dropLast(2)
        XCTAssertNil(AudioPacket.decode(from: Data(truncated)))
    }

    func testControlMessageAndStreamFrameDecoderFragmentedAndCoalesced() throws {
        let msg1 = ControlMessage.hello(
            deviceID: "dev-123",
            deviceName: "Test iPhone",
            appVersion: "1.0",
            authToken: "tok-abc",
            transport: .wifi
        )
        let msg2 = ControlMessage.muteState(isMuted: true)
        let audioPayload = AudioPacket(sequence: 7, timestampMs: 999, frameCount: 2, pcmData: Data([1, 0, 2, 0])).encode()

        var combined = Data()
        combined.append(try msg1.encodeFrame())
        combined.append(try msg2.encodeFrame())
        combined.append(StreamFrameCodec.encode(type: .audioPacket, payload: audioPayload))

        var decoder = StreamFrameDecoder()
        var decodedFrames: [(StreamFrameType, Data)] = []

        // Feed 3 bytes at a time to exercise arbitrary fragmentation
        var idx = combined.startIndex
        while idx < combined.endIndex {
            let next = combined.index(idx, offsetBy: 3, limitedBy: combined.endIndex) ?? combined.endIndex
            let chunk = Data(combined[idx..<next])
            decodedFrames.append(contentsOf: try decoder.append(chunk))
            idx = next
        }

        XCTAssertEqual(decodedFrames.count, 3)
        XCTAssertEqual(decodedFrames[0].0, .controlJSON)
        XCTAssertEqual(try JSONDecoder().decode(ControlMessage.self, from: decodedFrames[0].1), msg1)
        XCTAssertEqual(decodedFrames[1].0, .controlJSON)
        XCTAssertEqual(try JSONDecoder().decode(ControlMessage.self, from: decodedFrames[1].1), msg2)
        XCTAssertEqual(decodedFrames[2].0, .audioPacket)
        XCTAssertEqual(AudioPacket.decode(from: decodedFrames[2].1)?.sequence, 7)
    }

    func testAudioRingBufferPrefillWraparoundClampingAndUnderrun() {
        let ring = AudioRingBuffer(capacity: 1024, targetPrefillFrames: 480, maxBufferedFrames: 720)

        // Write 240 frames -> still prefilling (< 480)
        let half = [Int16](repeating: 16384, count: 240)
        let rms = half.withUnsafeBufferPointer { ring.writeInt16($0) }
        XCTAssertEqual(rms, 0.5, accuracy: 0.01)

        var out = [Float](repeating: 1.0, count: 120)
        XCTAssertFalse(ring.readFloat32(into: &out, count: 120))
        XCTAssertTrue(out.allSatisfy { $0 == 0.0 })

        // Write another 240 frames -> prefill satisfied (480)
        half.withUnsafeBufferPointer { _ = ring.writeInt16($0) }
        XCTAssertTrue(ring.readFloat32(into: &out, count: 120))
        XCTAssertEqual(out[0], 0.5, accuracy: 0.001)
        XCTAssertEqual(ring.bufferedFrames, 360)

        // Trigger wraparound & drift clamp (> maxBufferedFrames 720)
        let large = [Int16](repeating: 8192, count: 600)
        large.withUnsafeBufferPointer { _ = ring.writeInt16($0) }
        XCTAssertLessThanOrEqual(ring.bufferedFrames, 720)

        // Drain to trigger underrun
        let remaining = ring.bufferedFrames
        var drain = [Float](repeating: 0, count: remaining)
        XCTAssertTrue(ring.readFloat32(into: &drain, count: remaining))
        XCTAssertFalse(ring.readFloat32(into: &out, count: 64))
        XCTAssertEqual(ring.underrunCount, 1)
    }

    func testAudioRingBufferPrefillWaitsForRequestedReadCount() {
        let ring = AudioRingBuffer(capacity: 2048, targetPrefillFrames: 480, maxBufferedFrames: 1920)
        let packet = [Int16](repeating: 16384, count: 480)
        packet.withUnsafeBufferPointer { _ = ring.writeInt16($0) }

        var out = [Float](repeating: 1.0, count: 512)
        // Must stay in prefill instead of triggering an immediate underrun wipe
        XCTAssertFalse(ring.readFloat32(into: &out, count: 512))
        XCTAssertEqual(ring.underrunCount, 0)
        XCTAssertEqual(ring.bufferedFrames, 480)
        XCTAssertTrue(out.allSatisfy { $0 == 0.0 })

        packet.withUnsafeBufferPointer { _ = ring.writeInt16($0) }
        XCTAssertTrue(ring.readFloat32(into: &out, count: 512))
        XCTAssertEqual(ring.underrunCount, 0)
        XCTAssertEqual(ring.bufferedFrames, 448)
        XCTAssertEqual(out[0], 0.5, accuracy: 0.001)
        XCTAssertEqual(out[511], 0.5, accuracy: 0.001)
    }

    func testAudioRingBufferPartialUnderrunPreservesAvailableSamples() {
        let ring = AudioRingBuffer(capacity: 2048, targetPrefillFrames: 512, maxBufferedFrames: 1920)
        let first = [Int16](repeating: 16384, count: 712)
        first.withUnsafeBufferPointer { _ = ring.writeInt16($0) }

        var out = [Float](repeating: 0.0, count: 512)
        XCTAssertTrue(ring.readFloat32(into: &out, count: 512))
        XCTAssertEqual(ring.bufferedFrames, 200)

        // Read 512 when only 200 remain: returns false + increments underrunCount,
        // preserves first 168 samples, fades out last 32, and zero-pads the rest.
        XCTAssertFalse(ring.readFloat32(into: &out, count: 512))
        XCTAssertEqual(ring.underrunCount, 1)
        XCTAssertEqual(ring.bufferedFrames, 0)
        XCTAssertEqual(out[0], 0.5, accuracy: 0.001)
        XCTAssertEqual(out[167], 0.5, accuracy: 0.001)
        XCTAssertGreaterThan(out[168], out[199])
        XCTAssertEqual(out[199], 0.0, accuracy: 0.0001)
        XCTAssertTrue(out[200..<512].allSatisfy { $0 == 0.0 })
    }

    func testAudioRingBufferUSBStreamingBurstStability() {
        let ring = AudioRingBuffer(capacity: AudioRingBuffer.defaultCapacity, targetPrefillFrames: 2400, maxBufferedFrames: 6400)
        let packet = [Int16](repeating: 8192, count: 480)
        var out = [Float](repeating: 0.0, count: 512)

        // Simulate 5 seconds at 48 kHz: iPhone tap bursts (4 x 480 = 1920 frames every 40ms)
        // vs CoreAudio 512-frame reads (~10.67ms).
        var readAcc = 0
        var startedReading = false
        for ms in 0..<5000 {
            if ms % 40 == 0 {
                for _ in 0..<4 {
                    packet.withUnsafeBufferPointer { _ = ring.writeInt16($0) }
                }
            }
            readAcc += 48
            while readAcc >= 512 {
                readAcc -= 512
                let ok = ring.readFloat32(into: &out, count: 512)
                if ok {
                    startedReading = true
                    XCTAssertEqual(out[0], 0.25, accuracy: 0.001)
                    XCTAssertEqual(out[511], 0.25, accuracy: 0.001)
                } else {
                    XCTAssertFalse(startedReading, "Unexpected underrun once stream started at ms=\(ms)")
                }
            }
        }
        XCTAssertTrue(startedReading)
        XCTAssertEqual(ring.underrunCount, 0)
    }
}
