import AppKit
import ServiceManagement
import AVFoundation
import Carbon.HIToolbox
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    private var sweepTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.write("app: launched")
        Transcriber.killStaleServer()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()
        Controller.shared.onModeChange = { [weak self] in self?.updateIcon() }

        // Ctrl+V opens the transcript history from anywhere.
        GlobalHotkey.register(id: 1, keyCode: kVK_ANSI_V, modifiers: controlKey, onPress: { HistoryPanel.shared.toggle() })
        Shortcuts.registerCustom()
        Shortcuts.registerDel()
        AudioDucker.restoreAfterCrash()
        KeyMonitor.shared.start()
        HistoryPanel.shared.build()

        Controller.shared.recover()
        Controller.shared.sweep()
        sweepTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in Controller.shared.sweep() }
        Transcriber.shared.warmUp()

        // Open at login by default (once; the toggle in Settings → General stays in charge after that).
        if !UserDefaults.standard.bool(forKey: "loginItemConfigured") {
            do {
                try SMAppService.mainApp.register()
                UserDefaults.standard.set(true, forKey: "loginItemConfigured")
            } catch { Log.write("app: could not add login item: \(error.localizedDescription)") }
        }
        Log.write("app: open at login = \(SMAppService.mainApp.status == .enabled)")

        Health.shared.refresh()
        Log.write("app: microphone=\(Health.shared.microphone) accessibility=\(Health.shared.accessibility) model=\(Health.shared.model)")
        // Ask for what is missing right away instead of waiting for the first key press.
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { granted in Log.write("app: microphone prompt answered, granted=\(granted)") }
        }
        if !AXIsProcessTrusted() {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        if !Health.shared.allGood || CommandLine.arguments.contains("--settings") { openSettings() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Finalize a recording in progress so it is transcribed on the next launch.
        if Controller.shared.isRecording { Controller.shared.cancel() }
        Transcriber.shared.stopServer()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        HistoryPanel.shared.show()
        return false
    }

    private func updateIcon() {
        let recording = Controller.shared.isRecording
        let image = NSImage(systemSymbolName: recording ? "waveform.circle.fill" : "waveform", accessibilityDescription: "Hark")
        image?.isTemplate = !recording
        statusItem.button?.image = image
        statusItem.button?.contentTintColor = recording ? .systemRed : nil
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ selector: Selector?, key: String = "", modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = self
            menu.addItem(item)
            return item
        }
        _ = add(Controller.shared.isRecording ? "Stop and Transcribe" : "Start Dictation", #selector(toggleDictation))
        _ = add("Open History", #selector(showHistory), key: "v", modifiers: [.control])
        _ = add("Paste Last Transcript", #selector(pasteLast))
        _ = add("Transcribe File…", #selector(chooseFiles))

        let recent = Store.shared.list(limit: 40).filter { $0.status == "done" }.prefix(6)
        if !recent.isEmpty {
            menu.addItem(.separator())
            let header = NSMenuItem(title: "Recent (click to copy)", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for row in recent {
                let title = row.title.count > 48 ? String(row.title.prefix(48)) + "…" : row.title
                let item = add(title, #selector(copyRecent(_:)))
                item.representedObject = row.id
            }
        }

        Health.shared.refresh()
        if !Health.shared.allGood {
            menu.addItem(.separator())
            _ = add("⚠︎ Finish Setup…", #selector(openSettings))
        }
        menu.addItem(.separator())
        _ = add("Settings…", #selector(openSettings), key: ",")
        _ = add("Quit Hark", #selector(quit), key: "q")
    }

    @objc private func toggleDictation() { Controller.shared.toggleFromMenu() }
    @objc private func showHistory() { HistoryPanel.shared.show() }
    @objc private func chooseFiles() { HistoryPanel.shared.chooseFiles() }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func pasteLast() {
        guard let row = Store.shared.lastDone() else { return }
        // Give the menu a moment to close so focus is back in the user's app.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if !Paster.paste(row.text, restore: Settings.shared.restoreClipboard) { HUD.shared.flash("Copied · press ⌘V to paste") }
        }
    }

    @objc private func copyRecent(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let row = Store.shared.get(id) else { return }
        Paster.copy(row.text)
        HUD.shared.flash("Copied")
    }

    /// Throw the Settings window away when it closes so nothing in it keeps running.
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settingsWindow else { return }
        DispatchQueue.main.async { [weak self] in
            window.contentViewController = nil
            self?.settingsWindow = nil
        }
    }

    @objc func openSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "Hark Settings"
            window.isReleasedWhenClosed = false
            let host = NSHostingController(rootView: SettingsView())
            // The view has a fixed size; letting it also drive the window size can make the two
            // keep re-laying each other out, which burns CPU.
            host.sizingOptions = []
            window.contentViewController = host
            // Without sizing options the window shrinks to 0 × 0 here, so set its size explicitly.
            window.setContentSize(NSSize(width: 600, height: 500))
            // Open on the desktop the user is looking at, including over a full-screen app.
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            window.delegate = self
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
        settingsWindow?.orderFrontRegardless()
    }
}
