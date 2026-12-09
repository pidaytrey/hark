import AppKit
import Carbon.HIToolbox
import SwiftUI
import UniformTypeIdentifiers

final class HistoryModel: ObservableObject {
    @Published var query = "" { didSet { if query != oldValue { reload() } } }
    @Published private(set) var sections: [Section] = []
    @Published var selectedID: String?
    @Published var expanded = false
    @Published var targetName = ""
    /// Also list recordings that produced no text (in progress, or no speech detected).
    @Published var showEmpty = UserDefaults.standard.bool(forKey: "historyShowEmpty") {
        didSet { UserDefaults.standard.set(showEmpty, forKey: "historyShowEmpty"); reload() }
    }
    @Published var focusTick = 0

    struct Section: Identifiable { let id: String; let rows: [Transcript] }

    /// Rows in display order: pinned first, then newest to oldest.
    private(set) var ordered: [Transcript] = []
    var selected: Transcript? { ordered.first { $0.id == selectedID } }

    private static let monthFormatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MMMM"; return f }()
    private static let monthYearFormatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MMMM yyyy"; return f }()

    static func sectionTitle(_ date: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if calendar.isDate(date, equalTo: now, toGranularity: .weekOfYear) { return "This Week" }
        if calendar.isDate(date, equalTo: now, toGranularity: .month) { return "This Month" }
        return (calendar.isDate(date, equalTo: now, toGranularity: .year) ? monthFormatter : monthYearFormatter).string(from: date)
    }

    /// Reads the newest 300 rows (search looks through everything) and groups them once.
    func reload() {
        let items = Store.shared.list(search: query, limit: 300, everything: showEmpty)
        let now = Date()
        let calendar = Calendar.current
        var result: [Section] = []
        let pinned = items.filter(\.pinned)
        if !pinned.isEmpty { result.append(Section(id: "Pinned", rows: pinned)) }
        var current = ""
        var rows: [Transcript] = []
        for item in items where !item.pinned {
            let title = HistoryModel.sectionTitle(item.created, now: now, calendar: calendar)
            if title != current {
                if !rows.isEmpty { result.append(Section(id: current, rows: rows)) }
                current = title
                rows = []
            }
            rows.append(item)
        }
        if !rows.isEmpty { result.append(Section(id: current, rows: rows)) }
        ordered = result.flatMap(\.rows)
        sections = result
        if selected == nil { selectedID = ordered.first?.id; expanded = false }
    }

    func move(_ delta: Int) {
        guard !ordered.isEmpty else { return }
        let index = ordered.firstIndex { $0.id == selectedID } ?? 0
        let next = ordered[min(ordered.count - 1, max(0, index + delta))].id
        if next != selectedID { expanded = false; selectedID = next }
    }

    func select(_ id: String) {
        if id != selectedID { expanded = false; selectedID = id }
    }
}

