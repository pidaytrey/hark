import AppKit
import AVFoundation
import ServiceManagement
import SwiftUI

/// Live view of the things Hark needs from macOS.
final class Health: ObservableObject {
    static let shared = Health()
    @Published var microphone = false
    @Published var accessibility = false
    @Published var model = false
    @Published var engine = false
    @Published var fnKeyFree = true
    @Published var wisprRunning = false
    @Published var ollamaModels: [String] = []
    @Published var audioBytes = 0
    @Published var transcriptCount = 0
    @Published var totalWords = 0

    var allGood: Bool { microphone && accessibility && model && engine }

    /// Assigns only when the value changed, so an unchanged check doesn't redraw Settings.
    private func update<T: Equatable>(_ path: ReferenceWritableKeyPath<Health, T>, _ value: T) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    /// Cheap permission and setup checks. Safe to run every few seconds while Settings is open.
    func refresh() {
        update(\.microphone, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        update(\.accessibility, AXIsProcessTrusted())
        update(\.model, Transcriber.shared.modelExists)
        update(\.engine, Transcriber.binary("whisper-cli") != nil)
        // 0 means the Globe/fn key is set to "Do Nothing" in Keyboard settings.
        let usage = UserDefaults(suiteName: "com.apple.HIToolbox")?.object(forKey: "AppleFnUsageType") as? Int
        update(\.fnKeyFree, usage == 0)
        update(\.wisprRunning, NSWorkspace.shared.runningApplications.contains { ($0.localizedName ?? "").contains("Wispr") })
    }

    /// Storage totals and Ollama models. Reads the whole history, so only when Settings opens.
    func refreshStats() {
        DispatchQueue.global(qos: .utility).async {
            let models = Ollama.models()
            let bytes = Controller.audioBytes()
            let done = Store.shared.list(limit: 1_000_000).filter { $0.status == "done" }
            let words = done.reduce(0) { $0 + wordCount($1.text) }
            DispatchQueue.main.async {
                self.update(\.ollamaModels, models)
                self.update(\.audioBytes, bytes)
                self.update(\.transcriptCount, done.count)
                self.update(\.totalWords, words)
            }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var settings = Settings.shared
    @ObservedObject var health = Health.shared
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @AppStorage("settingsTab") private var tab = "setup"
    @State private var microphones: [AudioDevices.Device] = []
    private let timer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        TabView(selection: $tab) {
            setup.tabItem { Label("Setup", systemImage: "checklist") }.tag("setup")
            general.tabItem { Label("General", systemImage: "gearshape") }.tag("general")
            textTab.tabItem { Label("Text", systemImage: "text.badge.checkmark") }.tag("text")
            words.tabItem { Label("Words", systemImage: "character.book.closed") }.tag("words")
            storage.tabItem { Label("Storage", systemImage: "internaldrive") }.tag("storage")
        }
        .frame(width: 600, height: 500)
        .onAppear {
            health.refresh()
            health.refreshStats()
            microphones = AudioDevices.inputs()
        }
        .onReceive(timer) { _ in health.refresh() }
    }

    private func check(_ ok: Bool, _ title: String, _ detail: String, button: String? = nil, action: (() -> Void)? = nil) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundColor(ok ? .green : .orange).font(.system(size: 16))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.callout).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if !ok, let button, let action { Button(button, action: action) }
        }
    }

    private func openPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:\(anchor)") { NSWorkspace.shared.open(url) }
    }

    private var setup: some View {
        Form {
            Section("Permissions") {
                check(health.microphone, "Microphone", "Needed to hear you. Audio never leaves this Mac.", button: "Allow…") {
                    if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                        AVCaptureDevice.requestAccess(for: .audio) { _ in }
                    } else { openPane("com.apple.preference.security?Privacy_Microphone") }
                }
                check(health.accessibility, "Accessibility",
                      "Needed to notice the \(Controller.shared.hotkeyName) key anywhere and to paste into the app you are using.",
                      button: "Open Settings…") {
                    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                    _ = AXIsProcessTrustedWithOptions(options)
                }
            }
            Section("Speech engine") {
                check(health.engine, "whisper.cpp", health.engine ? "Installed." : "Run: brew install whisper-cpp")
                check(health.model, "Whisper model", health.model ? (settings.modelPath as NSString).lastPathComponent : "No model file at \(settings.modelPath)")
            }
            if settings.dictationKeys.contains("fn") {
                Section("fn key") {
                    check(health.fnKeyFree, "Globe key set to \"Do Nothing\"",
                          "Otherwise macOS also opens the emoji picker or its own dictation when you tap fn. In Keyboard settings, set \"Press 🌐 key to\" to \"Do Nothing\".",
                          button: "Keyboard Settings…") { openPane("com.apple.Keyboard-Settings.extension") }
                    if health.wisprRunning {
                        check(false, "Wispr Flow is running", "It listens to the same key, so both apps will record at once. Quit it or change its shortcut.")
                    }
                }
            }
        }.formStyle(.grouped)
    }

    private var general: some View {
        Form {
            Section("Dictation keys") {
                ForEach(Shortcuts.modifierKeys) { key in
                    Toggle(key.name, isOn: Binding(
                        get: { settings.dictationKeys.contains(key.id) },
                        set: { on in
                            settings.dictationKeys.removeAll { $0 == key.id }
                            if on { settings.dictationKeys.append(key.id) }
                        }))
                }
                Toggle("Del (forward delete, not Backspace)", isOn: Binding(
                    get: { settings.dictationKeys.contains("del") },
                    set: { on in
                        settings.dictationKeys.removeAll { $0 == "del" }
                        if on { settings.dictationKeys.append("del") }
                    }))
                ForEach(Shortcuts.custom, id: \.self) { shortcut in
                    HStack {
                        Text(shortcut.label).font(.system(.body, design: .rounded).weight(.medium))
                        Spacer()
                        Button { settings.customShortcuts.removeAll { $0 == shortcut.stored } } label: {
                            Image(systemName: "minus.circle.fill").foregroundColor(.secondary)
                        }.buttonStyle(.borderless).help("Remove")
                    }
                }
                ShortcutRecorder()
                if settings.dictationKeys.isEmpty && settings.customShortcuts.isEmpty {
                    Text("No key is set, so dictation can only be started from the menu bar.")
                        .font(.callout).foregroundColor(.orange)
                }
                LabeledContent("Tap vs. hold") {
                    HStack {
                        Slider(value: $settings.tapThreshold, in: 0.2...0.6, step: 0.05)
                        Text("\(Int(settings.tapThreshold * 1000)) ms").monospacedDigit().frame(width: 60)
                    }
                }
                Text("Any of these works, and you can add your own key or combination. Hold to talk and release to finish; a tap shorter than this locks recording on until you tap again. To throw a recording away, click its X. Ctrl+V opens the history.")
                    .font(.callout).foregroundColor(.secondary)
            }
            Section("Microphone") {
                Picker("Record from", selection: $settings.microphone) {
                    Text("Automatic (avoid Bluetooth mics)").tag("auto")
                    Text("System default").tag("system")
                    ForEach(microphones) { device in Text(device.name).tag(device.uid) }
                }
                Text("Recording from a Bluetooth headset's own mic makes macOS switch it to low-quality call audio. Automatic uses the Mac's microphone instead whenever your input is Bluetooth, so what you're listening to keeps its sound.")
                    .font(.callout).foregroundColor(.secondary)
            }
            Section("After transcribing") {
                Toggle("Paste into the app I'm using", isOn: $settings.autoPaste)
                Toggle("Put my previous clipboard back after pasting", isOn: $settings.restoreClipboard)
            }
            Section("While recording") {
                Toggle("Lower other audio", isOn: $settings.lowerAudio)
                if settings.lowerAudio {
                    LabeledContent("Lower to") {
                        HStack {
                            Slider(value: $settings.lowerAudioLevel, in: 0...0.75, step: 0.05)
                            Text(settings.lowerAudioLevel == 0 ? "Silent" : "\(Int(settings.lowerAudioLevel * 100))%")
                                .monospacedDigit().frame(width: 60)
                        }
                    }
                }
                Text("Turns your Mac's volume down while you talk and back up when you stop. If you change the volume yourself mid-recording, Hark leaves it where you put it.")
                    .font(.callout).foregroundColor(.secondary)
            }
            Section("Recording indicator") {
                IndicatorPicker()
                if settings.indicatorStyle == "pill" {
                    HStack {
                        Text("Drag the pill while it's showing to move it. Double-click it to send it back.")
                            .font(.callout).foregroundColor(.secondary)
                        Spacer()
                        Button("Reset Position") { HUD.shared.resetPosition() }
                    }
                } else {
                    Text("On a screen without a notch, Hark shows the pill instead.")
                        .font(.callout).foregroundColor(.secondary)
                }
            }
            Section("Sounds") {
                Toggle("Play a sound when recording starts and stops", isOn: $settings.sounds)
                if settings.sounds {
                    soundPicker("Start", selection: $settings.startSound)
                    soundPicker("Stop", selection: $settings.stopSound)
                    HStack {
                        Text("Volume")
                        Slider(value: $settings.soundVolume, in: 0.05...1) { editing in
                            if !editing { Sounds.play(settings.startSound) }
                        }
                    }
                }
            }
            Section("App") {
                Toggle("Open Hark at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                        catch { Log.write("login item: \(error.localizedDescription)"); launchAtLogin = SMAppService.mainApp.status == .enabled }
                    }
            }
        }.formStyle(.grouped)
    }

    private func soundPicker(_ label: String, selection: Binding<String>) -> some View {
        HStack {
            Picker(label, selection: selection) {
                Text("None").tag(Sounds.none)
                Section("Hark") { ForEach(Sounds.custom) { Text($0.name).tag($0.id) } }
                Section("macOS") { ForEach(Sounds.system) { Text($0.name).tag($0.id) } }
            }
            .onChange(of: selection.wrappedValue) { _, id in Sounds.play(id) }
            Button { Sounds.play(selection.wrappedValue) } label: { Image(systemName: "play.fill") }
                .buttonStyle(.borderless).help("Preview")
                .disabled(selection.wrappedValue == Sounds.none)
        }
    }

    private var textTab: some View {
        Form {
            Section("Recognition") {
                Picker("Language", selection: $settings.language) {
                    Text("English").tag("en")
                    Text("Detect automatically").tag("auto")
                    Text("Spanish").tag("es"); Text("French").tag("fr"); Text("German").tag("de")
                    Text("Portuguese").tag("pt"); Text("Italian").tag("it"); Text("Japanese").tag("ja")
                    Text("Chinese").tag("zh"); Text("Korean").tag("ko"); Text("Hindi").tag("hi")
                }
                Toggle("Keep the model loaded for instant results (about 2 GB of memory)", isOn: $settings.keepWarm)
                LabeledContent("Model file") {
                    HStack {
                        Text((settings.modelPath as NSString).lastPathComponent).foregroundColor(.secondary).lineLimit(1)
                        Button("Choose…") {
                            let open = NSOpenPanel()
                            open.directoryURL = Paths.models
                            open.message = "Choose a whisper.cpp model (ggml .bin)"
                            if open.runModal() == .OK, let url = open.url { settings.modelPath = url.path }
                        }
                    }
                }
            }
            Section("Clean-up") {
                Toggle("Remove \"um\" and \"uh\"", isOn: $settings.removeFillers)
                Toggle("Polish with a local Ollama model", isOn: $settings.aiPolish)
                if settings.aiPolish {
                    Picker("Model", selection: $settings.ollamaModel) {
                        Text("Choose…").tag("")
                        ForEach(health.ollamaModels, id: \.self) { Text($0).tag($0) }
                    }
                    Text(health.ollamaModels.isEmpty
                         ? "Ollama is not running, so polishing is skipped and you get the plain transcript."
                         : "Fixes punctuation, drops false starts and applies spoken corrections. Adds a second or two; if Ollama is slow or off, you get the plain transcript. The unedited version is always kept in history.")
                        .font(.callout).foregroundColor(.secondary)
                }
            }
        }.formStyle(.grouped)
    }

    private func editor(_ text: Binding<String>, height: CGFloat) -> some View {
        TextEditor(text: text)
            .font(.system(size: 12, design: .monospaced))
            .frame(height: height)
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.3)))
    }

    private var words: some View {
        Form {
            Section {
                editor($settings.vocabulary, height: 80)
            } header: { Text("Vocabulary") } footer: {
                Text("Names and terms Whisper should recognize, one per line or separated by commas. Example: apixaban, Sjögren, HbA1c").font(.callout).foregroundColor(.secondary)
            }
            Section {
                editor($settings.replacements, height: 70)
            } header: { Text("Corrections") } footer: {
                Text("One per line as heard => wanted. Example: a fib => AFib").font(.callout).foregroundColor(.secondary)
            }
            Section {
                editor($settings.snippets, height: 70)
            } header: { Text("Snippets") } footer: {
                Text("Say the phrase, get the text. Use \\n for a new line. Example: my email sign off => Best,\\nAlex").font(.callout).foregroundColor(.secondary)
            }
        }.formStyle(.grouped)
    }

    private var storage: some View {
        Form {
            Section("Audio") {
                Picker("Delete audio", selection: $settings.audioRetentionHours) {
                    Text("As soon as the text is saved").tag(0)
                    Text("After 1 day").tag(24)
                    Text("After 7 days").tag(168)
                }
                LabeledContent("Audio on disk", value: ByteCountFormatter.string(fromByteCount: Int64(health.audioBytes), countStyle: .file))
                Text("Text is kept until you delete it. Audio is only kept as a safety net: recordings that failed or were cancelled keep their audio longer so you can transcribe them again.")
                    .font(.callout).foregroundColor(.secondary)
            }
            Section("History") {
                LabeledContent("Transcripts", value: "\(health.transcriptCount)")
                LabeledContent("Words dictated", value: "\(health.totalWords)")
                HStack {
                    Button("Export All…") { HistoryPanel.shared.exportAll() }
                    Button("Show Data Folder") { NSWorkspace.shared.open(Paths.base) }
                }
                Text("A copy of the history database is saved once a day; the last seven are kept in the backups folder.")
                    .font(.callout).foregroundColor(.secondary)
            }
        }.formStyle(.grouped)
    }
}
