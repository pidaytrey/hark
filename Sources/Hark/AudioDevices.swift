import CoreAudio
import Foundation

/// Microphone selection. Recording from a Bluetooth headset's own mic forces macOS to drop the
/// headset into its low-quality "call" mode, so by default Hark records from another mic instead.
enum AudioDevices {
    struct Device: Identifiable, Equatable {
        let id: AudioDeviceID
        let uid: String
        let name: String
        let transport: UInt32
        var isBluetooth: Bool { transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE }
        var isBuiltIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return "" }
        return value.takeRetainedValue() as String
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var addr = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr && size > 0
    }

    /// Every device that can record.
    static func inputs() -> [Device] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter(hasInput).map { id in
            var transport: UInt32 = 0
            var transportAddr = address(kAudioDevicePropertyTransportType)
            var transportSize = UInt32(MemoryLayout<UInt32>.size)
            AudioObjectGetPropertyData(id, &transportAddr, 0, nil, &transportSize, &transport)
            return Device(id: id, uid: string(id, kAudioDevicePropertyDeviceUID),
                          name: string(id, kAudioObjectPropertyName), transport: transport)
        }
    }

    static func defaultInput() -> AudioDeviceID? {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    /// The device to record from for the current setting, or nil to use the system default.
    ///   "auto"   – system default, unless that is a Bluetooth mic; then the built-in mic.
    ///   "system" – always the system default.
    ///   a UID    – that device when connected, otherwise as "auto".
    static func preferred() -> Device? {
        let choice = Settings.shared.microphone
        if choice == "system" { return nil }
        let all = inputs()
        if choice != "auto", let chosen = all.first(where: { $0.uid == choice }) { return chosen }
        guard let current = all.first(where: { $0.id == defaultInput() }), current.isBluetooth else { return nil }
        return all.first(where: \.isBuiltIn) ?? all.first(where: { !$0.isBluetooth && !$0.name.contains("iPhone") })
    }
}
