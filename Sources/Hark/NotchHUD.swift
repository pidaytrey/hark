import AppKit
import SwiftUI

/// How Hark shows that it's recording.
enum IndicatorStyle: String, CaseIterable, Identifiable {
    case pill, notchDrop, notchSides
    var id: String { rawValue }
    var name: String {
        switch self {
        case .pill: return "Pill"
        case .notchDrop: return "Below the notch"
        case .notchSides: return "Beside the notch"
        }
    }
    static var current: IndicatorStyle { IndicatorStyle(rawValue: Settings.shared.indicatorStyle) ?? .pill }
}

extension NSScreen {
    /// The camera notch's size in points, or nil on screens without one.
    var notchSize: CGSize? {
        guard safeAreaInsets.top > 0, let left = auxiliaryTopLeftArea, let right = auxiliaryTopRightArea else { return nil }
        let width = frame.width - left.width - right.width
        return width > 0 ? CGSize(width: width, height: safeAreaInsets.top) : nil
    }
    static var anyNotch: Bool { screens.contains { $0.notchSize != nil } }
}

/// A black shape that continues the notch: square to the top edge of the screen, with small
/// outward curves where it meets the edge and rounded corners at the bottom.
struct NotchShape: Shape {
    var flare: CGFloat
    var radius: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(flare, radius) }
        set { flare = newValue.first; radius = newValue.second }
    }

    func path(in r: CGRect) -> Path {
        let f = max(0, flare), b = max(0, min(radius, r.height - f, r.width / 2 - f))
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.minX + f, y: r.minY + f), control: CGPoint(x: r.minX + f, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + f, y: r.maxY - b))
        p.addQuadCurve(to: CGPoint(x: r.minX + f + b, y: r.maxY), control: CGPoint(x: r.minX + f, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - f - b, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.maxX - f, y: r.maxY - b), control: CGPoint(x: r.maxX - f, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - f, y: r.minY + f))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY), control: CGPoint(x: r.maxX - f, y: r.minY))
        p.closeSubpath()
        return p
    }
}

/// How far the shape reaches out of the notch for what it is showing right now.
struct NotchLayout: Equatable {
    var side: CGFloat = 0
    var drop: CGFloat = 0
    static let flare: CGFloat = 6

    static func textWidth(_ s: String) -> CGFloat {
        ceil((s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]).width)
    }

    /// Short messages fit next to the notch; longer ones need the row below it.
    static func fitsBeside(_ message: String) -> Bool { textWidth(message) <= 76 }

    init(_ state: HUDState, notch: CGSize) {
        guard state.open, state.phase != .hidden else { return }
        func row(_ width: CGFloat) { side = max(14, (width - notch.width) / 2); drop = 40 }
        let messageRow = min(480, Self.textWidth(state.message) + 64)
        if state.notchSides {
            switch state.phase {
            case .recording: if state.confirming { row(388) } else { side = 88 }
            case .transcribing: side = 42
            case .message:
                if Self.fitsBeside(state.message) { side = Self.textWidth(state.message) + 28 } else { row(messageRow) }
            case .hidden: break
            }
        } else {
            switch state.phase {
            case .recording: row(state.confirming ? 388 : 272)
            case .transcribing: row(168)
            case .message: row(messageRow)
            case .hidden: break
            }
        }
    }

    func size(_ notch: CGSize) -> CGSize {
        CGSize(width: notch.width + side * 2 + (side > 0 ? Self.flare * 2 : 0), height: notch.height + drop)
    }
}

struct NotchView: View {
    @ObservedObject var state: HUDState
    let notch: CGSize
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var motion: Animation {
        if reduceMotion { return .easeOut(duration: 0.12) }
        return state.open ? .spring(response: 0.42, dampingFraction: 0.76) : .spring(response: 0.3, dampingFraction: 1)
    }

