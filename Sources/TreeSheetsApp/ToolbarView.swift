import AppKit
import SwiftUI
import TreeSheetsCore

struct ToolbarView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    var windowWidth: CGFloat = 1024

    private struct BreadcrumbItem: Identifiable {
        let id: Int
        let depth: Int
        let title: String
        let isCurrent: Bool
    }

    private var breadcrumbItems: [BreadcrumbItem] {
        guard let doc = workbench.activeDocument else {
            return [BreadcrumbItem(id: 0, depth: 0, title: localization.tr("Overview"), isCurrent: true)]
        }
        let view = doc.doc.view
        var items: [BreadcrumbItem] = [
            BreadcrumbItem(id: 0, depth: 0, title: localization.tr("Overview"), isCurrent: view.isEmpty)
        ]
        guard !view.isEmpty else { return items }

        let evaluated = doc.evaluatedFormulas(variables: workbench.variables(for: doc))
        var currentCell = doc.doc.root
        var currentPath: CellPath = []
        for (i, childIdx) in view.enumerated() {
            guard let g = currentCell.grid, childIdx >= 0, childIdx < g.cells.count else { break }
            currentPath.append(childIdx)
            currentCell = g.cells[childIdx]
            let rawText = (evaluated[currentPath] ?? currentCell.text)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let firstLine = rawText.components(separatedBy: .newlines).first ?? ""
            let fallback = localization.tr("Cell (%c, %r)")
                .replacingOccurrences(of: "%c", with: "\((childIdx % g.cols) + 1)")
                .replacingOccurrences(of: "%r", with: "\((childIdx / g.cols) + 1)")
            let label = firstLine.isEmpty ? fallback : firstLine
            items.append(
                BreadcrumbItem(
                    id: i + 1,
                    depth: i + 1,
                    title: label,
                    isCurrent: i == view.count - 1
                )
            )
        }
        return items
    }

    private var activeViewSignature: String {
        guard let doc = workbench.activeDocument else { return "" }
        return "\(doc.id):\(doc.doc.view.map(String.init).joined(separator: "."))"
    }

    var body: some View {
        let doc = workbench.activeDocument
        let _ = workbench.revisionToken

        let showCaptions = windowWidth > 820
        let showFileTools = windowWidth > 560
        let showHistoryTools = windowWidth > 420
        let horizPad: CGFloat = windowWidth <= 420 ? 5 : (windowWidth <= 820 ? 8 : 12)
        let groupGap: CGFloat = windowWidth <= 560 ? 3 : (windowWidth <= 820 ? 4 : 7)
        let crumbMaxW: CGFloat = windowWidth <= 560 ? 90 : min(180, max(96, windowWidth * 0.16))

        HStack(spacing: groupGap) {
            // Left: Document Outline Badge + Auto-Scrolling Breadcrumb Location Bar (`Toolbar.tsx` lines 63–98)
            HStack(spacing: windowWidth <= 560 ? 4 : 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(WorkbenchPalette.tint)
                        .frame(width: 29, height: 29)
                    ToolIconView(icon: .outline, size: 20)
                        .foregroundStyle(WorkbenchPalette.accent)
                }
                .accessibilityHidden(true)

                if let activeDepth = doc?.doc.view.count, activeDepth > 0 {
                    Text("L\(activeDepth)")
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .foregroundStyle(WorkbenchPalette.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(WorkbenchPalette.accent.opacity(0.12), in: Capsule())
                        .accessibilityLabel(localization.tr("Level %d").replacingOccurrences(of: "%d", with: "\(activeDepth)"))
                }

                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 3) {
                            ForEach(breadcrumbItems) { item in
                                if item.id > 0 {
                                    ToolIconView(icon: .next, size: 10)
                                        .foregroundStyle(WorkbenchPalette.secondary)
                                }
                                if item.isCurrent {
                                    Text(item.title)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(WorkbenchPalette.text)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .frame(maxWidth: crumbMaxW, alignment: .leading)
                                        .padding(.horizontal, 3)
                                        .padding(.vertical, 2)
                                        .help(item.title)
                                        .accessibilityLabel(item.title)
                                        .accessibilityAddTraits(.isHeader)
                                        .id("crumb-active")
                                } else {
                                    BreadcrumbButton(title: item.title, maxWidth: crumbMaxW) {
                                        guard let active = workbench.activeDocument else { return }
                                        let delta = item.depth - active.doc.view.count
                                        if delta != 0 {
                                            _ = active.zoom(delta)
                                            workbench.bumpRevision(persistSession: true)
                                        }
                                        workbench.focusActiveCanvas()
                                    }
                                    .id("crumb-\(item.id)")
                                }
                            }
                        }
                        .padding(.vertical, 3)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(localization.tr("View path"))
                    .onAppear {
                        DispatchQueue.main.async {
                            proxy.scrollTo("crumb-active", anchor: .trailing)
                        }
                    }
                    .onChange(of: activeViewSignature) { _, _ in
                        withAnimation(.easeOut(duration: 0.12)) {
                            proxy.scrollTo("crumb-active", anchor: .trailing)
                        }
                    }
                }
            }
            .frame(minWidth: 60, maxWidth: .infinity, alignment: .leading)

            // Right: Tool Groups with Crisp `1pt` Vertical `--line` Separators (`Toolbar.tsx` lines 109–147)
            HStack(spacing: groupGap) {
                if showFileTools {
                    HStack(spacing: 2) {
                        WorkbenchToolButton(
                            icon: .folder,
                            tooltip: "\(localization.tr("Open")) (⌘O)"
                        ) { recursive in
                            workbench.runCommand("OPEN", recursive: recursive)
                        }
                        WorkbenchToolButton(
                            icon: .save,
                            tooltip: "\(localization.tr("Save")) (⌘S)"
                        ) { recursive in
                            workbench.runCommand("SAVE", recursive: recursive)
                        }
                    }
                    toolbarSeparator()
                }

                if showHistoryTools {
                    HStack(spacing: 2) {
                        WorkbenchToolButton(
                            icon: .undo,
                            tooltip: "\(localization.tr("Undo")) (⌘Z)",
                            disabled: !(doc?.canUndo ?? false)
                        ) { recursive in
                            workbench.runCommand("UNDO", recursive: recursive)
                        }
                        WorkbenchToolButton(
                            icon: .redo,
                            tooltip: "\(localization.tr("Redo")) (⇧⌘Z)",
                            disabled: !(doc?.canRedo ?? false)
                        ) { recursive in
                            workbench.runCommand("REDO", recursive: recursive)
                        }
                    }
                    toolbarSeparator()
                }

                HStack(spacing: 2) {
                    WorkbenchToolButton(
                        icon: .zoomout,
                        tooltip: localization.tr("Zoom Out")
                    ) { recursive in
                        workbench.runCommand("ZOOMOUT", recursive: recursive)
                    }
                    WorkbenchToolButton(
                        icon: .zoomin,
                        tooltip: localization.tr("Zoom In")
                    ) { recursive in
                        workbench.runCommand("ZOOMIN", recursive: recursive)
                    }
                }

                toolbarSeparator()

                HStack(spacing: 2) {
                    WorkbenchToolButton(
                        icon: .grid,
                        caption: showCaptions ? localization.tr("Subgrid") : nil,
                        tooltip: "\(localization.tr("Add Subgrid")) (⌘G)"
                    ) { recursive in
                        workbench.runCommand("ENTERGRID", recursive: recursive)
                    }
                    WorkbenchToolButton(
                        icon: .photo,
                        caption: showCaptions ? localization.tr("Image") : nil,
                        tooltip: localization.tr("Add Image…")
                    ) { recursive in
                        workbench.runCommand("IMAGE", recursive: recursive)
                    }
                }

                toolbarSeparator()

                HStack(spacing: 2) {
                    WorkbenchToolButton(
                        icon: .find,
                        tooltip: "\(localization.tr("Find in document")) (⌘F)",
                        pressed: workbench.findMode != nil
                    ) { _ in
                        if workbench.findMode != nil {
                            workbench.closeFindBar()
                        } else {
                            workbench.runCommand("FIND")
                        }
                    }

                    WorkbenchToolButton(
                        icon: .format,
                        caption: showCaptions ? localization.tr("Format") : nil,
                        tooltip: localization.tr("Format"),
                        pressed: workbench.inspectorOpen
                    ) { _ in
                        if workbench.inspectorOpen {
                            workbench.closeInspector()
                        } else {
                            workbench.inspectorOpen = true
                            workbench.bumpRevision(persistSession: true)
                        }
                    }

                    MoreActionsToolbarMenu(
                        workbench: workbench,
                        localization: localization,
                        includeFileTools: !showFileTools,
                        includeHistoryTools: !showHistoryTools
                    )
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
        }
        .padding(.horizontal, horizPad)
        .frame(height: 48)
        .background(WorkbenchPalette.chrome)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(WorkbenchPalette.line)
                .frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(localization.tr("Document tools"))
    }

    @ViewBuilder
    private func toolbarSeparator() -> some View {
        Rectangle()
            .fill(WorkbenchPalette.line)
            .frame(width: 1, height: 30)
            .accessibilityHidden(true)
    }
}

