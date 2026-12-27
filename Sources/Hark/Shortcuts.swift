import AppKit
import Carbon.HIToolbox
import SwiftUI

/// The ways to start dictation: modifier keys pressed alone (watched by KeyMonitor) and
/// custom key combinations (registered as system hot keys, so the keystroke never reaches other apps).
enum Shortcuts {
    struct ModifierKey: Identifiable {
        let id: String, name: String, keyCode: Int64, flag: CGEventFlags
    }

    static let modifierKeys: [ModifierKey] = [
        ModifierKey(id: "fn", name: "fn (Globe)", keyCode: Int64(kVK_Function), flag: .maskSecondaryFn),
        ModifierKey(id: "rightOption", name: "Right Option ⌥", keyCode: Int64(kVK_RightOption), flag: .maskAlternate),
        ModifierKey(id: "rightCommand", name: "Right Command ⌘", keyCode: Int64(kVK_RightCommand), flag: .maskCommand),
        ModifierKey(id: "rightControl", name: "Right Control ⌃", keyCode: Int64(kVK_RightControl), flag: .maskControl),
        ModifierKey(id: "rightShift", name: "Right Shift ⇧", keyCode: Int64(kVK_RightShift), flag: .maskShift),
    ]

    static var enabledModifierKeys: [ModifierKey] {
        let on = Set(Settings.shared.dictationKeys)
        return modifierKeys.filter { on.contains($0.id) }
    }

    struct Custom: Hashable {
        let keyCode: Int, modifiers: Int, label: String
        var stored: String { "\(keyCode):\(modifiers):\(label)" }

        init(keyCode: Int, modifiers: Int, label: String) {
            self.keyCode = keyCode; self.modifiers = modifiers; self.label = label
        }
        init?(_ stored: String) {
            let parts = stored.split(separator: ":", maxSplits: 2).map(String.init)
            guard parts.count == 3, let code = Int(parts[0]), let mods = Int(parts[1]) else { return nil }
            self.init(keyCode: code, modifiers: mods, label: parts[2])
        }
    }

    static var custom: [Custom] { Settings.shared.customShortcuts.compactMap(Custom.init) }

    /// A short name for the first way to dictate, used in help text.
    static var primaryName: String {
        if let key = enabledModifierKeys.first { return key.id == "fn" ? "fn" : key.name }
        if delEnabled { return "Del" }
        return custom.first?.label ?? "dictation"
    }

    // MARK: Custom shortcuts as system hot keys

    private static let firstID: UInt32 = 100
    private static var registered: [UInt32] = []
    private static var held = Set<UInt32>()

    // MARK: Del (forward delete) on its own

    private static let delID: UInt32 = 50
    private static var delHeld = false
    static var delEnabled: Bool { Settings.shared.dictationKeys.contains("del") }

