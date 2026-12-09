import AppKit
import Carbon.HIToolbox

/// Watches the dictation key (fn by default) system-wide. Needs the Accessibility permission.
final class KeyMonitor {
    static let shared = KeyMonitor()
    private var tap: CFMachPort?
    private var retry: Timer?
    /// The modifier key currently held as the dictation trigger, if any.
    private var heldKey: Int64?
    private var isDown: Bool { heldKey != nil }

    var isActive: Bool { tap != nil }

    func start() {
        guard !install() else { return }
        retry = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            if self?.install() == true { timer.invalidate() }
        }
    }

    private var lastReport = ""
    private func report(_ message: String) {
        if message != lastReport { lastReport = message; Log.write("keys: " + message) }
    }

    private func install() -> Bool {
        guard tap == nil else { return true }
        guard AXIsProcessTrusted() else {
            report("waiting for the Accessibility permission")
            return false
        }
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue) | CGEventMask(1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, _ in KeyMonitor.shared.handle(type, event) }
        // Listen-only on purpose: this kind of tap can never hold up the keyboard, even if Hark
        // hangs or loses its permission while running. (An active tap can freeze all input.)
        let created = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                        eventsOfInterest: mask, callback: callback, userInfo: nil)
        guard let tap = created else {
            report("Accessibility is granted but macOS refused the key listener; asking for Input Monitoring")
            CGRequestListenEventAccess()
            return false
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        report("event tap installed, listening for the dictation key")
        return true
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .flagsChanged {
            if let key = Shortcuts.enabledModifierKeys.first(where: { $0.keyCode == code }),
               heldKey == nil || heldKey == code {
                let down = event.flags.contains(key.flag)
                if down, !isDown {
                    heldKey = code
                    DispatchQueue.main.async { Controller.shared.triggerDown() }
                } else if !down, isDown {
                    heldKey = nil
                    DispatchQueue.main.async { Controller.shared.triggerUp() }
                }
            } else if isDown {
                DispatchQueue.main.async { Controller.shared.otherKeyDown() }
            }
        } else if type == .keyDown {
            if code == Int64(kVK_Escape), Controller.shared.isRecording {
                DispatchQueue.main.async { Controller.shared.cancel() }
            }
            if isDown { DispatchQueue.main.async { Controller.shared.otherKeyDown() } }
        }
        return pass
    }
}

/// System-wide shortcuts that need no permission (Carbon hot keys). The keystroke goes to Hark only.
enum GlobalHotkey {
    private static var actions: [UInt32: (Bool) -> Void] = [:]
    private static var refs: [UInt32: EventHotKeyRef] = [:]
    private static var installed = false

    /// `action` gets true when the shortcut is pressed and false when it is released.
    static func register(id: UInt32, keyCode: Int, modifiers: Int, action: @escaping (Bool) -> Void) {
        if !installed {
            installed = true
            var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                         EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var hotKeyID = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
                let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
                GlobalHotkey.actions[hotKeyID.id]?(pressed)
                return noErr
            }, 2, &specs, nil, nil)
        }
        actions[id] = action
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x4841524B), id: id)   // 'HARK'
        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), hotKeyID, GetApplicationEventTarget(), 0, &ref)
        if status != noErr { Log.write("hotkey: could not register id \(id) (status \(status)); another app may own it") }
        if let ref { refs[id] = ref }
    }

    /// Runs `action` on press only.
    static func register(id: UInt32, keyCode: Int, modifiers: Int, onPress action: @escaping () -> Void) {
        register(id: id, keyCode: keyCode, modifiers: modifiers) { pressed in if pressed { action() } }
    }

    static func unregister(_ id: UInt32) {
        if let ref = refs.removeValue(forKey: id) { UnregisterEventHotKey(ref) }
        actions[id] = nil
    }
}

/// Puts text into whatever app is focused.
enum Paster {
    static func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Pastes with ⌘V. Returns false when Accessibility is not granted (the text is then left on the clipboard).
    @discardableResult
    static func paste(_ text: String, restore: Bool) -> Bool {
        let pasteboard = NSPasteboard.general
        let saved: [[(NSPasteboard.PasteboardType, Data)]] = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        copy(text)
        let ours = pasteboard.changeCount
        guard AXIsProcessTrusted(), let source = CGEventSource(stateID: .combinedSessionState) else { return false }
        let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)

        if restore, !saved.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                guard pasteboard.changeCount == ours else { return }   // the user copied something meanwhile
                pasteboard.clearContents()
                pasteboard.writeObjects(saved.map { entries in
                    let item = NSPasteboardItem()
                    for (type, data) in entries { item.setData(data, forType: type) }
                    return item
                })
            }
        }
        return true
    }
}
