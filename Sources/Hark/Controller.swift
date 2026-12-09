import AppKit
import AVFoundation

/// Owns the dictation state machine and the transcription queue.
final class Controller {
    static let shared = Controller()

    enum Mode { case idle, pending, hold, toggle }
    private(set) var mode: Mode = .idle { didSet { onModeChange?() } }
    var onModeChange: (() -> Void)?

    private let recorder = Recorder()
    private var currentID: String?
    private var keyDownAt = Date()
    private var holdTimer: Timer?
    private let work = DispatchQueue(label: "hark.transcribe")
    private let convertQueue = DispatchQueue(label: "hark.convert")
    private var queued = Set<String>()
    private var pasteWhenDone = Set<String>()

    var isRecording: Bool { mode != .idle }

    // MARK: hotkey events (main thread)

    func triggerDown() {
        Log.write("keys: dictation key down (mode \(mode))")
        switch mode {
        case .idle:
            guard begin() else { return }
            mode = .pending
            keyDownAt = Date()
            // Still held after the tap window: this is push-to-talk.
            holdTimer = Timer.scheduledTimer(withTimeInterval: Settings.shared.tapThreshold, repeats: false) { [weak self] _ in
                guard let self, self.mode == .pending else { return }
                self.mode = .hold
                HUD.shared.state.hint = "Release to finish"
            }
        case .toggle:
            finish()
        case .pending, .hold:
            break
        }
    }

    func triggerUp() {
        switch mode {
        case .pending:
            // Quick tap: keep recording hands-free until the next tap.
            holdTimer?.invalidate()
            mode = .toggle
            HUD.shared.state.hint = "Tap \(hotkeyName) to finish · esc to cancel"
        case .hold:
            finish()
        case .idle, .toggle:
            break
        }
    }

    /// Another key went down right after the trigger: the user meant a shortcut such as fn+arrow.
    func otherKeyDown() {
        guard mode == .pending || (mode == .hold && Date().timeIntervalSince(keyDownAt) < 1.0) else { return }
        discard()
    }

    func toggleFromMenu() {
        if mode == .idle {
            if begin() {
                mode = .toggle
                HUD.shared.state.hint = "Tap \(hotkeyName) to finish · esc to cancel"
            }
        } else {
            finish()
        }
    }

    var hotkeyName: String {
        switch Settings.shared.hotkey {
        case "rightOption": return "right ⌥"
        case "rightCommand": return "right ⌘"
        default: return "fn"
        }
    }

    // MARK: recording

