import Foundation

public enum ProtocolConstants {
    public static let bonjourServiceType = "_voicebridge._tcp"
    public static let usbPort: UInt16 = 23456
    public static let sampleRate: Double = 48_000
    public static let channelCount: UInt32 = 1
    public static let framesPerPacket: Int = 480
    public static let bytesPerSample: Int = 2
    public static let bytesPerPacketPayload: Int = framesPerPacket * bytesPerSample

    public static let micDeviceUID = "com.voicebridge.device.mic"
    public static let sinkDeviceUID = "com.voicebridge.device.sink"
    public static let driverBundleName = "VoiceBridgeDriver.driver"
    public static let driverInstallPath = "/Library/Audio/Plug-Ins/HAL/VoiceBridgeDriver.driver"
}
