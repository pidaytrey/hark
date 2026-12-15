import AppKit
import SwiftUI

final class HUDState: ObservableObject {
    enum Phase { case hidden, recording, transcribing, message }
    @Published var phase: Phase = .hidden
    @Published var levels: [Float] = Array(repeating: 0, count: 22)
    @Published var started = Date()
    @Published var hint = ""
    @Published var message = ""
    @Published var isError = false
    @Published var confirming = false
    /// Notch styles only: whether the shape has come out of the notch, and which way it goes.
    @Published var open = false
    @Published var notchSides = false

    func push(_ level: Float) {
        levels.removeFirst()
        levels.append(level)
    }
}

/// Shows that Hark is recording or transcribing: a floating pill, or a shape that comes out of the
/// camera notch. Screens without a notch always get the pill.
final class HUD {
    static let shared = HUD()
    let state = HUDState()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private var closeWork: DispatchWorkItem?
    private var style: IndicatorStyle = .pill
    /// Set while the current window is attached to a notch.
    private var notch: (size: CGSize, top: NSPoint)?
    /// The pill's drawn size inside its larger transparent window.
    var pillSize = CGSize(width: 260, height: 42)

    private init() {
        // Swiping to another desktop or full-screen app must not leave the pill behind.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.followSpace()
        }
    }

    private func makePanel() {
        panel?.orderOut(nil)
        style = IndicatorStyle.current
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        notch = style == .pill ? nil : screen.flatMap { s in
            s.notchSize.map { ($0, NSPoint(x: s.frame.midX, y: s.frame.maxY)) }
        }
        state.notchSides = style == .notchSides
        let size = notch == nil ? NSSize(width: 520, height: 64) : NSSize(width: 560, height: 110)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none   // no fade-out that would overlap the next pill
        panel.level = .screenSaver   // above full-screen apps
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = true
        if let notch {
            let host = ClickThroughHostingView(rootView: NotchView(state: state, notch: notch.size))
            host.safeAreaRegions = []   // draw right up to the top edge, around the camera
            host.sizingOptions = []
            panel.contentView = host
        } else {
            panel.contentView = ClickThroughHostingView(rootView: HUDView(state: state))
        }
        self.panel = panel
    }

    /// Asks the window server whether the pill is really being drawn on the screen in front of the user.
    private var isOnScreen: Bool {
        guard let panel, panel.isVisible,
              let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return false }
        return list.contains { ($0[kCGWindowNumber as String] as? Int) == panel.windowNumber }
    }

    private func followSpace() {
        guard state.phase != .hidden, !dragging, !isOnScreen else { return }
        makePanel()
        place()
        Log.write("pill: moved to the new screen, visible=\(isOnScreen)")
    }

    private func present() {
        hideWork?.cancel()
        closeWork?.cancel()
        // A long-lived window can stay tied to the desktop it was first shown on, so each
        // appearance gets a fresh one, which joins whatever screen is in front.
        if panel == nil || style != IndicatorStyle.current || !isOnScreen {
            state.open = false
            makePanel()
        }
        place()
        // One pass closed first, so it visibly grows out of the notch.
        if !state.open { DispatchQueue.main.async { if self.state.phase != .hidden { self.state.open = true } } }
    }

    private func place() {
        if let panel, let notch {
            panel.setFrameOrigin(NSPoint(x: notch.top.x - panel.frame.width / 2, y: notch.top.y - panel.frame.height))
        } else if let panel, !dragging {
            if let saved = savedOrigin, NSScreen.screens.contains(where: { $0.visibleFrame.intersects(NSRect(origin: saved, size: panel.frame.size).insetBy(dx: 200, dy: 10)) }) {
                panel.setFrameOrigin(saved)
            } else {
                let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
                if let frame = screen?.visibleFrame {
                    panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + 36))
                }
            }
        }
        panel?.orderFrontRegardless()
        watchPointer()
    }

    // MARK: - Clicks

    private var pointerTimer: Timer?

    /// The window is bigger than what it draws, so it only takes clicks while the pointer is on the
    /// visible shape. Everything around it stays clickable.
    private func watchPointer() {
        let interactive = state.phase == .recording || (state.phase == .transcribing && notch == nil)
        guard interactive else {
            pointerTimer?.invalidate()
            pointerTimer = nil
            panel?.ignoresMouseEvents = true
            return
        }
        guard pointerTimer == nil else { return }
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in self?.updateClicks() }
        RunLoop.main.add(timer, forMode: .common)
        pointerTimer = timer
        updateClicks()
    }

    private func updateClicks() {
        guard let panel, !dragging else { return }
        let ignore = !shapeFrame.contains(NSEvent.mouseLocation)
        if panel.ignoresMouseEvents != ignore { panel.ignoresMouseEvents = ignore }
    }

    /// Where the visible shape is on screen.
    var shapeFrame: NSRect {
        guard let panel else { return .zero }
        if let notch {
            let size = NotchLayout(state, notch: notch.size).size(notch.size)
            // One extra point so the very top edge of the screen counts too.
            return NSRect(x: panel.frame.midX - size.width / 2, y: panel.frame.maxY - size.height, width: size.width, height: size.height + 1)
        }
        return NSRect(x: panel.frame.midX - pillSize.width / 2, y: panel.frame.midY - pillSize.height / 2,
                      width: pillSize.width, height: pillSize.height)
    }

    // MARK: - Moving the pill

    private var dragStart: (mouse: NSPoint, origin: NSPoint)?
    private var dragging: Bool { dragStart != nil }

    private var savedOrigin: NSPoint? {
        guard let s = UserDefaults.standard.string(forKey: "hudOrigin") else { return nil }
        let p = NSPointFromString(s)
        return p == .zero ? nil : p
    }

    func dragChanged() {
        guard let panel else { return }
        let mouse = NSEvent.mouseLocation
        if dragStart == nil { dragStart = (mouse, panel.frame.origin) }
        guard let start = dragStart else { return }
        panel.setFrameOrigin(NSPoint(x: start.origin.x + mouse.x - start.mouse.x,
                                     y: start.origin.y + mouse.y - start.mouse.y))
    }

    func dragEnded() {
        dragStart = nil
        if let panel { UserDefaults.standard.set(NSStringFromPoint(panel.frame.origin), forKey: "hudOrigin") }
    }

    /// Puts the pill back at the bottom centre of the screen.
    func resetPosition() {
        UserDefaults.standard.removeObject(forKey: "hudOrigin")
    }

    func recenter() { if state.phase != .hidden { present() } }

    // MARK: - Preview

    private var previewTimer: Timer?

    /// Plays the chosen style for a moment from Settings, without recording anything.
    func preview() {
        guard state.phase == .hidden || previewTimer != nil else { return }
        previewTimer?.invalidate()
        state.started = Date()
        state.confirming = false
        state.phase = .recording
        present()
        let began = Date()
        let timer = Timer(timeInterval: 0.07, repeats: true) { [weak self] _ in
            guard let self else { return }
            let t = Date().timeIntervalSince(began)
            if t > 3 { self.hide(); return }
            self.state.push(Float(0.2 + 0.7 * abs(sin(t * 5) * sin(t * 2.3))))
        }
        RunLoop.main.add(timer, forMode: .common)
        previewTimer = timer
    }

    private func endPreview() {
        previewTimer?.invalidate()
        previewTimer = nil
    }

    // MARK: - States

    func showRecording(hint: String) {
        endPreview()
        state.levels = Array(repeating: 0, count: 22)
        state.started = Date()
        state.hint = hint
        state.confirming = false
        state.phase = .recording
        present()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.state.phase == .recording else { return }
            Log.write("pill: visible=\(self.isOnScreen)")
        }
    }

    func showTranscribing() {
        state.confirming = false
        state.phase = .transcribing
        present()
    }

    func flash(_ message: String, error: Bool = false) {
        if previewTimer != nil { endPreview(); state.phase = .hidden }
        // Never cover a live recording with a status message.
        guard state.phase != .recording else { return }
        state.message = message
        state.isError = error
        state.phase = .message
        present()
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (error ? 4 : 2.2), execute: work)
    }

    func hide() {
        hideWork?.cancel()
        closeWork?.cancel()
        endPreview()
        state.phase = .hidden
        dragStart = nil
        state.open = false
        watchPointer()
        guard notch != nil else { removePanel(); return }
        // Let it slide back into the notch first.
        let work = DispatchWorkItem { [weak self] in self?.removePanel() }
        closeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func removePanel() {
        panel?.orderOut(nil)
        panel = nil
        notch = nil
    }
}