private final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class ActionItem: NSMenuItem {
    private var handler: () -> Void = {}
    convenience init(_ title: String, key: String = "", modifiers: NSEvent.ModifierFlags = [.command], handler: @escaping () -> Void) {
        self.init(title: title, action: #selector(fire), keyEquivalent: key)
        self.keyEquivalentModifierMask = modifiers
        self.handler = handler
        self.target = self
    }
    @objc private func fire() { handler() }
}

/// The Ctrl+V transcript history window.
final class HistoryPanel: NSObject, NSWindowDelegate {
    static let shared = HistoryPanel()
    let model = HistoryModel()
    private var panel: KeyPanel?
    private var keyMonitor: Any?
    private var target: NSRunningApplication?
    private var keepOpen = false

    var isVisible: Bool { panel?.isVisible ?? false }

    override init() {
        super.init()
        NotificationCenter.default.addObserver(forName: .storeChanged, object: nil, queue: .main) { [weak self] _ in
            if self?.isVisible == true { self?.model.reload() }
        }
    }

    func toggle() { isVisible ? hide() : show() }

    static let width: CGFloat = 760
    static let listWidth: CGFloat = 400
    static let headerHeight: CGFloat = 49
    static let maxListHeight: CGFloat = 470
    private var topLeft = NSPoint.zero
    /// Set by `Hark --preview-history`: keeps the window up when it loses focus.
    static var previewMode = false

    /// Builds the window ahead of time so the first Ctrl+V is instant.
    func build() {
        guard panel == nil else { return }
        let panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: HistoryPanel.width, height: 300),
                             styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }
        panel.level = .floating
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        let host = NSHostingView(rootView: HistoryView(model: model, panel: self))
        host.sizingOptions = []   // the window sizes the view, not the other way round
        host.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: effect.leadingAnchor), host.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            host.topAnchor.constraint(equalTo: effect.topAnchor), host.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        panel.contentView = effect
        self.panel = panel
    }

    /// Called by the view when the height of the list changes.
    func fit(listHeight: CGFloat) {
        guard let panel else { return }
        let height = HistoryPanel.headerHeight + min(HistoryPanel.maxListHeight, max(240, listHeight))
        guard abs(panel.frame.height - height) > 0.5 else { return }
        panel.setFrame(NSRect(x: panel.frame.minX, y: panel.frame.maxY - height, width: HistoryPanel.width, height: height), display: true)
    }

    func show() {
        let front = NSWorkspace.shared.frontmostApplication
        target = front?.bundleIdentifier == Bundle.main.bundleIdentifier ? nil : front
        model.targetName = target?.localizedName ?? ""

        if panel == nil { build() }
        guard let panel else { return }
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            // Anchor the top edge; the window grows downward to fit its rows.
            topLeft = NSPoint(x: frame.midX - HistoryPanel.width / 2, y: frame.maxY - frame.height * 0.16)
            panel.setFrame(NSRect(x: topLeft.x, y: topLeft.y - panel.frame.height,
                                  width: HistoryPanel.width, height: panel.frame.height), display: false)
        }
        model.query = ""
        model.reload()
        model.selectedID = model.ordered.first?.id
        model.expanded = false
        panel.makeKeyAndOrderFront(nil)
        model.focusTick += 1
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === self.panel else { return event }
                return self.handleKey(event) ? nil : event
            }
        }
    }

    func hide() {
        panel?.orderOut(nil)
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        if !keepOpen, !HistoryPanel.previewMode { hide() }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let command = event.modifierFlags.contains(.command)
        switch Int(event.keyCode) {
        case kVK_DownArrow: model.move(1)
        case kVK_UpArrow: model.move(-1)
        case kVK_Return, kVK_ANSI_KeypadEnter: command ? copySelected() : pasteSelected()
        case kVK_Escape: if model.query.isEmpty { hide() } else { model.query = "" }
        case kVK_ANSI_K where command: showActions()
        case kVK_ANSI_C where command: copySelected()
        case kVK_ANSI_P where command: togglePin()
        case kVK_ANSI_R where command: retrySelected()
        case kVK_ANSI_O where command: chooseFiles()
        case kVK_Delete where command: deleteSelected()
        default: return false
        }
        return true
    }

    // MARK: actions

    func pasteSelected() {
        guard let row = model.selected, row.status == "done" else { return }
        hide()
        guard target != nil else { Paster.copy(row.text); HUD.shared.flash("Copied"); return }
        // The panel never took focus from the app underneath, so ⌘V lands there.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            if !Paster.paste(row.text, restore: Settings.shared.restoreClipboard) {
                HUD.shared.flash("Copied · press ⌘V to paste")
            }
        }
    }

    func copySelected(raw: Bool = false) {
        guard let row = model.selected, row.status == "done" else { return }
        Paster.copy(raw ? row.rawText : row.text)
        hide()
        HUD.shared.flash("Copied")
    }

    func togglePin() {
        guard let row = model.selected else { return }
        Store.shared.setPinned(row.id, !row.pinned)
    }

    func retrySelected() {
        guard let row = model.selected, row.hasAudio else { return }
        Controller.shared.retry(row.id)
    }

    func deleteSelected() {
        guard let row = model.selected else { return }
        model.move(model.ordered.last?.id == row.id ? -1 : 1)
        if let url = row.audioURL { try? FileManager.default.removeItem(at: url) }
        Store.shared.delete(row.id)
    }

    func chooseFiles() {
        keepOpen = true
        hide()
        let open = NSOpenPanel()
        open.allowsMultipleSelection = true
        open.allowedContentTypes = [.audio, .movie, .audiovisualContent]
        open.message = "Choose audio or video files to transcribe"
        NSApp.activate(ignoringOtherApps: true)
        if open.runModal() == .OK { Controller.shared.importFiles(open.urls) }
        keepOpen = false
    }

    func exportAll() {
        keepOpen = true
        hide()
        let save = NSSavePanel()
        save.nameFieldStringValue = "Hark transcripts.md"
        NSApp.activate(ignoringOtherApps: true)
        if save.runModal() == .OK, let url = save.url {
            do { try Store.shared.exportMarkdown(to: url); HUD.shared.flash("Exported") }
            catch { HUD.shared.flash("Export failed", error: true) }
        }
        keepOpen = false
    }

    func showActions() {
        guard let view = panel?.contentView else { return }
        let menu = NSMenu()
        if let row = model.selected {
            if row.status == "done" {
                menu.addItem(ActionItem(model.targetName.isEmpty ? "Copy" : "Paste to \(model.targetName)", key: "\r", modifiers: []) { self.pasteSelected() })
                menu.addItem(ActionItem("Copy to Clipboard", key: "c") { self.copySelected() })
                if row.rawText != row.text, !row.rawText.isEmpty {
                    menu.addItem(ActionItem("Copy Unedited Transcript") { self.copySelected(raw: true) })
                }
            }
            menu.addItem(ActionItem(row.pinned ? "Unpin" : "Pin", key: "p") { self.togglePin() })
            if row.hasAudio {
                menu.addItem(ActionItem(row.status == "done" ? "Transcribe Again" : "Transcribe Audio", key: "r") { self.retrySelected() })
                menu.addItem(ActionItem("Show Audio in Finder") {
                    if let url = row.audioURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                })
            }
            menu.addItem(ActionItem("Delete", key: "\u{8}") { self.deleteSelected() })
            menu.addItem(.separator())
        }
        menu.addItem(ActionItem("Transcribe File…", key: "o") { self.chooseFiles() })
        let empties = ActionItem("Show Recordings Without Text") { self.model.showEmpty.toggle() }
        empties.state = model.showEmpty ? .on : .off
        menu.addItem(empties)
        menu.addItem(ActionItem("Export All Transcripts…") { self.exportAll() })
        menu.addItem(ActionItem("Settings…", key: ",") { self.hide(); (NSApp.delegate as? AppDelegate)?.openSettings() })
        // Drop down from the "more" button in the top-right corner.
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.maxX - 220, y: view.bounds.maxY - HistoryPanel.headerHeight), in: view)
    }
}

