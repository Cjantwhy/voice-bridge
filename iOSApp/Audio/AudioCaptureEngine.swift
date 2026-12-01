import AVFoundation
import Foundation
import os
import VoiceBridgeShared

final class AudioCaptureEngine: @unchecked Sendable {
    var onAudioPacket: (@Sendable (_ packet: AudioPacket, _ rmsLevel: Float) -> Void)?
    var onPermissionDenied: (@Sendable () -> Void)?
    var onError: (@Sendable (String) -> Void)?

    private var engine: AVAudioEngine?
    private let stateLock = NSLock()
    private var isRunning = false
    private var isNoiseSuppressionEnabled = true
    private var isMuted = false
    private var sequenceNumber: UInt32 = 0
    private var pendingSamples: [Int16] = []
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?

    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: ProtocolConstants.sampleRate,
        channels: ProtocolConstants.channelCount,
        interleaved: true
    )!

    init() {
        pendingSamples.reserveCapacity(ProtocolConstants.framesPerPacket * 4)
        registerSessionNotifications()
    }

    deinit {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
        stop()
    }

    func setMuted(_ muted: Bool) {
        stateLock.lock()
        isMuted = muted
        stateLock.unlock()
    }

    func setNoiseSuppression(_ enabled: Bool) {
        stateLock.lock()
        let changed = isNoiseSuppressionEnabled != enabled
        let wasRunning = isRunning
        isNoiseSuppressionEnabled = enabled
        stateLock.unlock()

        if changed && wasRunning {
            stop()
            start(noiseSuppression: enabled)
        }
    }

    func start(noiseSuppression: Bool) {
        stateLock.lock()
        isNoiseSuppressionEnabled = noiseSuppression
        if isRunning {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            guard let self else { return }
            if !granted {
                self.onPermissionDenied?()
                return
            }
            self.configureAndStartEngine()
        }
    }

    func stop() {
        stateLock.lock()
        let currentEngine = engine
        engine = nil
        isRunning = false
        pendingSamples.removeAll(keepingCapacity: true)
        stateLock.unlock()

        if let currentEngine {
            currentEngine.inputNode.removeTap(onBus: 0)
            currentEngine.stop()
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func configureAndStartEngine() {
        stateLock.lock()
        let useVoiceProcessing = isNoiseSuppressionEnabled
        stateLock.unlock()

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: useVoiceProcessing ? .voiceChat : .measurement,
                options: [.mixWithOthers, .defaultToSpeaker]
            )
            try session.setPreferredSampleRate(ProtocolConstants.sampleRate)
            try session.setPreferredIOBufferDuration(0.01)
            try session.setActive(true)
        } catch {
            onError?("配置音频会话失败：\(error.localizedDescription)")
            return
        }

        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode
        try? inputNode.setVoiceProcessingEnabled(useVoiceProcessing)
        let hwFormat = inputNode.outputFormat(forBus: 0)

        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            onError?("无法读取 iPhone 麦克风硬件格式。")
            return
        }

        guard let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            onError?("无法创建音频格式转换器。")
            return
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            self?.processInputBuffer(buffer, converter: converter)
        }

        do {
            newEngine.prepare()
            try newEngine.start()
            stateLock.lock()
            engine = newEngine
            isRunning = true
            pendingSamples.removeAll(keepingCapacity: true)
            stateLock.unlock()
        } catch {
            inputNode.removeTap(onBus: 0)
            onError?("启动录音引擎失败：\(error.localizedDescription)")
        }
    }

    private func processInputBuffer(_ inputBuffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        let ratio = targetFormat.sampleRate / inputBuffer.format.sampleRate
        let maxOutFrames = AVAudioFrameCount((Double(inputBuffer.frameLength) * ratio).rounded(.up) + 32)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: maxOutFrames) else {
            return
        }

        final class InputBox: @unchecked Sendable {
            var consumed = false
            let buffer: AVAudioPCMBuffer
            init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        }
        let box = InputBox(inputBuffer)
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if box.consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            box.consumed = true
            outStatus.pointee = .haveData
            return box.buffer
        }

        guard status != .error, conversionError == nil, outputBuffer.frameLength > 0,
              let int16Data = outputBuffer.int16ChannelData?[0] else {
            return
        }

        let sampleCount = Int(outputBuffer.frameLength)
        let incoming = UnsafeBufferPointer(start: int16Data, count: sampleCount)

        var packetsToEmit: [(AudioPacket, Float)] = []

        stateLock.lock()
        let muted = isMuted
        pendingSamples.append(contentsOf: incoming)

        let chunkSize = ProtocolConstants.framesPerPacket
        while pendingSamples.count >= chunkSize {
            let chunk = Array(pendingSamples.prefix(chunkSize))
            pendingSamples.removeFirst(chunkSize)

            let seq = sequenceNumber
            sequenceNumber &+= 1

            let rms: Float
            let pcmData: Data
            if muted {
                rms = 0
                pcmData = Data(count: chunkSize * ProtocolConstants.bytesPerSample)
            } else {
                var sumSquares: Double = 0
                var data = Data(capacity: chunkSize * ProtocolConstants.bytesPerSample)
                for sample in chunk {
                    let f = AudioPacket.int16ToFloat32(sample)
                    sumSquares += Double(f * f)
                    var le = sample.littleEndian
                    withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
                }
                rms = Float(min(1.0, sqrt(sumSquares / Double(chunkSize))))
                pcmData = data
            }

            let packet = AudioPacket(
                sequence: seq,
                timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
                frameCount: UInt16(chunkSize),
                flags: muted ? AudioPacket.flagMuted : 0,
                pcmData: pcmData
            )
            packetsToEmit.append((packet, rms))
        }
        stateLock.unlock()

        for (packet, rms) in packetsToEmit {
            onAudioPacket?(packet, rms)
        }
    }

    private func registerSessionNotifications() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let self,
                  let userInfo = notification.userInfo,
                  let rawType = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
                return
            }

            switch type {
            case .began:
                self.stateLock.lock()
                let currentEngine = self.engine
                self.stateLock.unlock()
                currentEngine?.pause()
            case .ended:
                self.stateLock.lock()
                let shouldRestart = self.isRunning
                let noiseSup = self.isNoiseSuppressionEnabled
                self.stateLock.unlock()
                if shouldRestart {
                    self.stop()
                    self.start(noiseSuppression: noiseSup)
                }
            @unknown default:
                break
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let self,
                  let userInfo = notification.userInfo,
                  let rawReason = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else {
                return
            }

            if reason == .newDeviceAvailable || reason == .oldDeviceUnavailable {
                self.stateLock.lock()
                let shouldRestart = self.isRunning
                let noiseSup = self.isNoiseSuppressionEnabled
                self.stateLock.unlock()
                if shouldRestart {
                    self.stop()
                    self.start(noiseSuppression: noiseSup)
                }
            }
        }
    }
}