    private func begin() -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            HUD.shared.flash("Allow the microphone, then try again", error: true)
            return false
        default:
            HUD.shared.flash("Microphone access is off. Open Hark settings to fix it", error: true)
            return false
        }
        let id = UUID().uuidString
        let front = NSWorkspace.shared.frontmostApplication
        let row = Transcript(id: id, created: Date(), source: "dictate",
                             appName: front?.localizedName ?? "", appBundle: front?.bundleIdentifier ?? "",
                             status: "recording", text: "", rawText: "", duration: 0,
                             audioFile: "\(id).wav", fileName: "", pinned: false, error: "")
        recorder.onLevel = { level in onMain { HUD.shared.state.push(level) } }
        do {
            try recorder.start(url: Paths.audio.appendingPathComponent(row.audioFile))
        } catch {
            Log.write("controller: could not start recording: \(error.localizedDescription)")
            HUD.shared.flash(error.localizedDescription, error: true)
            return false
        }
        Store.shared.insert(row)
        currentID = id
        if Settings.shared.sounds { Sounds.play(Settings.shared.startSound) }
        HUD.shared.showRecording(hint: "Hold to talk · tap to lock")
        return true
    }

    private func endRecording() -> (id: String, duration: Double)? {
        holdTimer?.invalidate()
        guard let id = currentID else { mode = .idle; return nil }
        let duration = recorder.stop()
        currentID = nil
        mode = .idle
        return (id, duration)
    }

    private func finish() {
        guard let (id, duration) = endRecording() else { return }
        if Settings.shared.sounds { Sounds.play(Settings.shared.stopSound) }
        guard duration >= 0.4 else {
            remove(id)
            HUD.shared.hide()
            return
        }
        Store.shared.setDuration(id, duration)
        Store.shared.setStatus(id, "queued")
        HUD.shared.showTranscribing()
        enqueue(id, paste: true)
    }

    /// Esc: stop without transcribing. The audio stays in history so it can still be transcribed.
    func cancel() {
        guard let (id, duration) = endRecording() else { return }
        guard duration >= 1.0 else { remove(id); HUD.shared.hide(); return }
        Store.shared.setDuration(id, duration)
        Store.shared.setStatus(id, "cancelled")
        HUD.shared.hide()
        HUD.shared.flash("Discarded")
    }

    private func discard() {
        guard let (id, _) = endRecording() else { return }
        remove(id)
        HUD.shared.hide()
    }

    private func remove(_ id: String) {
        if let url = Store.shared.get(id)?.audioURL { try? FileManager.default.removeItem(at: url) }
        Store.shared.delete(id)
    }

    // MARK: transcription queue

    func enqueue(_ id: String, paste: Bool) {
        onMain {
            guard !self.queued.contains(id) else { return }
            self.queued.insert(id)
            if paste { self.pasteWhenDone.insert(id) }
            self.work.async { self.process(id) }
        }
    }

    private func process(_ id: String) {
        defer { onMain { self.queued.remove(id) } }
        guard let row = Store.shared.get(id) else { return }
        let live = DispatchQueue.main.sync { self.pasteWhenDone.remove(id) != nil }
        guard let wav = row.audioURL, row.hasAudio else {
            Store.shared.setStatus(id, "failed", error: "The audio file is missing")
            if live { onMain { HUD.shared.flash("Audio file missing", error: true) } }
            return
        }
        Store.shared.setStatus(id, "transcribing")
        do {
            let raw = try Transcriber.shared.run(wav: wav, duration: row.duration)
            let text = TextProcessor.process(raw)
            guard !text.isEmpty else {
                Store.shared.setStatus(id, "empty")
                if live { onMain { HUD.shared.flash("No speech detected") } }
                return
            }
            // The text is safely on disk before anything else happens to it.
            Store.shared.setResult(id, text: text, raw: TextProcessor.stripArtifacts(raw))
            if row.source == "file" || Settings.shared.audioRetentionHours == 0 {
                try? FileManager.default.removeItem(at: wav)
                Store.shared.clearAudio(id)
            }
            onMain {
                if live {
                    if Settings.shared.autoPaste, Paster.paste(text, restore: Settings.shared.restoreClipboard) {
                        HUD.shared.hide()
                    } else {
                        Paster.copy(text)
                        HUD.shared.flash("Copied · press ⌘V to paste")
                    }
                } else if row.source == "file" {
                    HUD.shared.flash("Transcribed \(row.fileName) · ⌃V to open")
                }
            }
        } catch {
            Log.write("controller: transcription failed for \(id): \(error.localizedDescription)")
            Store.shared.setStatus(id, "failed", error: error.localizedDescription)
            onMain { HUD.shared.flash("Transcription failed · audio kept, retry from history", error: true) }
        }
    }

    func retry(_ id: String) {
        guard let row = Store.shared.get(id), row.hasAudio else { return }
        Store.shared.setStatus(id, "queued")
        enqueue(id, paste: false)
    }

    // MARK: files

    func importFiles(_ urls: [URL]) {
        for url in urls {
            let id = UUID().uuidString
            Store.shared.insert(Transcript(
                id: id, created: Date(), source: "file", appName: "", appBundle: "", status: "queued",
                text: "", rawText: "", duration: 0, audioFile: "\(id).wav",
                fileName: url.lastPathComponent, pinned: false, error: ""))
            convertQueue.async {
                let temp = Paths.audio.appendingPathComponent("\(id).tmp.wav")
                let final = Paths.audio.appendingPathComponent("\(id).wav")
                do {
                    try Transcriber.convert(url, to: temp)
                    try FileManager.default.moveItem(at: temp, to: final)
                    Store.shared.setDuration(id, Recorder.duration(of: final))
                    self.enqueue(id, paste: false)
                } catch {
                    Store.shared.setStatus(id, "failed", error: error.localizedDescription)
                    onMain { HUD.shared.flash("Could not read \(url.lastPathComponent)", error: true) }
                }
            }
        }
        if !urls.isEmpty { HUD.shared.flash(urls.count == 1 ? "Transcribing \(urls[0].lastPathComponent)…" : "Transcribing \(urls.count) files…") }
    }

    // MARK: safety nets

    /// Picks up anything a crash, force-quit or power cut left unfinished.
    func recover() {
        let fm = FileManager.default
        var known = Set<String>()
        for row in Store.shared.withAudio() { known.insert(row.audioFile) }

        for row in Store.shared.withStatus(["recording", "queued", "transcribing"]) {
            guard let wav = row.audioURL, row.hasAudio else {
                Store.shared.setStatus(row.id, "failed", error: row.source == "file"
                    ? "Interrupted before the file was read. Add the file again." : "The audio file is missing")
                continue
            }
            let duration = row.source == "file" ? Recorder.duration(of: wav) : Recorder.repairHeader(wav)
            if duration < 0.4 { remove(row.id); continue }
            Log.write("recover: resuming \(row.id) (\(row.status), \(Int(duration))s)")
            Store.shared.setDuration(row.id, duration)
            Store.shared.setStatus(row.id, "queued")
            enqueue(row.id, paste: false)
        }

        // Audio on disk that the database has never heard of.
        for name in (try? fm.contentsOfDirectory(atPath: Paths.audio.path)) ?? [] {
            let url = Paths.audio.appendingPathComponent(name)
            if name.hasSuffix(".tmp.wav") { try? fm.removeItem(at: url); continue }
            guard name.hasSuffix(".wav"), !known.contains(name) else { continue }
            let duration = Recorder.repairHeader(url)
            if duration < 0.4 { try? fm.removeItem(at: url); continue }
            let id = String(name.dropLast(4))
            let created = (try? fm.attributesOfItem(atPath: url.path)[.creationDate] as? Date) ?? Date()
            Log.write("recover: adopting orphaned audio \(name)")
            Store.shared.insert(Transcript(
                id: id, created: created, source: "dictate", appName: "", appBundle: "", status: "queued",
                text: "", rawText: "", duration: duration, audioFile: name, fileName: "", pinned: false, error: ""))
            enqueue(id, paste: false)
        }
    }

    /// Deletes audio once its text is safe and the grace period is over. Text is never deleted here.
    func sweep() {
        DispatchQueue.global(qos: .utility).async {
            let hour = 3600.0
            let retention = Double(Settings.shared.audioRetentionHours) * hour
            for row in Store.shared.withAudio() {
                let age = Date().timeIntervalSince(row.created)
                let expired: Bool
                switch row.status {
                case "done": expired = age > retention
                case "cancelled": expired = age > max(retention, 24 * hour)
                case "failed", "empty": expired = age > 30 * 24 * hour
                default: expired = false
                }
                guard expired else { continue }
                if let url = row.audioURL { try? FileManager.default.removeItem(at: url) }
                Store.shared.clearAudio(row.id)
            }
            Store.shared.backupIfNeeded()
        }
    }

    static func audioBytes() -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Paths.audio.path)) ?? []
        return names.reduce(0) { total, name in
            let path = Paths.audio.appendingPathComponent(name).path
            return total + (((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? Int) ?? 0)
        }
    }
}