// MARK: - Views

private enum RowFormat {
    static let time: DateFormatter = { let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none; return f }()
    static let dayTime: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MMM d, h:mm a"; return f }()
    private static var icons: [String: NSImage] = [:]

    static func icon(_ bundle: String) -> NSImage? {
        guard !bundle.isEmpty else { return nil }
        if let cached = icons[bundle] { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return nil }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        icons[bundle] = image
        return image
    }

    /// "8:02 PM · 0:02 · 14 words"
    static func meta(_ row: Transcript, section: String) -> String {
        var parts = [(section == "Today" || section == "Yesterday" ? time : dayTime).string(from: row.created)]
        if row.status != "done" { parts.append(row.statusLabel) }
        if row.duration > 0 { parts.append(formatDuration(row.duration)) }
        if row.status == "done" {
            let words = wordCount(row.text)
            parts.append(words == 1 ? "1 word" : "\(words) words")
        }
        return parts.joined(separator: " · ")
    }
}

struct HistoryView: View {
    @ObservedObject var model: HistoryModel
    let panel: HistoryPanel
    @FocusState private var searchFocused: Bool
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search transcripts", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .focused($searchFocused)
                IconButton("plus", help: "Transcribe a file (⌘O)") { panel.chooseFiles() }
                IconButton("ellipsis", help: "More (⌘K)") { panel.showActions() }
            }
            .padding(.horizontal, 14)
            .frame(height: HistoryPanel.headerHeight - 1)
            Divider()
            HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if model.sections.isEmpty {
                            Text(model.query.isEmpty ? "No transcripts yet" : "No matches")
                                .font(.system(size: 13)).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).padding(.vertical, 18)
                        }
                        ForEach(model.sections) { section in
                            Text(section.id)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 4)
                            ForEach(section.rows) { row in
                                RowView(row: row, section: section.id,
                                        selected: row.id == model.selectedID,
                                        targetName: model.targetName, panel: panel)
                                    .id(row.id)
                                    .onTapGesture(count: 2) { model.select(row.id); panel.pasteSelected() }
                                    .onTapGesture { model.select(row.id) }
                            }
                        }
                    }
                    .padding(.horizontal, 6).padding(.bottom, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        DispatchQueue.main.async { panel.fit(listHeight: height) }
                    }
                }
                .onChange(of: model.selectedID) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            .frame(width: HistoryPanel.listWidth)
            Divider()
            reader
            }
        }
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.72))
        .ignoresSafeArea()
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor, lineWidth: dropTargeted ? 3 : 0))
        .onReceive(model.$focusTick) { _ in DispatchQueue.main.async { searchFocused = true } }
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted) { providers in
            var urls: [URL] = []
            let group = DispatchGroup()
            for provider in providers {
                group.enter()
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url { DispatchQueue.main.async { urls.append(url) } }
                    group.leave()
                }
            }
            group.notify(queue: .main) { DispatchQueue.main.async { Controller.shared.importFiles(urls) } }
            return true
        }
    }
}

