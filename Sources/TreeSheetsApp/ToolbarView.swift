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
                    .onAppear {
                        proxy.scrollTo("crumb-active", anchor: .trailing)
                    }
                    .onChange(of: activeViewSignature) { _, _ in
                        withAnimation(.easeOut(duration: 0.12)) {
                            proxy.scrollTo("crumb-active", anchor: .trailing)
                        }
                    }
                }
            }
            .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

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
                    toolbarSeparator(leadingSpace: groupGap)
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
                    toolbarSeparator(leadingSpace: groupGap)
                }

                HStack(spacing: 2) {
                    WorkbenchToolButton(
                        icon: .zoomout,
                        tooltip: localization.tr("Zoom Out"),
                        disabled: doc?.doc.view.isEmpty ?? true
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

                toolbarSeparator(leadingSpace: groupGap)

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

                toolbarSeparator(leadingSpace: groupGap)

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
        }
        .padding(.horizontal, horizPad)
        .frame(height: 48)
        .background(WorkbenchPalette.chrome)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(WorkbenchPalette.line)
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private func toolbarSeparator(leadingSpace: CGFloat) -> some View {
        Rectangle()
            .fill(WorkbenchPalette.line)
            .frame(width: 1, height: 20)
            .padding(.leading, max(0, leadingSpace - 3))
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
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(hovered ? WorkbenchPalette.hover : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(title)
    }
}

private struct MoreActionsToolbarMenu: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    let includeFileTools: Bool
    let includeHistoryTools: Bool
    @State private var hovered: Bool = false

    var body: some View {
        let doc = workbench.activeDocument
        Menu {
            if includeFileTools {
                Button("\(localization.tr("Open")) (⌘O)") { workbench.runCommand("OPEN") }
                Button("\(localization.tr("Save")) (⌘S)") { workbench.runCommand("SAVE") }
                Divider()
            }
            if includeHistoryTools {
                Button("\(localization.tr("Undo")) (⌘Z)") { workbench.runCommand("UNDO") }
                    .disabled(!(doc?.canUndo ?? false))
                Button(localization.tr("Redo")) { workbench.runCommand("REDO") }
                    .disabled(!(doc?.canRedo ?? false))
                Divider()
            }
            Button("\(localization.tr("New")) (⌘N)") { workbench.runCommand("NEW") }
            Button(localization.tr("Save As…")) { workbench.runCommand("SAVEAS") }
            Divider()
            Button("\(localization.tr("Copy")) (⌘C)") { workbench.runCommand("COPY") }
            Button("\(localization.tr("Paste")) (⌘V)") { workbench.runCommand("PASTE") }
            Button("\(localization.tr("Paste Style Only")) (⇧⌘V)") { workbench.runCommand("PASTESTYLE") }
            Divider()
            Button(localization.tr("Print Preview…")) { workbench.runCommand("PRINTPREVIEW") }
            Button(localization.tr("Run")) { workbench.runCommand("EXECUTE") }
        } label: {
            ToolIconView(icon: .more, size: 18)
                .foregroundStyle(WorkbenchPalette.text)
                .frame(width: 30, height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(hovered ? WorkbenchPalette.hover : Color.clear)
                )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovered = $0 }
        .help(localization.tr("More actions"))
    }
}
