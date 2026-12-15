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

        GeometryReader { geo in
            let windowWidth = max(320, geo.size.width)
            let overlayInspector = (windowWidth <= 720)

            ZStack {
                VStack(spacing: 0) {
                    if workbench.settings.showToolbar {
                        ToolbarView(
                            workbench: workbench,
                            localization: localization,
                            windowWidth: windowWidth
                        )
                    }

                    if workbench.findMode != nil {
                        FindBarView(
                            workbench: workbench,
                            localization: localization,
                            windowWidth: windowWidth
                        )
                    }

                    // Workspace (`style.css` lines 87, 155–157)
                    ZStack(alignment: .trailing) {
                        HStack(spacing: 0) {
                            SplitNotebookView(workbench: workbench, localization: localization)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)

                            if workbench.inspectorOpen && !overlayInspector {
                                FormatInspectorView(workbench: workbench, localization: localization)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if workbench.inspectorOpen && overlayInspector {
                            FormatInspectorView(workbench: workbench, localization: localization)
                                .frame(maxWidth: min(253, windowWidth * 0.85))
                                .shadow(color: Color.black.opacity(0.14), radius: 11, x: -2, y: 4)
                                .zIndex(5)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if workbench.settings.showStatusBar {
                        StatusBarView(
                            workbench: workbench,
                            localization: localization,
                            windowWidth: windowWidth
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(WorkbenchPalette.chrome)

                // In-window `<dialog class="print-preview">` modal + `#0005` backdrop (`style.css` lines 534–582)
                if workbench.showPrintPreview {
                    ZStack {
                        Color.black.opacity(0.333)
                            .ignoresSafeArea()
                            .contentShape(Rectangle())

                        PrintPreviewSheetView(
                            workbench: workbench,
                            localization: localization,
                            windowSize: geo.size
                        )
                    }
                    .zIndex(20)
                }
            }
        }
        .frame(minWidth: 380, minHeight: 360)
        .sheet(
            item: $workbench.activeDialog,
            onDismiss: {
                workbench.focusActiveCanvas()
            }
        ) { dialog in
            WorkbenchDialogSheetView(
                workbench: workbench,
                localization: localization,
                dialog: dialog
            )
        }
    }
}

// MARK: - 1:1 `main.tsx` Status Bar (`StatusBar()` lines 111–149 & `style.css` lines 389–410)

private struct StatusBarView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    var windowWidth: CGFloat = 1024

    var body: some View {
        let _ = workbench.revisionToken
        let doc = workbench.activeDocument
        let fields = workbench.statusBarFields(for: doc)

        HStack(spacing: 14) {
            // Field 0: `wb.status` (left, flex: 1) + active filter pill if filtered
            HStack(spacing: 8) {
                Text(fields[0])
                    .font(.system(size: 11))
                    .foregroundStyle(WorkbenchPalette.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let doc, doc.filtered != nil {
                    HStack(spacing: 4) {
                        Image(systemName: "line.3.horizontal.decrease.circle.fill")
                            .font(.system(size: 10))
                        Text("\(localization.tr("Filter active")) (\(doc.filtered?.count ?? 0))")
                            .font(.system(size: 10.5, weight: .medium))
                        Button {
                            workbench.runCommand("FILTEROFF")
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 9.5))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(localization.tr("Clear Filter"))
                    }
                    .foregroundStyle(WorkbenchPalette.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(
                        Capsule()
                            .fill(WorkbenchPalette.tint)
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Field 1: `Edited <LocaleDate> <LocaleTime>` (hidden at <= 560pt per `style.css` line 409)
            if windowWidth > 560, !fields[1].isEmpty {
                statusSpan(fields[1])
            }

            // Field 2: `Width <min>` or `Width <min>-<max>`
            if !fields[2].isEmpty {
                statusSpan(fields[2])
            }

            // Field 3: `Size <min>` or `Size <min>-<max>`
            if !fields[3].isEmpty {
                statusSpan(fields[3])
            }

            // Field 4: `<N> characters` or `<w * h> cells`
            if !fields[4].isEmpty {
                statusSpan(fields[4])
            }
        }
        .padding(.horizontal, 11)
        .frame(height: 23)
        .background(WorkbenchPalette.chrome)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(WorkbenchPalette.line)
                .frame(height: 1)
        }
    }

    private func statusSpan(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(WorkbenchPalette.secondary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }
}
