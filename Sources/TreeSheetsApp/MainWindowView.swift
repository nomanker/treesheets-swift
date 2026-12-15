import AppKit
import SwiftUI
import TreeSheetsCore

struct MainWindowView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization

    init(workbench: WorkbenchState) {
        self.workbench = workbench
        self.localization = workbench.localization
    }

    var body: some View {
        let _ = workbench.revisionToken

        VStack(spacing: 0) {
            if workbench.settings.showToolbar {
                ToolbarView(workbench: workbench, localization: localization)
            }

            if workbench.findMode != nil {
                FindBarView(workbench: workbench, localization: localization)
            }

            HStack(spacing: 0) {
                SplitNotebookView(workbench: workbench, localization: localization)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if workbench.inspectorOpen {
                    Divider()
                    FormatInspectorView(workbench: workbench, localization: localization)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if workbench.settings.showStatusBar {
                Divider()
                StatusBarView(workbench: workbench, localization: localization)
            }
        }
        .frame(minWidth: 680, minHeight: 460)
        .sheet(item: $workbench.activeDialog) { dialog in
            WorkbenchDialogSheetView(
                workbench: workbench,
                localization: localization,
                dialog: dialog
            )
        }
    }
}

private struct StatusBarView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization

    var body: some View {
        let _ = workbench.revisionToken
        let doc = workbench.activeDocument
        let sel = doc?.doc.selection
        let grid = doc?.grid
        let one = doc?.one

        HStack(spacing: 12) {
            // Left: Cell Coordinates, Column Width, Relative Size
            if let sel, let grid {
                let coordStr = sel.w <= 1 && sel.h <= 1
                    ? "(\(sel.x + 1), \(sel.y + 1))"
                    : "(\(sel.x + 1), \(sel.y + 1)) [\(sel.w)×\(sel.h)]"
                Label(coordStr, systemImage: "tablecells")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)

                let colW = (sel.x >= 0 && sel.x < grid.widths.count)
                    ? grid.widths[sel.x]
                    : workbench.settings.defaultColumnWidth
                Text("W: \(colW)px")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            if let one {
                Text("Size: \(Int(-one.size))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            if let doc, doc.filtered != nil {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal.decrease.circle.fill")
                        .font(.system(size: 11))
                    Text("\(localization.tr("Filter active")) (\(doc.filtered?.count ?? 0))")
                        .font(.system(size: 11, weight: .medium))
                    Button {
                        workbench.runCommand("FILTERCLEAR")
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.plain)
                }
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(
                    Capsule()
                        .fill(Color.accentColor.opacity(0.12))
                )
            }

            if doc?.protection != nil {
                Label("Encrypted", systemImage: "lock.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            if workbench.agentServerRunning {
                Label("Agent", systemImage: "bolt.horizontal.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.green)
            }

            Spacer()

            // Right: Lobster Script / Workbench Status Message
            Text(workbench.statusMessage.isEmpty ? localization.tr("Ready") : workbench.statusMessage)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}
