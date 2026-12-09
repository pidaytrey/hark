import AppKit

/// Start/stop cues. Mixes the macOS system sounds with a few soft tones Hark makes itself.
enum Sounds {
    struct Option: Identifiable { let id: String; let name: String }

    static let none = "none"
    static let custom: [Option] = [
        Option(id: "hark.rise", name: "Rise (two notes up)"),
        Option(id: "hark.fall", name: "Fall (two notes down)"),
        Option(id: "hark.chime", name: "Chime"),
        Option(id: "hark.blip", name: "Blip"),
        Option(id: "hark.drop", name: "Droplet"),
        Option(id: "hark.click", name: "Click"),
        Option(id: "hark.wood", name: "Wood knock"),
    ]
    static let system: [Option] = ["Tink", "Pop", "Glass", "Ping", "Purr", "Morse", "Bottle", "Frog",
                                   "Funk", "Blow", "Hero", "Submarine", "Basso", "Sosumi"]
        .map { Option(id: $0, name: $0) }

    private static var cache: [String: Data] = [:]
    private static var playing: NSSound?

    static func play(_ id: String, volume: Double = Settings.shared.soundVolume) {
        guard id != none else { return }
        let sound: NSSound?
        if id.hasPrefix("hark.") {
            if cache[id] == nil { cache[id] = render(id) }
            sound = cache[id].flatMap { NSSound(data: $0) }
        } else {
            sound = (NSSound(named: id)?.copy() as? NSSound)
        }
        guard let sound else { return }
        sound.volume = Float(max(0, min(1, volume)))
        playing = sound
        sound.play()
    }

    // MARK: - Synthesis

    private static let rate = 44_100.0

    /// A note: frequency in Hz (optionally sliding to `to`), start time, length, loudness, and decay speed.
    private struct Note { var f: Double; var to: Double? = nil; var at: Double; var len: Double; var amp = 0.5; var decay = 18.0; var bell = false }

    private static func render(_ id: String) -> Data {
        let notes: [Note]
        var noise = 0.0
        switch id {
        case "hark.rise":  notes = [Note(f: 880, at: 0, len: 0.16, decay: 22), Note(f: 1318.5, at: 0.085, len: 0.22, decay: 16)]
        case "hark.fall":  notes = [Note(f: 1318.5, at: 0, len: 0.16, decay: 22), Note(f: 880, at: 0.085, len: 0.22, decay: 16)]
        case "hark.chime": notes = [Note(f: 1567.98, at: 0, len: 0.6, amp: 0.45, decay: 7, bell: true)]
        case "hark.blip":  notes = [Note(f: 1760, at: 0, len: 0.07, amp: 0.4, decay: 45)]
        case "hark.drop":  notes = [Note(f: 1400, to: 600, at: 0, len: 0.12, amp: 0.55, decay: 28)]
        case "hark.click": notes = [Note(f: 3200, at: 0, len: 0.02, amp: 0.35, decay: 250)]; noise = 0.25
        case "hark.wood":  notes = [Note(f: 520, at: 0, len: 0.09, amp: 0.6, decay: 60), Note(f: 1240, at: 0, len: 0.05, amp: 0.25, decay: 90)]
        default:           notes = []
        }
        let total = (notes.map { $0.at + $0.len }.max() ?? 0.05) + 0.02
        var samples = [Double](repeating: 0, count: Int(total * rate))
        for n in notes {
            let start = Int(n.at * rate), count = Int(n.len * rate)
            var phase = 0.0
            for i in 0..<count where start + i < samples.count {
                let t = Double(i) / rate
                let f = n.to.map { n.f + ($0 - n.f) * (t / n.len) } ?? n.f
                phase += 2 * .pi * f / rate
                let attack = min(1, t / 0.004)
                let release = min(1, (n.len - t) / 0.01)
                var v = sin(phase)
                if n.bell { v = 0.6 * v + 0.3 * sin(phase * 2.76) + 0.1 * sin(phase * 5.4) }
                samples[start + i] += v * n.amp * attack * release * exp(-n.decay * t)
            }
        }
        if noise > 0 {
            for i in 0..<min(samples.count, Int(0.012 * rate)) {
                samples[i] += Double.random(in: -1...1) * noise * exp(-Double(i) / rate * 300)
            }
        }
        return wav(samples)
    }

    private static func wav(_ samples: [Double]) -> Data {
        var data = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        data.append("RIFF".data(using: .ascii)!); u32(36 + bytes)
        data.append("WAVEfmt ".data(using: .ascii)!); u32(16); u16(1); u16(1)
        u32(UInt32(rate)); u32(UInt32(rate) * 2); u16(2); u16(16)
        data.append("data".data(using: .ascii)!); u32(bytes)
        for s in samples { u16(UInt16(bitPattern: Int16(max(-1, min(1, s)) * 32_000))) }
        return data
    }
}