    /// Del starts dictation without needing Karabiner. On a Mac keyboard fn+Backspace sends the
    /// same key, so with fn held the keystroke is passed on and still deletes forward.
    static func registerDel() {
        GlobalHotkey.unregister(delID)
        delHeld = false
        guard delEnabled else { return }
        GlobalHotkey.register(id: delID, keyCode: kVK_ForwardDelete, modifiers: 0) { pressed in
            if pressed {
                if CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_Function)) && !delHeld {
                    Controller.shared.otherKeyDown()   // fn was a modifier here, not dictation
                    passThroughForwardDelete()
                    return
                }
                guard !delHeld else { return }
                delHeld = true
                Controller.shared.triggerDown()
            } else if delHeld {
                delHeld = false
                Controller.shared.triggerUp()
            }
        }
    }

    private static func passThroughForwardDelete() {
        GlobalHotkey.unregister(delID)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ForwardDelete), keyDown: down)
            e?.flags = .maskSecondaryFn
            e?.post(tap: .cgSessionEventTap)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { registerDel() }
    }

    static func registerCustom() {
        registered.forEach(GlobalHotkey.unregister)
        registered = []
        held = []
        for (i, shortcut) in custom.enumerated() {
            let id = firstID + UInt32(i)
            GlobalHotkey.register(id: id, keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { pressed in
                // A held key repeats "pressed"; only the first one counts.
                if pressed {
                    guard !held.contains(id) else { return }
                    held.insert(id)
                    Controller.shared.triggerDown()
                } else {
                    held.remove(id)
                    Controller.shared.triggerUp()
                }
            }
            registered.append(id)
        }
        if !custom.isEmpty { Log.write("keys: custom shortcuts \(custom.map(\.label).joined(separator: ", "))") }
    }

    // MARK: Turning a key press into a shortcut

    static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> Int {
        var m = 0
        if flags.contains(.command) { m |= cmdKey }
        if flags.contains(.option) { m |= optionKey }
        if flags.contains(.control) { m |= controlKey }
        if flags.contains(.shift) { m |= shiftKey }
        return m
    }

    static func label(keyCode: Int, modifiers: Int, characters: String?) -> String {
        var s = ""
        if modifiers & controlKey != 0 { s += "⌃" }
        if modifiers & optionKey != 0 { s += "⌥" }
        if modifiers & shiftKey != 0 { s += "⇧" }
        if modifiers & cmdKey != 0 { s += "⌘" }
        return s + keyName(keyCode, characters)
    }

    private static let functionKeys: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
        kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13",
        kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    static func keyName(_ code: Int, _ characters: String?) -> String {
        if let f = functionKeys[code] { return f }
        switch code {
        case kVK_Help: return "Insert"   // PC keyboards' Insert key arrives as Help
        case kVK_Space: return "Space"
        case kVK_Return: return "Return"
        case kVK_Tab: return "Tab"
        case kVK_Delete: return "Delete"
        case kVK_ForwardDelete: return "Del"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_Home: return "Home"
        case kVK_End: return "End"
        case kVK_PageUp: return "Page Up"
        case kVK_PageDown: return "Page Down"
        default: return (characters ?? "?").uppercased()
        }
    }

    /// Keys that type nothing, so they can start dictation on their own without a modifier.
    static func worksAlone(_ keyCode: Int) -> Bool {
        functionKeys[keyCode] != nil || [kVK_Help, kVK_ForwardDelete, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown].contains(keyCode)
    }

    /// Why a key press can't be a dictation shortcut, or nil if it's fine.
    static func problem(keyCode: Int, modifiers: Int) -> String? {
        if keyCode == kVK_Escape { return nil }
        let alone = worksAlone(keyCode)
        if modifiers == 0 && !alone { return "Add ⌃, ⌥ or ⌘ so the key still types normally. Del, Insert, Home, End, Page Up/Down and F-keys work alone." }
        if modifiers == shiftKey && !alone { return "Shift alone isn't enough. Add ⌃, ⌥ or ⌘." }
        if keyCode == kVK_ForwardDelete && modifiers == 0 { return "Turn on Del in the list above instead." }
        if keyCode == kVK_ANSI_V && modifiers == controlKey { return "⌃V already opens your history." }
        if custom.contains(where: { $0.keyCode == keyCode && $0.modifiers == modifiers }) { return "You already have that shortcut." }
        return nil
    }
}

/// "Add Shortcut…" in Settings: listens for the next key combination.
struct ShortcutRecorder: View {
    @ObservedObject var settings = Settings.shared
    @State private var listening = false
    @State private var message = ""
    @State private var monitor: Any?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(listening ? "Press a shortcut… (Esc to stop)" : "Add Shortcut…") {
                    listening ? stop() : start()
                }
                if !message.isEmpty { Text(message).font(.callout).foregroundColor(.orange) }
            }
        }
        .onDisappear { stop() }
    }

    private func start() {
        message = ""
        listening = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let code = Int(event.keyCode)
            if code == kVK_Escape { stop(); return nil }
            let mods = Shortcuts.carbonModifiers(event.modifierFlags)
            if let problem = Shortcuts.problem(keyCode: code, modifiers: mods) {
                message = problem
                return nil
            }
            let label = Shortcuts.label(keyCode: code, modifiers: mods, characters: event.charactersIgnoringModifiers)
            settings.customShortcuts.append(Shortcuts.Custom(keyCode: code, modifiers: mods, label: label).stored)
            stop()
            return nil
        }
    }

    private func stop() {
        listening = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