    var body: some View {
        let layout = NotchLayout(state, notch: notch)
        let size = layout.size(notch)
        let out = layout.side > 0
        ZStack(alignment: .top) {
            NotchShape(flare: out ? NotchLayout.flare : 0, radius: layout.drop > 0 ? 20 : (out ? 12 : 8)).fill(Color.black)
            if state.open {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        beside(left: true).frame(width: layout.side)
                        Color.clear.frame(width: notch.width)
                        beside(left: false).frame(width: layout.side)
                    }
                    .frame(height: notch.height)
                    if layout.drop > 0 {
                        below.frame(height: layout.drop - 4).padding(.bottom, 4)
                    }
                }
                .fixedSize()
                .transition(.opacity.animation(.easeOut(duration: 0.14)))
            }
        }
        .frame(width: size.width, height: size.height, alignment: .top)
        .clipShape(NotchShape(flare: out ? NotchLayout.flare : 0, radius: layout.drop > 0 ? 20 : (out ? 12 : 8)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(motion, value: layout)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: Beside the notch

    @ViewBuilder private func beside(left: Bool) -> some View {
        if state.notchSides {
            switch state.phase {
            case .recording where !state.confirming:
                if left {
                    HStack(spacing: 8) { HUDParts.Dot(); HUDParts.Wave(levels: Array(state.levels.suffix(10)), height: 15) }
                } else {
                    // The time gives way to the X while the pointer is here.
                    ZStack {
                        HUDParts.Clock(started: state.started).opacity(hovering ? 0 : 1)
                        HUDParts.Close(state: state, hovering: true).opacity(hovering ? 1 : 0)
                    }.animation(.easeOut(duration: 0.12), value: hovering)
                }
            case .transcribing:
                if left { ProgressView().controlSize(.small).colorScheme(.dark) }
            case .message where NotchLayout.fitsBeside(state.message):
                if left { HUDParts.Mark(isError: state.isError) }
                else { Text(state.message).font(.system(size: 13, weight: .medium)).foregroundColor(.white).lineLimit(1) }
            default:
                EmptyView()
            }
        }
    }

    // MARK: Below the notch

    @ViewBuilder private var below: some View {
        HStack(spacing: 10) {
            switch state.phase {
            case .recording:
                if state.confirming {
                    HUDParts.Confirm(state: state)
                } else {
                    HUDParts.Dot()
                    HUDParts.Wave(levels: state.levels, height: 22)
                    HUDParts.Clock(started: state.started)
                    HUDParts.Close(state: state, hovering: hovering)
                }
            case .transcribing:
                ProgressView().controlSize(.small).colorScheme(.dark)
                Text("Transcribing…").font(.system(size: 13, weight: .medium)).foregroundColor(.white)
            case .message:
                HUDParts.Mark(isError: state.isError)
                Text(state.message).font(.system(size: 13, weight: .medium)).foregroundColor(.white)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(width: min(416, NotchLayout.textWidth(state.message) + 1))
            case .hidden:
                EmptyView()
            }
        }
    }
}

/// The pieces every style shares.
enum HUDParts {
    struct Dot: View {
        var body: some View { Circle().fill(Color.red).frame(width: 9, height: 9) }
    }

    struct Wave: View {
        let levels: [Float]
        let height: CGFloat
        var body: some View {
            HStack(spacing: 2.5) {
                ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
                    Capsule().fill(Color.white.opacity(0.9)).frame(width: 3, height: max(3, min(1, CGFloat(level)) * height))
                }
            }
            .frame(height: height + 2)
            .animation(.linear(duration: 0.08), value: levels)
        }
    }

    struct Clock: View {
        let started: Date
        var body: some View {
            TimelineView(.periodic(from: .now, by: 0.5)) { context in
                Text(formatDuration(context.date.timeIntervalSince(started)))
                    .font(.system(size: 13, weight: .medium).monospacedDigit()).foregroundColor(.white)
            }
        }
    }

    struct Close: View {
        let state: HUDState
        let hovering: Bool
        var body: some View {
            Button(action: { state.confirming = true }) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.white.opacity(hovering ? 0.22 : 0.08)))
                    .opacity(hovering ? 1 : 0.3)
                    .contentShape(Circle())
            }.buttonStyle(.plain)
        }
    }

    struct Confirm: View {
        let state: HUDState
        var body: some View {
            HStack(spacing: 10) {
                Text("Discard this recording?").font(.system(size: 13, weight: .medium)).foregroundColor(.white)
                button("Discard", Color.red.opacity(0.85)) { Controller.shared.cancel() }
                button("Keep going", Color.white.opacity(0.16)) { state.confirming = false }
            }
        }
        private func button(_ title: String, _ fill: Color, _ action: @escaping () -> Void) -> some View {
            Button(action: action) {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundColor(.white)
                    .padding(.horizontal, 10).frame(height: 24).background(Capsule().fill(fill))
            }.buttonStyle(.plain)
        }
    }

    struct Mark: View {
        let isError: Bool
        var body: some View {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundColor(isError ? .orange : .green)
        }
    }
}

/// The style choices in Settings, drawn as tiny screens. Picking one plays it for real.
struct IndicatorPicker: View {
    @ObservedObject var settings = Settings.shared

    var body: some View {
        HStack(spacing: 14) {
            ForEach(IndicatorStyle.allCases) { style in
                let on = settings.indicatorStyle == style.rawValue
                let available = style == .pill || NSScreen.anyNotch
                Button {
                    settings.indicatorStyle = style.rawValue
                    HUD.shared.preview()
                } label: {
                    VStack(spacing: 7) {
                        screen(style)
                            .overlay(RoundedRectangle(cornerRadius: 9)
                                .strokeBorder(on ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: on ? 2.5 : 1))
                        Text(style.name).font(.system(size: 12, weight: on ? .semibold : .regular))
                            .foregroundColor(on ? .primary : .secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!available)
                .opacity(available ? 1 : 0.4)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }

    private func screen(_ style: IndicatorStyle) -> some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [Color(red: 0.30, green: 0.42, blue: 0.55), Color(red: 0.16, green: 0.21, blue: 0.31)],
                           startPoint: .top, endPoint: .bottom)
            NotchShape(flare: 2, radius: 4).fill(Color.black).frame(width: 40, height: 9)
            switch style {
            case .pill:
                Capsule().fill(Color.black.opacity(0.9)).frame(width: 52, height: 13).overlay(mark(5))
                    .frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 8)
            case .notchDrop:
                NotchShape(flare: 2, radius: 7).fill(Color.black).frame(width: 62, height: 25)
                    .overlay(alignment: .bottom) { mark(5).padding(.bottom, 6) }
            case .notchSides:
                NotchShape(flare: 2, radius: 4).fill(Color.black).frame(width: 92, height: 10)
                    .overlay(alignment: .leading) { mark(3).padding(.leading, 8) }
            }
        }
        .frame(width: 142, height: 84)
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }

    private func mark(_ bars: Int) -> some View {
        HStack(spacing: 1.5) {
            Circle().fill(Color.red).frame(width: 3.5, height: 3.5)
            ForEach(0..<bars, id: \.self) { i in
                Capsule().fill(Color.white).frame(width: 1.5, height: [3, 6, 4, 7, 4][i])
            }
        }
    }
}
