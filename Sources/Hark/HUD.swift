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

    func push(_ level: Float) {
        levels.removeFirst()
        levels.append(level)
    }
}

/// The small pill at the bottom of the screen while recording or transcribing.
final class HUD {
    static let shared = HUD()
    let state = HUDState()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    private init() {
        // Swiping to another desktop or full-screen app must not leave the pill behind.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.followSpace()
        }
    }

    private func makePanel() {
        panel?.orderOut(nil)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 64),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none   // no fade-out that would overlap the next pill
        panel.level = .screenSaver   // above full-screen apps
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary]
        panel.contentView = ClickThroughHostingView(rootView: HUDView(state: state))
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
        // A long-lived window can stay tied to the desktop it was first shown on, so each
        // appearance gets a fresh one, which joins whatever screen is in front.
        if panel == nil || !isOnScreen { makePanel() }
        place()
    }

    private func place() {
        if let panel, !dragging {
            if let saved = savedOrigin, NSScreen.screens.contains(where: { $0.visibleFrame.intersects(NSRect(origin: saved, size: panel.frame.size).insetBy(dx: 200, dy: 10)) }) {
                panel.setFrameOrigin(saved)
            } else {
                let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
                if let frame = screen?.visibleFrame {
                    panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + 36))
                }
            }
        }
        // The recording and transcribing pill can be dragged (and the X clicked); messages let clicks through.
        panel?.ignoresMouseEvents = !(state.phase == .recording || state.phase == .transcribing)
        panel?.orderFrontRegardless()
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

    func showRecording(hint: String) {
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
        state.phase = .hidden
        dragStart = nil
        panel?.orderOut(nil)
        panel = nil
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
                    Text("Discard this recording?").font(.system(size: 13, weight: .medium)).foregroundColor(.white)
                    Button(action: { Controller.shared.cancel() }) {
                        Text("Discard").font(.system(size: 12, weight: .semibold)).foregroundColor(.white)
                            .padding(.horizontal, 10).frame(height: 24)
                            .background(Capsule().fill(Color.red.opacity(0.85)))
                    }.buttonStyle(.plain)
                    Button(action: { state.confirming = false }) {
                        Text("Keep going").font(.system(size: 12, weight: .semibold)).foregroundColor(.white)
                            .padding(.horizontal, 10).frame(height: 24)
                            .background(Capsule().fill(Color.white.opacity(0.16)))
                    }.buttonStyle(.plain)
                } else {
                    Circle().fill(Color.red).frame(width: 9, height: 9)
                    HStack(spacing: 2.5) {
                        ForEach(Array(state.levels.enumerated()), id: \.offset) { _, level in
                            Capsule().fill(Color.white.opacity(0.9))
                                .frame(width: 3, height: max(3, CGFloat(level) * 24))
                        }
                    }
                    .frame(height: 26)
                    .animation(.linear(duration: 0.08), value: state.levels)
                    TimelineView(.periodic(from: .now, by: 0.5)) { context in
                        Text(formatDuration(context.date.timeIntervalSince(state.started)))
                            .font(.system(size: 13, weight: .medium).monospacedDigit())
                            .foregroundColor(.white)
                    }
                    Button(action: { state.confirming = true }) {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Color.white.opacity(hovering ? 0.22 : 0.08)))
                            .opacity(hovering ? 1 : 0.3)
                            .contentShape(Circle())
                    }.buttonStyle(.plain)
                }
            case .transcribing:
                ProgressView().controlSize(.small).colorScheme(.dark)
                Text("Transcribing…").font(.system(size: 13, weight: .medium)).foregroundColor(.white)
            case .message:
                Image(systemName: state.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundColor(state.isError ? .orange : .green)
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
        .gesture(DragGesture(minimumDistance: 3)
            .onChanged { _ in HUD.shared.dragChanged() }
            .onEnded { _ in HUD.shared.dragEnded() })
        .onTapGesture(count: 2) { HUD.shared.resetPosition(); HUD.shared.recenter() }
        .onHover { hovering = $0 }
        .opacity(state.phase == .hidden ? 0 : 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