/// Lets the X be clicked without first activating the window.
final class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct HUDView: View {
    @ObservedObject var state: HUDState
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            switch state.phase {
            case .recording:
                if state.confirming {
                    HUDParts.Confirm(state: state)
                } else {
                    HUDParts.Dot()
                    HUDParts.Wave(levels: state.levels, height: 24)
                    HUDParts.Clock(started: state.started)
                    HUDParts.Close(state: state, hovering: hovering)
                }
            case .transcribing:
                ProgressView().controlSize(.small).colorScheme(.dark)
                Text("Transcribing…").font(.system(size: 13, weight: .medium)).foregroundColor(.white)
            case .message:
                HUDParts.Mark(isError: state.isError)
                Text(state.message).font(.system(size: 13, weight: .medium)).foregroundColor(.white).lineLimit(1)
            case .hidden:
                EmptyView()
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 42)
        .background(Capsule().fill(Color(white: 0.08).opacity(0.94)))
        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
        .contentShape(Capsule())
        .onGeometryChange(for: CGSize.self) { $0.size } action: { HUD.shared.pillSize = $0 }
        .gesture(DragGesture(minimumDistance: 3)
            .onChanged { _ in HUD.shared.dragChanged() }
            .onEnded { _ in HUD.shared.dragEnded() })
        .onTapGesture(count: 2) { HUD.shared.resetPosition(); HUD.shared.recenter() }
        .onHover { hovering = $0 }
        .opacity(state.phase == .hidden ? 0 : 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