private struct BreadcrumbButton: View {
    let title: String
    let maxWidth: CGFloat
    let action: () -> Void
    @State private var hovered: Bool = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(hovered ? WorkbenchPalette.text : WorkbenchPalette.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: maxWidth, alignment: .leading)
                .padding(.horizontal, 2)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(hovered ? WorkbenchPalette.hover : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .onHover { hovered = $0 }
        .help(title)
    }
}

private struct MoreActionsToolbarMenu: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    let includeFileTools: Bool
    let includeHistoryTools: Bool

    var body: some View {
        MoreActionsAnchorRepresentable(
            workbench: workbench,
            localization: localization,
            includeFileTools: includeFileTools,
            includeHistoryTools: includeHistoryTools
        )
        .frame(width: 30, height: 30)
    }
}

private struct MoreActionsAnchorRepresentable: NSViewRepresentable {
    let workbench: WorkbenchState
    let localization: AppLocalization
    let includeFileTools: Bool
    let includeHistoryTools: Bool

    func makeNSView(context: Context) -> MoreActionsButtonNSView {
        let v = MoreActionsButtonNSView(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
        v.configure(
            workbench: workbench,
            localization: localization,
            includeFileTools: includeFileTools,
            includeHistoryTools: includeHistoryTools
        )
        return v
    }

    func updateNSView(_ nsView: MoreActionsButtonNSView, context: Context) {
        nsView.configure(
            workbench: workbench,
            localization: localization,
            includeFileTools: includeFileTools,
            includeHistoryTools: includeHistoryTools
        )
    }
}

@MainActor
private final class MoreActionsButtonNSView: NSView {
    private weak var workbench: WorkbenchState?
    private weak var localization: AppLocalization?
    private var includeFileTools: Bool = false
    private var includeHistoryTools: Bool = false
    private var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered {
                needsDisplay = true
            }
        }
    }
    private var tracking: NSTrackingArea?

    func configure(
        workbench: WorkbenchState,
        localization: AppLocalization,
        includeFileTools: Bool,
        includeHistoryTools: Bool
    ) {
        let changed = (self.workbench !== workbench)
            || (self.localization !== localization)
            || (self.includeFileTools != includeFileTools)
            || (self.includeHistoryTools != includeHistoryTools)
        self.workbench = workbench
        self.localization = localization
        self.includeFileTools = includeFileTools
        self.includeHistoryTools = includeHistoryTools
        let nextTooltip = localization.tr("More actions")
        if self.toolTip != nextTooltip {
            self.toolTip = nextTooltip
            needsDisplay = true
        } else if changed {
            needsDisplay = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking {
            removeTrackingArea(tracking)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override var acceptsFirstResponder: Bool {
        true
    }

    override var canBecomeKeyView: Bool {
        true
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        needsDisplay = true
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        needsDisplay = true
        return ok
    }

    override func isAccessibilityElement() -> Bool {
        true
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .menuButton
    }

    override func accessibilityLabel() -> String? {
        localization?.tr("More actions") ?? "More actions"
    }

    override func accessibilityPerformPress() -> Bool {
        openPopupMenu()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        let isFocused = (window?.firstResponder === self)
        if isHovered || isFocused {
            WorkbenchPalette.hoverNS.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        if isFocused {
            WorkbenchPalette.accentNS.setStroke()
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: 6, yRadius: 6)
            ring.lineWidth = 1.25
            ring.stroke()
        }
        // Three centered dots matching `Toolbar.tsx` line 18: cx in [5, 12, 19], cy = 12, r = 1.6 on a 24x24 icon at 18x18 size
        WorkbenchPalette.textNS.setFill()
        let iconSpan: CGFloat = 18.0
        let scale = iconSpan / 24.0
        let originX = (bounds.width - iconSpan) * 0.5
        let originY = (bounds.height - iconSpan) * 0.5
        let r = 1.6 * scale
        for cx in [5.0, 12.0, 19.0] {
            let dotRect = NSRect(
                x: originX + CGFloat(cx) * scale - r,
                y: originY + 12.0 * scale - r,
                width: r * 2.0,
                height: r * 2.0
            )
            NSBezierPath(ovalIn: dotRect).fill()
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49, 36, 76, 125: // Space, Return, Enter, DownArrow
            openPopupMenu()
        case 48: // Tab / Shift+Tab (`R088`)
            if event.modifierFlags.contains(.shift) {
                window?.selectPreviousKeyView(self)
            } else {
                window?.selectNextKeyView(self)
            }
        case 53: // Escape (`R087`)
            workbench?.focusActiveCanvas()
        default:
            super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        openPopupMenu()
    }

    private func openPopupMenu() {
        guard let wb = workbench, let loc = localization else { return }
        let doc = wb.activeDocument
        let menu = NSMenu(title: loc.tr("More actions"))
        menu.autoenablesItems = false

        func addCommand(_ title: String, _ cmd: String, enabled: Bool = true) {
            let item = MenuCommandTarget.makeItem(title: title, commandID: cmd, enabled: enabled, workbench: wb)
            menu.addItem(item)
        }

        if includeFileTools {
            addCommand("\(loc.tr("Open")) (⌘O)", "OPEN")
            addCommand("\(loc.tr("Save")) (⌘S)", "SAVE")
            menu.addItem(.separator())
        }
        if includeHistoryTools {
            addCommand("\(loc.tr("Undo")) (⌘Z)", "UNDO", enabled: doc?.canUndo ?? false)
            addCommand(loc.tr("Redo"), "REDO", enabled: doc?.canRedo ?? false)
            menu.addItem(.separator())
        }
        addCommand("\(loc.tr("New")) (⌘N)", "NEW")
        addCommand(loc.tr("Save As…"), "SAVEAS")
        menu.addItem(.separator())
        addCommand("\(loc.tr("Copy")) (⌘C)", "COPY")
        addCommand("\(loc.tr("Paste")) (⌘V)", "PASTE")
        addCommand("\(loc.tr("Paste Style Only")) (⇧⌘V)", "PASTESTYLE")
        menu.addItem(.separator())
        addCommand(loc.tr("Print Preview…"), "PRINTPREVIEW")
        addCommand(loc.tr("Run"), "EXECUTE")

        isHovered = false
        let anchorY = isFlipped ? bounds.height + 4 : -4
        let didTriggerItem = menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorY), in: self)
        if !didTriggerItem {
            // R087: Pressing Esc inside popup menu closes menu and keeps focus on its trigger button
            window?.makeFirstResponder(self)
        }
        needsDisplay = true
    }
}

@MainActor
private final class MenuCommandTarget: NSObject {
    weak var workbench: WorkbenchState?
    let commandID: String

    init(workbench: WorkbenchState, commandID: String) {
        self.workbench = workbench
        self.commandID = commandID
    }

    @objc func invoke(_ sender: NSMenuItem) {
        let recursive = NSEvent.modifierFlags.contains(.shift)
        workbench?.runCommand(commandID, recursive: recursive)
    }

    static func makeItem(title: String, commandID: String, enabled: Bool, workbench: WorkbenchState) -> NSMenuItem {
        let target = MenuCommandTarget(workbench: workbench, commandID: commandID)
        let item = NSMenuItem(title: title, action: #selector(MenuCommandTarget.invoke(_:)), keyEquivalent: "")
        item.target = target
        item.isEnabled = enabled
        item.representedObject = target
        return item
    }
}
