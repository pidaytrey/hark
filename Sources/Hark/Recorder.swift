import AVFoundation
import CoreAudio
import Foundation

/// Records the microphone straight to a 16 kHz mono WAV on disk, a chunk at a time.
/// If the app or the Mac dies mid-recording, everything up to the last chunk is still in the file.
final class Recorder {
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var handle: FileHandle?
    private var bytes = 0
    private var lastSync = Date()
    private let lock = NSLock()
    private var observer: NSObjectProtocol?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!

    private(set) var url: URL?
    var onLevel: ((Float) -> Void)?
    var isRecording: Bool { handle != nil }
    var duration: Double { lock.lock(); defer { lock.unlock() }; return Double(bytes) / 32000 }

    enum RecorderError: LocalizedError {
        case noInput, cannotCreateFile
        var errorDescription: String? {
            switch self {
            case .noInput: return "No microphone available"
            case .cannotCreateFile: return "Could not create the audio file"
            }
        }
    }

    func start(url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: Recorder.header(dataBytes: 0)),
              let handle = try? FileHandle(forWritingTo: url) else { throw RecorderError.cannotCreateFile }
        handle.seekToEndOfFile()
        self.handle = handle
        self.url = url
        bytes = 0
        do {
            try startEngine()
        } catch {
            try? handle.close()
            self.handle = nil
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private func startEngine() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        // Point the engine at the chosen mic before asking for its format.
        if let device = AudioDevices.preferred(), let unit = input.audioUnit {
            var id = device.id
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            Log.write("recorder: using \(device.name)\(status == noErr ? "" : " FAILED (\(status)), falling back to the system default")")
        } else {
            Log.write("recorder: using the system default microphone")
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              let converter = AVAudioConverter(from: format, to: outFormat) else { throw RecorderError.noInput }
        self.converter = converter
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.consume(buffer, converter: converter)
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
        // The mic was unplugged, AirPods connected, etc. Rebuild the engine and keep appending.
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in self?.restartAfterDeviceChange() }
    }

    private func teardownEngine() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        converter = nil
    }

    private func restartAfterDeviceChange() {
        guard isRecording else { return }
        Log.write("recorder: audio device changed, restarting input")
        teardownEngine()
        for attempt in 0..<5 {
            do { try startEngine(); return } catch {
                Log.write("recorder: restart attempt \(attempt) failed: \(error.localizedDescription)")
                Thread.sleep(forTimeInterval: 0.3)
            }
        }
    }

    private func consume(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        let ratio = outFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0, let samples = out.int16ChannelData?[0] else { return }
        let count = Int(out.frameLength)
        let data = Data(bytes: samples, count: count * 2)

        var sum: Float = 0
        for i in 0..<count { let s = Float(samples[i]) / 32768; sum += s * s }
        let rms = (sum / Float(count)).squareRoot()

        lock.lock()
        if let handle {
            handle.write(data)
            bytes += data.count
            if Date().timeIntervalSince(lastSync) > 2 {
                try? handle.synchronize()
                lastSync = Date()
            }
        }
        lock.unlock()
        onLevel?(min(1, rms * 6))
    }

    /// Stops recording, finalizes the file, and returns the length in seconds.
    @discardableResult
    func stop() -> Double {
        teardownEngine()
        lock.lock()
        let total = bytes
        if let handle {
            try? handle.synchronize()
            try? handle.close()
        }
        handle = nil
        lock.unlock()
        if let url { Recorder.repairHeader(url) }
        return Double(total) / 32000
    }

    // MARK: WAV header

    static func header(dataBytes: Int) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append("RIFF".data(using: .ascii)!); append(UInt32(clamping: dataBytes + 36))
        data.append("WAVE".data(using: .ascii)!)
        data.append("fmt ".data(using: .ascii)!); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(16000)); append(UInt32(32000)); append(UInt16(2)); append(UInt16(16))
        data.append("data".data(using: .ascii)!); append(UInt32(clamping: dataBytes))
        return data
    }

    /// Length in seconds of a 16 kHz mono 16-bit WAV, from its size.
    static func duration(of url: URL) -> Double {
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int) ?? 0
        return Double(max(0, size - 44)) / 32000
    }

    /// Rewrites the header sizes from the real file size. Also used to rescue files left by a crash.
    /// Returns the audio length in seconds.
    @discardableResult
    static func repairHeader(_ url: URL) -> Double {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int, size >= 44,
              let handle = try? FileHandle(forUpdating: url) else { return 0 }
        let dataBytes = (size - 44) & ~1
        handle.seek(toFileOffset: 0)
        handle.write(header(dataBytes: dataBytes))
        try? handle.close()
        return Double(dataBytes) / 32000
    }
}