extension HistoryView {
    /// The selected transcript in full, beside the list.
    @ViewBuilder fileprivate var reader: some View {
        if let row = model.selected {
            ScrollView {
                Text(row.status == "done" ? row.text : (row.error.isEmpty ? row.title : "\(row.title)\n\n\(row.error)"))
                    .font(.system(size: 13.5))
                    .lineSpacing(3)
                    .foregroundStyle(row.status == "done" ? .primary : .secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .id(row.id)   // start at the top for each transcript
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct RowView: View {
    let row: Transcript
    let section: String
    let selected: Bool
    let targetName: String
    let panel: HistoryPanel

    private var bodyText: String {
        if row.status == "done" { return String(row.text.prefix(300)).replacingOccurrences(of: "\n", with: " ") }
        return row.title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(bodyText)
                .font(.system(size: 13.5))
                .foregroundStyle(row.status == "done" ? .primary : .secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 5) {
                if row.pinned { Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(.secondary) }
                if row.source == "file" {
                    Image(systemName: "doc").font(.system(size: 10)).foregroundStyle(.secondary)
                    Text(row.fileName).lineLimit(1)
                } else if let icon = RowFormat.icon(row.appBundle) {
                    Image(nsImage: icon).resizable().frame(width: 13, height: 13)
                    Text(row.appName).lineLimit(1)
                }
                Text((row.source == "file" || !row.appName.isEmpty ? "· " : "") + RowFormat.meta(row, section: section))
                Spacer(minLength: 8)
                if selected { actions }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .frame(height: 20)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(selected ? 0.09 : 0)))
        .contentShape(Rectangle())
    }

    @ViewBuilder private var actions: some View {
        if !row.audioFile.isEmpty, !["recording", "queued", "transcribing"].contains(row.status) { IconButton("arrow.clockwise", help: "Transcribe again (⌘R)", small: true) { panel.retrySelected() } }
        IconButton(row.pinned ? "pin.slash" : "pin", help: row.pinned ? "Unpin (⌘P)" : "Pin (⌘P)", small: true) { panel.togglePin() }
        IconButton("trash", help: "Delete (⌘⌫)", small: true) { panel.deleteSelected() }
        if row.status == "done" {
            IconButton("doc.on.doc", help: "Copy (⌘C)", small: true) { panel.copySelected() }
            Button(action: { panel.pasteSelected() }) {
                Text(targetName.isEmpty ? "Copy ↵" : "Paste ↵")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 8).frame(height: 20)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.accentColor))
            }
            .buttonStyle(.plain)
            .help(targetName.isEmpty ? "Copy to the clipboard" : "Paste into \(targetName)")
        }
    }
}

private struct IconButton: View {
    let symbol: String
    let help: String
    let small: Bool
    let action: () -> Void
    @State private var hovering = false

    init(_ symbol: String, help: String, small: Bool = false, action: @escaping () -> Void) {
        self.symbol = symbol; self.help = help; self.small = small; self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: small ? 11 : 13, weight: .medium))
                .foregroundStyle(hovering ? .primary : .secondary)
                .frame(width: small ? 22 : 26, height: small ? 20 : 26)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(hovering ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}
