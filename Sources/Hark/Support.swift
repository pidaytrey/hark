import AppKit
import Foundation

/// Where everything lives on disk. Nothing leaves this folder.
enum Paths {
    static let base: URL = {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hark", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static func dir(_ name: String) -> URL {
        let url = base.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var audio: URL { dir("audio") }
    static var models: URL { dir("models") }
    static var backups: URL { dir("backups") }
    static var db: URL { base.appendingPathComponent("hark.db") }
    static var logFile: URL { base.appendingPathComponent("hark.log") }
    static var serverPid: URL { base.appendingPathComponent("whisper-server.pid") }
}

enum Log {
    private static let queue = DispatchQueue(label: "hark.log")
    private static let formatter: ISO8601DateFormatter = ISO8601DateFormatter()

    static func write(_ message: String) {
        queue.async {
            let line = "\(formatter.string(from: Date())) \(message)\n"
            FileHandle.standardError.write(line.data(using: .utf8)!)
            let url = Paths.logFile
            if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int, size > 2_000_000 {
                try? FileManager.default.removeItem(at: url)
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(line.data(using: .utf8)!)
                try? handle.close()
            } else {
                try? line.data(using: .utf8)!.write(to: url)
            }
        }
    }
}

/// User preferences, stored in UserDefaults.
final class Settings: ObservableObject {
    static let shared = Settings()
    private let d = UserDefaults.standard

    private func get<T>(_ key: String, _ fallback: T) -> T { d.object(forKey: key) as? T ?? fallback }

    /// Modifier keys that start dictation on their own: fn, rightOption, rightCommand, rightControl, rightShift.
    @Published var dictationKeys: [String] { didSet { d.set(dictationKeys, forKey: "dictationKeys"); Shortcuts.registerDel() } }
    /// Extra shortcuts recorded by the user, as "keyCode:carbonModifiers:label".
    @Published var customShortcuts: [String] { didSet { d.set(customShortcuts, forKey: "customShortcuts"); Shortcuts.registerCustom() } }
    @Published var lowerAudio: Bool { didSet { d.set(lowerAudio, forKey: "lowerAudio") } }
    /// How loud other audio stays while recording, as a fraction of its volume.
    @Published var lowerAudioLevel: Double { didSet { d.set(lowerAudioLevel, forKey: "lowerAudioLevel") } }
    @Published var tapThreshold: Double { didSet { d.set(tapThreshold, forKey: "tapThreshold") } }
    @Published var autoPaste: Bool { didSet { d.set(autoPaste, forKey: "autoPaste") } }
    @Published var restoreClipboard: Bool { didSet { d.set(restoreClipboard, forKey: "restoreClipboard") } }
    @Published var microphone: String { didSet { d.set(microphone, forKey: "microphone") } }   // auto | system | device UID
    @Published var indicatorStyle: String { didSet { d.set(indicatorStyle, forKey: "indicatorStyle") } }   // pill | notchDrop | notchSides
    @Published var sounds: Bool { didSet { d.set(sounds, forKey: "sounds") } }
    @Published var startSound: String { didSet { d.set(startSound, forKey: "startSound") } }
    @Published var stopSound: String { didSet { d.set(stopSound, forKey: "stopSound") } }
    @Published var soundVolume: Double { didSet { d.set(soundVolume, forKey: "soundVolume") } }
    @Published var modelPath: String { didSet { d.set(modelPath, forKey: "modelPath") } }
    @Published var language: String { didSet { d.set(language, forKey: "language") } }
    @Published var keepWarm: Bool { didSet { d.set(keepWarm, forKey: "keepWarm") } }
    @Published var removeFillers: Bool { didSet { d.set(removeFillers, forKey: "removeFillers") } }
    @Published var aiPolish: Bool { didSet { d.set(aiPolish, forKey: "aiPolish") } }
    @Published var ollamaModel: String { didSet { d.set(ollamaModel, forKey: "ollamaModel") } }
    @Published var vocabulary: String { didSet { d.set(vocabulary, forKey: "vocabulary") } }
    @Published var replacements: String { didSet { d.set(replacements, forKey: "replacements") } }
    @Published var snippets: String { didSet { d.set(snippets, forKey: "snippets") } }
    /// Hours to keep audio after a successful transcript. 0 = delete right away.
    @Published var audioRetentionHours: Int { didSet { d.set(audioRetentionHours, forKey: "audioRetentionHours") } }

    private init() {
        let d = UserDefaults.standard
        func get<T>(_ key: String, _ fallback: T) -> T { d.object(forKey: key) as? T ?? fallback }
        dictationKeys = get("dictationKeys", [d.string(forKey: "hotkey") ?? "fn"])
        customShortcuts = get("customShortcuts", [String]())
        lowerAudio = get("lowerAudio", true)
        lowerAudioLevel = get("lowerAudioLevel", 0.25)
        tapThreshold = get("tapThreshold", 0.35)
        autoPaste = get("autoPaste", true)
        restoreClipboard = get("restoreClipboard", true)
        microphone = get("microphone", "auto")
        indicatorStyle = get("indicatorStyle", "pill")
        sounds = get("sounds", true)
        startSound = get("startSound", "hark.rise")
        stopSound = get("stopSound", "hark.fall")
        soundVolume = get("soundVolume", 0.6)
        modelPath = get("modelPath", Paths.models.appendingPathComponent("ggml-large-v3-turbo.bin").path)
        language = get("language", "en")
        keepWarm = get("keepWarm", true)
        removeFillers = get("removeFillers", true)
        aiPolish = get("aiPolish", false)
        ollamaModel = get("ollamaModel", "")
        vocabulary = get("vocabulary", "")
        replacements = get("replacements", "")
        snippets = get("snippets", "")
        audioRetentionHours = get("audioRetentionHours", 24)
    }

    /// Parses "spoken => written" lines.
    static func pairs(_ text: String) -> [(String, String)] {
        text.split(separator: "\n").compactMap { line in
            guard let range = line.range(of: "=>") else { return nil }
            let key = line[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            let value = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "\\n", with: "\n")
            return key.isEmpty ? nil : (key, value)
        }
    }
}

extension Notification.Name {
    static let storeChanged = Notification.Name("hark.storeChanged")
}

func onMain(_ block: @escaping () -> Void) {
    if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
}

func formatDuration(_ seconds: Double) -> String {
    let s = Int(seconds.rounded())
    if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
    return String(format: "%d:%02d", s / 60, s % 60)
}

func wordCount(_ text: String) -> Int {
    text.split(whereSeparator: { $0.isWhitespace }).count
}
