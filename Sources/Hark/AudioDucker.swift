import AudioToolbox
import CoreAudio
import Foundation

/// Turns the Mac's output volume down while recording and puts it back afterwards.
/// The original volume is saved to disk first, so a crash mid-recording can't leave it stuck low.
enum AudioDucker {
    private static let savedKey = "duckedVolume"          // [deviceID, original, lowered]
    private static var pending: DispatchWorkItem?

    static func lower(after delay: Double) {
        guard Settings.shared.lowerAudio else { return }
        pending?.cancel()
        let work = DispatchWorkItem {
            pending = nil
            guard UserDefaults.standard.array(forKey: savedKey) == nil,
                  let device = defaultOutput(), !isMuted(device), let original = volume(device), original > 0.01 else { return }
            let target = Float(Double(original) * Settings.shared.lowerAudioLevel)
            // Save before changing anything, then record what the device actually settled on
            // (Bluetooth headphones round volume to steps).
            UserDefaults.standard.set([Double(device), Double(original), Double(target)], forKey: savedKey)
            setVolume(device, target)
            let lowered = volume(device) ?? target
            UserDefaults.standard.set([Double(device), Double(original), Double(lowered)], forKey: savedKey)
            Log.write("audio: lowered output volume \(String(format: "%.2f", original)) → \(String(format: "%.2f", lowered))")
        }
        pending = work
        // Wait for the start sound to finish so it plays at full volume.
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    static func restore() {
        pending?.cancel()
        pending = nil
        guard let saved = UserDefaults.standard.array(forKey: savedKey) as? [Double], saved.count == 3 else { return }
        UserDefaults.standard.removeObject(forKey: savedKey)
        let device = AudioObjectID(saved[0]), original = Float(saved[1]), lowered = Float(saved[2])
        // If the volume was changed by hand while recording, leave the new setting alone.
        guard let now = volume(device), abs(now - lowered) < 0.03 else {
            Log.write("audio: volume was changed during recording; not restoring")
            return
        }
        setVolume(device, original)
    }

    static func restoreAfterCrash() {
        if UserDefaults.standard.array(forKey: savedKey) != nil {
            Log.write("audio: restoring volume left lowered by an earlier session")
            restore()
        }
    }

    // MARK: Core Audio

    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func defaultOutput() -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal)
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    private static func volume(_ device: AudioObjectID) -> Float? {
        var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
        guard AudioObjectHasProperty(device, &addr) else { return nil }
        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func setVolume(_ device: AudioObjectID, _ value: Float) {
        var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
        var v = Float32(max(0, min(1, value)))
        let status = AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
        if status != noErr { Log.write("audio: could not set volume (status \(status))") }
    }

    private static func isMuted(_ device: AudioObjectID) -> Bool {
        var addr = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        guard AudioObjectHasProperty(device, &addr) else { return false }
        var muted = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &muted) == noErr && muted != 0
    }
}
