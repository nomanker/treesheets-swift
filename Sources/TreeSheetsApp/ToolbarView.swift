import AppKit
import SwiftUI
import TreeSheetsCore

struct ToolbarView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization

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

        // Evaluate formulas once for breadcrumb titles (`R079`, `R095`)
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

    var body: some View {
        let doc = workbench.activeDocument
        let _ = workbench.revisionToken

        HStack(spacing: 10) {
            // Left: Interactive Breadcrumb Location Path Bar (`R079`)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    Image(systemName: "square.grid.3x1.folder.badge.plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)

                    ForEach(breadcrumbItems) { item in
                        if item.id > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        if item.isCurrent {
                            Text(item.title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: 5)
                                        .fill(Color.primary.opacity(0.08))
                                )
                        } else {
                            Button {
                                guard let active = workbench.activeDocument else { return }
                                let delta = item.depth - active.doc.view.count
                                if delta != 0 {
                                    _ = active.zoom(delta)
                                    workbench.bumpRevision(persistSession: true)
                                }
                            } label: {
                                Text(item.title)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 3)
                            }
                            .buttonStyle(.plain)
                            .help(item.title)
                        }
                    }
                }
                .padding(.horizontal, 4)
            }
            .frame(minWidth: 140, maxWidth: .infinity, alignment: .leading)

            // Center/Right: Grouped Native macOS Tool Buttons
            HStack(spacing: 8) {
                toolGroup {
                    toolButton(symbol: "folder", tooltip: "\(localization.tr("Open")) (⌘O)", command: "OPEN")
                    toolButton(symbol: "square.and.arrow.down", tooltip: "\(localization.tr("Save")) (⌘S)", command: "SAVE")
                }

                toolGroup {
                    toolButton(
                        symbol: "arrow.uturn.backward",
                        tooltip: "\(localization.tr("Undo")) (⌘Z)",
                        command: "UNDO",
                        disabled: !(doc?.canUndo ?? false)
                    )
                    toolButton(
                        symbol: "arrow.uturn.forward",
                        tooltip: "\(localization.tr("Redo")) (⇧⌘Z)",
                        command: "REDO",
                        disabled: !(doc?.canRedo ?? false)
                    )
                }

                toolGroup {
                    toolButton(
                        symbol: "minus.magnifyingglass",
                        tooltip: localization.tr("Zoom Out"),
                        command: "ZOOMOUT",
                        disabled: doc?.doc.view.isEmpty ?? true
                    )
                    toolButton(
                        symbol: "plus.magnifyingglass",
                        tooltip: localization.tr("Zoom In"),
                        command: "ZOOMIN"
                    )
                }

                toolGroup {
                    toolButton(
                        symbol: "tablecells.badge.ellipsis",
                        caption: localization.tr("Subgrid"),
                        tooltip: localization.tr("Add Subgrid"),
                        command: "ENTERGRID"
                    )
                    toolButton(
                        symbol: "photo.badge.plus",
                        caption: localization.tr("Image"),
                        tooltip: localization.tr("Add Image…"),
                        command: "IMAGE"
                    )
                }

                toolGroup {
                    Button {
                        if workbench.findMode != nil {
                            workbench.findMode = nil
                            workbench.bumpRevision()
                        } else {
                            workbench.runCommand("FIND")
                        }
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 26, height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(workbench.findMode != nil ? Color.accentColor.opacity(0.20) : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("\(localization.tr("Find…")) (⌘F)")

                    Button {
                        workbench.inspectorOpen.toggle()
                        workbench.bumpRevision(persistSession: true)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "sidebar.right")
                                .font(.system(size: 13, weight: .medium))
                            Text(localization.tr("Format"))
                                .font(.system(size: 11, weight: .medium))
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(workbench.inspectorOpen ? Color.accentColor.opacity(0.20) : Color.clear)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(localization.tr("Toggle Format Inspector"))

                    Menu {
                        Button(localization.tr("New")) { workbench.runCommand("NEW") }
                        Button(localization.tr("Save As…")) { workbench.runCommand("SAVEAS") }
                        Divider()
                        Button(localization.tr("Copy")) { workbench.runCommand("COPY") }
                        Button(localization.tr("Paste")) { workbench.runCommand("PASTE") }
                        Button(localization.tr("Paste Style Only")) { workbench.runCommand("PASTESTYLE") }
                        Divider()
                        Button(localization.tr("Split Pane Right")) { workbench.runCommand("SPLITHORIZONTAL") }
                        Button(localization.tr("Split Pane Down")) { workbench.runCommand("SPLITVERTICAL") }
                        Divider()
                        Button(localization.tr("Execute Program")) { workbench.runCommand("EXECUTE") }
                        Button(localization.tr("Run Lobster Code…")) { workbench.runCommand("RUNSCRIPTCODE") }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 24, height: 24)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help(localization.tr("More actions"))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    @ViewBuilder
    private func toolGroup<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 2) {
            content()
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private func toolButton(
        symbol: String,
        caption: String? = nil,
        tooltip: String,
        command: String,
        disabled: Bool = false
    ) -> some View {
        Button {
            let recursive = NSEvent.modifierFlags.contains(.shift)
            workbench.runCommand(command, recursive: recursive)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                if let caption {
                    Text(caption)
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .padding(.horizontal, caption == nil ? 0 : 6)
            .frame(minWidth: 26, minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.38 : 1.0)
        .help(tooltip)
    }
}
