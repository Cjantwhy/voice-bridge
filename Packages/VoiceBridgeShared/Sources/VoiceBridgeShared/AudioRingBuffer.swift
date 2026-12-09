import Foundation
import os

public final class AudioRingBuffer: @unchecked Sendable {
    public static let defaultCapacity = 16_384

    private let capacity: Int
    private var storage: [Float]
    private var writeIndex: Int = 0
    private var readIndex: Int = 0
    private var count: Int = 0
    private var isPrefilling: Bool = true
    private var lock = os_unfair_lock()

    private var _targetPrefillFrames: Int
    private var _maxBufferedFrames: Int
    private var _underrunCount: UInt64 = 0

    public init(
        capacity: Int = AudioRingBuffer.defaultCapacity,
        targetPrefillFrames: Int = 1440,
        maxBufferedFrames: Int = 4800
    ) {
        precondition(capacity > 0)
        self.capacity = capacity
        self.storage = [Float](repeating: 0, count: capacity)
        self._targetPrefillFrames = min(max(0, targetPrefillFrames), capacity)
        self._maxBufferedFrames = min(max(targetPrefillFrames, maxBufferedFrames), capacity)
    }

    public var bufferedFrames: Int {
        os_unfair_lock_lock(&lock)
        let current = count
        os_unfair_lock_unlock(&lock)
        return current
    }

    public var underrunCount: UInt64 {
        os_unfair_lock_lock(&lock)
        let current = _underrunCount
        os_unfair_lock_unlock(&lock)
        return current
    }

    public func configureLatency(targetPrefillFrames: Int, maxBufferedFrames: Int) {
        os_unfair_lock_lock(&lock)
        _targetPrefillFrames = min(max(0, targetPrefillFrames), capacity)
        _maxBufferedFrames = min(max(_targetPrefillFrames, maxBufferedFrames), capacity)
        os_unfair_lock_unlock(&lock)
    }

    public func reset() {
        os_unfair_lock_lock(&lock)
        writeIndex = 0
        readIndex = 0
        count = 0
        isPrefilling = true
        os_unfair_lock_unlock(&lock)
    }

    @discardableResult
    public func writeInt16(_ samples: UnsafeBufferPointer<Int16>) -> Float {
        guard !samples.isEmpty else { return 0 }

        var sumSquares: Double = 0
        os_unfair_lock_lock(&lock)

        for i in 0..<samples.count {
            let value = AudioPacket.int16ToFloat32(Int16(littleEndian: samples[i]))
            sumSquares += Double(value * value)

            if count == capacity {
                readIndex = (readIndex + 1) % capacity
                count -= 1
            }

            storage[writeIndex] = value
            writeIndex = (writeIndex + 1) % capacity
            count += 1
        }

        if count > _maxBufferedFrames {
            let trimTo = max(_targetPrefillFrames, _maxBufferedFrames / 2)
            let dropCount = count - trimTo
            readIndex = (readIndex + dropCount) % capacity
            count -= dropCount
        }

        if isPrefilling && count >= _targetPrefillFrames {
            // Keep isPrefilling gate enforced in readFloat32 against max(_targetPrefillFrames, requestedCount)
        }

        os_unfair_lock_unlock(&lock)

        let rms = sqrt(sumSquares / Double(samples.count))
        return Float(min(1.0, max(0.0, rms)))
    }

    @discardableResult
    public func writeInt16Data(_ pcmData: Data) -> Float {
        let sampleCount = pcmData.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return 0 }
        return pcmData.withUnsafeBytes { rawBuffer in
            let bound = rawBuffer.bindMemory(to: Int16.self)
            let slice = UnsafeBufferPointer(start: bound.baseAddress, count: sampleCount)
            return writeInt16(slice)
        }
    }

    @discardableResult
    public func readFloat32(into dest: UnsafeMutablePointer<Float>, count requestedCount: Int) -> Bool {
        guard requestedCount > 0 else { return true }

        os_unfair_lock_lock(&lock)

        let requiredPrefill = min(max(_targetPrefillFrames, requestedCount), capacity)
        if isPrefilling {
            if count >= requiredPrefill {
                isPrefilling = false
            } else {
                os_unfair_lock_unlock(&lock)
                for i in 0..<requestedCount {
                    dest[i] = 0
                }
                return false
            }
        }

        guard count >= requestedCount else {
            _underrunCount += 1
            let available = count
            for i in 0..<available {
                dest[i] = storage[readIndex]
                readIndex = (readIndex + 1) % capacity
            }
            if available > 0 {
                let fadeCount = min(available, 32)
                let fadeStart = available - fadeCount
                for k in 0..<fadeCount {
                    dest[fadeStart + k] *= Float(fadeCount - 1 - k) / Float(fadeCount)
                }
            }
            for i in available..<requestedCount {
                dest[i] = 0
            }
            readIndex = writeIndex
            count = 0
            isPrefilling = _targetPrefillFrames > 0
            os_unfair_lock_unlock(&lock)
            return false
        }

        for i in 0..<requestedCount {
            dest[i] = storage[readIndex]
            readIndex = (readIndex + 1) % capacity
        }
        count -= requestedCount

        os_unfair_lock_unlock(&lock)
        return true
    }
}
