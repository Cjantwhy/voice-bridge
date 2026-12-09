import CoreAudio
import Foundation
import VoiceBridgeShared

final class CoreAudioSinkWriter: @unchecked Sendable {
    private let ringBuffer = AudioRingBuffer(
        capacity: AudioRingBuffer.defaultCapacity,
        targetPrefillFrames: 2400,
        maxBufferedFrames: 6400
    )

    private var sinkDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var isRunning = false
    private let stateLock = NSLock()

    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?
    var onDriverAvailabilityChanged: (@Sendable (Bool) -> Void)?

    init() {
        installDeviceListListener()
    }

    deinit {
        stop()
        removeDeviceListListener()
    }

    var isDriverInstalled: Bool {
        findDevice(uid: ProtocolConstants.micDeviceUID) != nil &&
        findDevice(uid: ProtocolConstants.sinkDeviceUID) != nil
    }

    var isMicActive: Bool {
        guard let micID = findDevice(uid: ProtocolConstants.micDeviceUID) else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunning,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(micID, &address, 0, nil, &size, &running)
        return status == noErr && running != 0
    }

    func findDevice(uid: String) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var qualifier: CFString = uid as CFString
        let qualifierSize = UInt32(MemoryLayout<CFString>.size)

        let status = withUnsafePointer(to: &qualifier) { qPtr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                qualifierSize,
                qPtr,
                &size,
                &deviceID
            )
        }
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            return nil
        }
        return deviceID
    }

    func configureLatency(for transport: TransportKind) {
        switch transport {
        case .usb:
            ringBuffer.configureLatency(targetPrefillFrames: 2400, maxBufferedFrames: 6400)
        case .wifi:
            ringBuffer.configureLatency(targetPrefillFrames: 3360, maxBufferedFrames: 8160)
        }
    }

    func resetBuffer() {
        ringBuffer.reset()
    }

    @discardableResult
    func pushAudioPacket(_ packet: AudioPacket, isMuted: Bool) -> Float {
        if isMuted || packet.isMuted {
            let zeroCount = Int(packet.frameCount)
            if zeroCount > 0 {
                let zeros = [Int16](repeating: 0, count: zeroCount)
                zeros.withUnsafeBufferPointer { _ = ringBuffer.writeInt16($0) }
            }
            return 0
        }
        return ringBuffer.writeInt16Data(packet.pcmData)
    }

    @discardableResult
    func start() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }

        if isRunning {
            return true
        }

        guard let sinkID = findDevice(uid: ProtocolConstants.sinkDeviceUID) else {
            return false
        }

        ringBuffer.reset()

        var procID: AudioDeviceIOProcID?
        let clientData = Unmanaged.passUnretained(ringBuffer).toOpaque()
        let createStatus = AudioDeviceCreateIOProcID(
            sinkID,
            sinkIOProc,
            clientData,
            &procID
        )
        guard createStatus == noErr, let validProcID = procID else {
            return false
        }

        let startStatus = AudioDeviceStart(sinkID, validProcID)
        if startStatus != noErr {
            AudioDeviceDestroyIOProcID(sinkID, validProcID)
            return false
        }

        sinkDeviceID = sinkID
        ioProcID = validProcID
        isRunning = true
        return true
    }

    func stop() {
        stateLock.lock()
        defer { stateLock.unlock() }

        guard isRunning else { return }
        if sinkDeviceID != kAudioObjectUnknown, let procID = ioProcID {
            AudioDeviceStop(sinkDeviceID, procID)
            AudioDeviceDestroyIOProcID(sinkDeviceID, procID)
        }
        sinkDeviceID = kAudioObjectUnknown
        ioProcID = nil
        isRunning = false
        ringBuffer.reset()
    }

    private func installDeviceListListener() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let installed = self.isDriverInstalled
            if !installed {
                self.stop()
            }
            self.onDriverAvailabilityChanged?(installed)
        }
        deviceListenerBlock = block
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.global(qos: .utility),
            block
        )
    }

    private func removeDeviceListListener() {
        guard let block = deviceListenerBlock else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.global(qos: .utility),
            block
        )
        deviceListenerBlock = nil
    }
}

private func sinkIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let clientData = inClientData else { return noErr }
    let ring = Unmanaged<AudioRingBuffer>.fromOpaque(clientData).takeUnretainedValue()

    let bufferList = UnsafeMutableAudioBufferListPointer(outOutputData)
    for index in 0..<bufferList.count {
        let audioBuffer = bufferList[index]
        guard let mData = audioBuffer.mData else { continue }
        let floatCount = Int(audioBuffer.mDataByteSize) / MemoryLayout<Float>.size
        let ptr = mData.assumingMemoryBound(to: Float.self)
        if index == 0 {
            ring.readFloat32(into: ptr, count: floatCount)
        } else {
            ptr.initialize(repeating: 0, count: floatCount)
        }
    }
    return noErr
}
