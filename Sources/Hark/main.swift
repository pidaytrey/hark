import AppKit

// Command-line helpers, used for testing the pipeline without the UI:
//   Hark --transcribe <audio-or-video-file>
//   Hark --clean "<text>"
let arguments = CommandLine.arguments
if let index = arguments.firstIndex(of: "--transcribe"), index + 1 < arguments.count {
    let input = URL(fileURLWithPath: arguments[index + 1])
    let wav = FileManager.default.temporaryDirectory.appendingPathComponent("hark-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: wav) }
    do {
        try Transcriber.convert(input, to: wav)
        let duration = Recorder.duration(of: wav)
        let started = Date()
        let raw = try Transcriber.shared.run(wav: wav, duration: duration)
        print(TextProcessor.process(raw))
        FileHandle.standardError.write(String(format: "(%.1fs of audio in %.1fs)\n", duration, Date().timeIntervalSince(started)).data(using: .utf8)!)
        Transcriber.shared.stopServer()
        exit(0)
    } catch {
        FileHandle.standardError.write("error: \(error.localizedDescription)\n".data(using: .utf8)!)
        Transcriber.shared.stopServer()
        exit(1)
    }
}
if let index = arguments.firstIndex(of: "--clean"), index + 1 < arguments.count {
    print(TextProcessor.process(arguments[index + 1]))
    exit(0)
}

if arguments.contains("--preview-history") {
    // Shows only the history window, for checking its layout. No hotkeys, no recording.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    HistoryPanel.previewMode = true
    DispatchQueue.main.async { HistoryPanel.shared.show() }
    app.run()
}

// Only one copy may run: two would both react to the hotkey.
if let bundleID = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).count > 1 {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
