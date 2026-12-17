import AppKit
import SwiftUI
import TreeSheetsCore
import TreeSheetsMetal

struct MainWindowView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    @Environment(\.colorScheme) private var colorScheme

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

                    UpdateNotificationBannerView(
                        workbench: workbench,
                        localization: localization
                    )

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
                            hoverStatusStore: workbench.hoverStatusStore,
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
        .onChange(of: colorScheme) { _, _ in
            workbench.handleSystemAppearanceDidChange()
        }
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

// MARK: - Herdr-Style Zero-Bridge Update Notification Banner

private struct UpdateNotificationBannerView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization

    var body: some View {
        switch workbench.updateState {
        case .available(let info) where workbench.dismissedUpdateVersion != info.version:
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(Color.accentColor)
                Text(
                    localization.tr("New version v%s is available!")
                        .replacingOccurrences(of: "%s", with: info.version)
                )
                .font(.system(size: 12, weight: .semibold))
                Text(
                    localization.tr("Current version: v%s (%a)")
                        .replacingOccurrences(of: "%s", with: AppUpdater.currentVersion)
                        .replacingOccurrences(of: "%a", with: AppUpdater.currentArch)
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                Spacer()
                if let notesURL = info.releaseNotesURL {
                    Button(localization.tr("Release Notes")) {
                        NSWorkspace.shared.open(notesURL)
                    }
                    .buttonStyle(.link)
                    .controlSize(.small)
                }
                Button(localization.tr("One-Click Update")) {
                    workbench.installAvailableUpdate()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button {
                    workbench.dismissUpdateBanner()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(localization.tr("Later"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.10))
            .overlay(alignment: .bottom) {
                Divider()
            }

        case .downloading(let message):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(message)
                    .font(.system(size: 12, weight: .medium))
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.08))
            .overlay(alignment: .bottom) {
                Divider()
            }

        default:
            EmptyView()
        }
    }
}

// MARK: - 1:1 `main.tsx` Status Bar (`StatusBar()` lines 111–149 & `style.css` lines 389–410)

private struct StatusBarView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    @ObservedObject var hoverStatusStore: HoverStatusStore
    var windowWidth: CGFloat = 1024

    var body: some View {
        let _ = workbench.revisionToken
        let _ = hoverStatusStore.selection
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

extension MainWindowView {
    @MainActor
    static func exerciseFindAndFormulaKeyboard(
        for workbench: WorkbenchState,
        args: [String: Any]
    ) async -> [String: Any] {
        let offWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        offWindow.isReleasedWhenClosed = false
        let previousMainWindow = workbench.mainWindow
        workbench.mainWindow = offWindow
        defer {
            workbench.mainWindow = previousMainWindow
            offWindow.close()
        }

        let hosting = NSHostingView(rootView: MainWindowView(workbench: workbench))
        hosting.frame = NSRect(x: 0, y: 0, width: 1100, height: 720)
        offWindow.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        try? await Task.sleep(nanoseconds: 30_000_000)
        hosting.layoutSubtreeIfNeeded()

        func pumpUI() async {
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 25_000_000)
            hosting.layoutSubtreeIfNeeded()
        }

        func typeIntoField(_ tf: PlainWorkbenchNSTextField, value: String) async {
            if tf.currentEditor() == nil {
                _ = offWindow.makeFirstResponder(tf)
            }
            tf.stringValue = value
            if let editor = tf.currentEditor() as? NSTextView {
                editor.string = value
            }
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: tf)
            await pumpUI()
        }

        func sendFieldCommand(_ tf: PlainWorkbenchNSTextField, selector: Selector) async -> Bool {
            if tf.currentEditor() == nil {
                _ = offWindow.makeFirstResponder(tf)
            }
            guard let editor = tf.currentEditor() as? NSTextView,
                  let del = tf.delegate else {
                return false
            }
            let handled = del.control?(tf, textView: editor, doCommandBy: selector) ?? false
            await pumpUI()
            return handled
        }

        var report: [String: Any] = [:]

        // 1. Open Replace bar (`REPLACE`), verify Tab / Shift+Tab between `#search` and `#replace`,
        // `Enter` (`SEARCHNEXT`), `Shift+Enter` (`insertLineBreak:` -> `SEARCHPREV`), and `Escape` (`closeFindBar` -> `MetalCanvasView` focused).
        workbench.runCommand("REPLACE")
        await pumpUI()
        if let searchTF = WorkbenchFocusHelper.findTextField(withIdentifier: "search", in: offWindow),
           let replaceTF = WorkbenchFocusHelper.findTextField(withIdentifier: "replace", in: offWindow) {
            report["replaceFocusedInitially"] = (replaceTF.currentEditor() != nil)
            _ = await sendFieldCommand(replaceTF, selector: #selector(NSResponder.insertBacktab(_:)))
            report["backtabMovedToSearch"] = (searchTF.currentEditor() != nil)

            if let query = args["searchQuery"] as? String {
                await typeIntoField(searchTF, value: query)
            }
            _ = await sendFieldCommand(searchTF, selector: #selector(NSResponder.insertNewline(_:)))
            report["pathAfterSearchEnter"] = workbench.activeDocument?.onePath?.map(String.init).joined(separator: ".") ?? ""

            _ = await sendFieldCommand(searchTF, selector: #selector(NSResponder.insertNewline(_:)))
            report["pathAfterSecondSearchEnter"] = workbench.activeDocument?.onePath?.map(String.init).joined(separator: ".") ?? ""

            _ = await sendFieldCommand(searchTF, selector: #selector(NSResponder.insertLineBreak(_:)))
            report["pathAfterSearchShiftEnter"] = workbench.activeDocument?.onePath?.map(String.init).joined(separator: ".") ?? ""

            _ = await sendFieldCommand(searchTF, selector: #selector(NSResponder.insertTab(_:)))
            report["tabMovedToReplace"] = (replaceTF.currentEditor() != nil)

            if let repText = args["replaceText"] as? String {
                await typeIntoField(replaceTF, value: repText)
                _ = await sendFieldCommand(replaceTF, selector: #selector(NSResponder.insertNewline(_:)))
                report["replacedOnEnter"] = true
            }

            _ = await sendFieldCommand(replaceTF, selector: #selector(NSResponder.cancelOperation(_:)))
            report["findClosedOnEscape"] = (workbench.findMode == nil)
            report["canvasFocusedAfterFindEscape"] = (offWindow.firstResponder is MetalCanvasView)
        }

        // 2. Open Format Inspector (`FORMAT`), test Formula Bar `Escape` revert (keeps inspector open + focuses canvas),
        // `Tab` (reverts unsubmitted draft + focuses canvas), and `Enter` (commits formula/text + focuses canvas).
        if !workbench.inspectorOpen {
            workbench.runCommand("FORMAT")
            await pumpUI()
        }
        if let formulaTF = WorkbenchFocusHelper.findTextField(withIdentifier: "formula", in: offWindow) {
            let originalText = workbench.activeDocument?.one?.text ?? ""
            await typeIntoField(formulaTF, value: "discard-on-escape")
            _ = await sendFieldCommand(formulaTF, selector: #selector(NSResponder.cancelOperation(_:)))
            report["textUnchangedAfterFormulaEscape"] = ((workbench.activeDocument?.one?.text ?? "") == originalText)
            report["inspectorStayedOpenAfterFormulaEscape"] = workbench.inspectorOpen
            report["canvasFocusedAfterFormulaEscape"] = (offWindow.firstResponder is MetalCanvasView)

            await typeIntoField(formulaTF, value: "discard-on-tab")
            _ = await sendFieldCommand(formulaTF, selector: #selector(NSResponder.insertTab(_:)))
            report["textUnchangedAfterFormulaTab"] = ((workbench.activeDocument?.one?.text ?? "") == originalText)
            report["canvasFocusedAfterFormulaTab"] = (offWindow.firstResponder is MetalCanvasView)

            if let commitVal = args["formulaCommit"] as? String {
                await typeIntoField(formulaTF, value: commitVal)
                _ = await sendFieldCommand(formulaTF, selector: #selector(NSResponder.insertNewline(_:)))
                report["committedFormulaText"] = workbench.activeDocument?.one?.text ?? ""
                report["committedFormulaType"] = Int(workbench.activeDocument?.one?.type ?? 0)
                report["canvasFocusedAfterFormulaEnter"] = (offWindow.firstResponder is MetalCanvasView)
            }
        }

        return report
    }

    @MainActor
    static func exerciseMicroUXAudit(
        for workbench: WorkbenchState,
        args: [String: Any]
    ) async -> [String: Any] {
        let offWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        offWindow.isReleasedWhenClosed = false
        let previousMainWindow = workbench.mainWindow
        workbench.mainWindow = offWindow
        defer {
            workbench.activeDialog = nil
            workbench.showPrintPreview = false
            workbench.mainWindow = previousMainWindow
            offWindow.close()
        }

        let hosting = NSHostingView(rootView: MainWindowView(workbench: workbench))
        hosting.frame = NSRect(x: 0, y: 0, width: 1120, height: 740)
        offWindow.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        try? await Task.sleep(nanoseconds: 35_000_000)
        hosting.layoutSubtreeIfNeeded()

        func pumpUI() async {
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 30_000_000)
            hosting.layoutSubtreeIfNeeded()
        }

        var report: [String: Any] = [:]

        // 1. Print Preview modal: Escape closes Print Preview & restores MetalCanvasView focus;
        //    stray typing behind Print Preview is blocked by `handleMonitoredKeyDown`!
        workbench.focusActiveCanvas()
        await pumpUI()
        let textBeforePreview = workbench.activeDocument?.one?.text ?? ""
        workbench.runCommand("PRINTPREVIEW")
        await pumpUI()
        report["printPreviewOpened"] = workbench.showPrintPreview
        // Simulate stray letter 'x' while canvas still/might be responder: monitor must swallow if canvas is responder
        if let canvas = WorkbenchFocusHelper.activeMetalCanvas(in: offWindow, activeDocumentID: workbench.activeDocument?.id) {
            _ = offWindow.makeFirstResponder(canvas)
        }
        if let strayEv = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: offWindow.windowNumber,
            context: nil,
            characters: "x",
            charactersIgnoringModifiers: "x",
            isARepeat: false,
            keyCode: 7
        ) {
            let passedThrough = TreeSheetsApplicationDelegate.handleMonitoredKeyDown(
                strayEv,
                workbench: workbench,
                mainWindow: offWindow
            )
            report["strayKeyBlockedDuringPrintPreview"] = (passedThrough == nil)
        }
        report["textUnchangedDuringPrintPreview"] = ((workbench.activeDocument?.one?.text ?? "") == textBeforePreview)

        if let escEv = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: offWindow.windowNumber,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: 53
        ) {
            let consumed = TreeSheetsApplicationDelegate.handleMonitoredKeyDown(
                escEv,
                workbench: workbench,
                mainWindow: offWindow
            )
            report["printPreviewEscapeConsumed"] = (consumed == nil)
        }
        await pumpUI()
        report["printPreviewClosedOnEscape"] = !workbench.showPrintPreview
        report["canvasFocusedAfterPrintPreviewEscape"] = (offWindow.firstResponder is MetalCanvasView)

        // 2. Dialogs (`NEW` rows/cols auto-sync, `RESIZEVIEW`, `IMGDIM`, `HYPERLINK`, `EDITNOTE`) open & restore canvas focus
        workbench.openGridSizePrompt(isSubgrid: false, initialRows: 10, initialColumns: 10)
        workbench.gridSizePromptDraft.updateRows("15")
        report["newDialogAutoSyncedCols"] = workbench.gridSizePromptDraft.columnsText
        workbench.gridSizePromptDraft.updateColumns("7")
        workbench.gridSizePromptDraft.updateRows("12")
        report["newDialogIndependentColsKept"] = workbench.gridSizePromptDraft.columnsText
        report["newDialogIndependentRows"] = workbench.gridSizePromptDraft.rowsText
        workbench.activeDialog = nil
        workbench.focusActiveCanvas()
        await pumpUI()
        report["canvasFocusedAfterNewCancel"] = (offWindow.firstResponder is MetalCanvasView)

        for cmd in ["RESIZEVIEW", "IMGDIM", "HYPERLINK", "EDITNOTE"] {
            workbench.runCommand(cmd)
            await pumpUI()
            report["dialogOpened_\(cmd)"] = workbench.activeDialog?.kindName ?? ""
            workbench.activeDialog = nil
            workbench.focusActiveCanvas()
            await pumpUI()
            report["canvasFocusedAfter_\(cmd)"] = (offWindow.firstResponder is MetalCanvasView)
        }

        // 3. Format Inspector: Image live metrics (`RESIZEVIEW` -> `Reset` -> `Remove`), custom color recursive apply,
        //    Symbol icon recursive insert (`lastIconName` + `lastPicture`), outside-click closes picker,
        //    and Formula Bar Escape reverts even if picker was open!
        workbench.inspectorOpen = true
        await pumpUI()

        if let doc = workbench.activeDocument, let path = doc.onePath {
            let beforeMetrics = workbench.photoMetrics(in: doc, at: path)
            report["photoShownBefore"] = beforeMetrics?.shownWidth ?? -1
            report["photoOriginalWidth"] = beforeMetrics?.pixelWidth ?? -1

            doc.resizePictureInView(toPixelWidth: 80)
            workbench.bumpRevision()
            await pumpUI()
            let afterResizeMetrics = workbench.photoMetrics(in: doc, at: path)
            report["photoShownAfterResize"] = afterResizeMetrics?.shownWidth ?? -1

            workbench.runCommand("IMAGESCN")
            await pumpUI()
            let afterResetMetrics = workbench.photoMetrics(in: doc, at: path)
            report["photoShownAfterReset"] = afterResetMetrics?.shownWidth ?? -1
        }

        // Formula bar Escape reverts even if an appearance picker was open
        workbench.activeInspectorPicker = .cell
        await pumpUI()
        if let formulaTF = WorkbenchFocusHelper.findTextField(withIdentifier: "formula", in: offWindow) {
            let orig = workbench.activeDocument?.one?.text ?? ""
            _ = offWindow.makeFirstResponder(formulaTF)
            formulaTF.stringValue = "unsaved-formula-draft"
            if let ed = formulaTF.currentEditor() as? NSTextView {
                ed.string = "unsaved-formula-draft"
                NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: formulaTF)
                await pumpUI()
                _ = formulaTF.delegate?.control?(formulaTF, textView: ed, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
                await pumpUI()
            }
            report["formulaRevertedEvenWithPickerOpen"] = ((workbench.activeDocument?.one?.text ?? "") == orig)
            report["pickerClosedWhenFormulaFocused"] = (workbench.activeInspectorPicker == nil)
            report["canvasFocusedAfterFormulaEscapeWithPicker"] = (offWindow.firstResponder is MetalCanvasView)
        }

        // Custom color prompt with `applyTarget` + `recursive: true` applies to cell + children!
        let customRed: UInt32 = 0x2233cc
        workbench.settings.customColor = customRed
        workbench.applyColor(customRed, target: .cell, recursive: true)
        await pumpUI()
        report["customColorAppliedToCell"] = (workbench.activeDocument?.one?.background == customRed)

        // Symbol icon recursive insert updates `lastIconName` and `lastPicture`
        let allIcons = AppResources.allNuvolaIconNames()
        if let firstIcon = allIcons.first {
            workbench.insertSymbolIcon(named: firstIcon, recursive: true)
            await pumpUI()
            report["lastIconUpdated"] = (workbench.settings.lastIconName == firstIcon)
            report["lastPicturePopulated"] = (workbench.lastPicture != nil)
        }

        // Canvas click closes open `activeInspectorPicker` (`FormatInspector.tsx:28-31`)
        workbench.activeInspectorPicker = .border
        await pumpUI()
        if let canvas = WorkbenchFocusHelper.activeMetalCanvas(in: offWindow, activeDocumentID: workbench.activeDocument?.id) {
            canvas.delegate?.canvasDidActivate(canvas.document)
        }
        await pumpUI()
        report["pickerClosedOnCanvasActivate"] = (workbench.activeInspectorPicker == nil)

        // Remove image (`IMAGER`) clears photo metrics
        workbench.runCommand("IMAGER")
        await pumpUI()
        if let doc = workbench.activeDocument, let path = doc.onePath {
            report["photoRemovedMetricsNil"] = (workbench.photoMetrics(in: doc, at: path) == nil)
        }

        _ = args
        return report
    }

    @MainActor
    static func exerciseFormulaAutocomplete(
        for workbench: WorkbenchState,
        args: [String: Any]
    ) async -> [String: Any] {
        let offWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        offWindow.isReleasedWhenClosed = false
        let previousMainWindow = workbench.mainWindow
        workbench.mainWindow = offWindow
        workbench.inspectorOpen = true
        defer {
            workbench.mainWindow = previousMainWindow
            offWindow.close()
        }

        let hosting = NSHostingView(rootView: MainWindowView(workbench: workbench))
        hosting.frame = NSRect(x: 0, y: 0, width: 1120, height: 740)
        offWindow.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        try? await Task.sleep(nanoseconds: 35_000_000)
        hosting.layoutSubtreeIfNeeded()

        func pumpUI() async {
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 30_000_000)
            hosting.layoutSubtreeIfNeeded()
        }

        var report: [String: Any] = [:]
        guard let formulaTF = WorkbenchFocusHelper.findTextField(withIdentifier: "formula", in: offWindow) else {
            report["foundFormulaField"] = false
            return report
        }
        report["foundFormulaField"] = true

        func focusAndSet(_ value: String, caret: Int? = nil) async -> NSTextView? {
            _ = offWindow.makeFirstResponder(formulaTF)
            await pumpUI()
            formulaTF.stringValue = value
            guard let ed = formulaTF.currentEditor() as? NSTextView else { return nil }
            ed.string = value
            let loc = caret ?? (value as NSString).length
            ed.setSelectedRange(NSRange(location: loc, length: 0))
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: formulaTF)
            await pumpUI()
            return ed
        }

        // 1. Type "=SU", press Down, then Tab -> accepts "=SUM(" preserving caret at 5 & keeping focus in formula bar
        if let ed = await focusAndSet("=SU") {
            let downHandled = formulaTF.delegate?.control?(formulaTF, textView: ed, doCommandBy: #selector(NSResponder.moveDown(_:))) ?? false
            await pumpUI()
            let tabHandled = formulaTF.delegate?.control?(formulaTF, textView: ed, doCommandBy: #selector(NSResponder.insertTab(_:))) ?? false
            await pumpUI()
            report["downHandled"] = downHandled
            report["tabHandled"] = tabHandled
            report["afterFirstTabText"] = formulaTF.stringValue
            report["afterFirstTabCaret"] = (formulaTF.currentEditor() as? NSTextView)?.selectedRange().location ?? -1
            report["stillInFormulaAfterTab"] = !(offWindow.firstResponder is MetalCanvasView)
        }

        // 2. Complete inside parens: "=SUM(Inc" + Tab -> "=SUM(Income)" with caret at 12
        if let ed = await focusAndSet("=SUM(Inc") {
            _ = formulaTF.delegate?.control?(formulaTF, textView: ed, doCommandBy: #selector(NSResponder.insertTab(_:)))
            await pumpUI()
            report["afterArgTabText"] = formulaTF.stringValue
            report["afterArgTabCaret"] = (formulaTF.currentEditor() as? NSTextView)?.selectedRange().location ?? -1
        }

        // 3. Two-stage Escape: "=S" -> 1st Esc dismisses suggestions ONLY (stays in formula bar with "=S"),
        //    2nd Esc reverts draft and focuses MetalCanvasView
        if let ed = await focusAndSet("=S") {
            _ = formulaTF.delegate?.control?(formulaTF, textView: ed, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
            await pumpUI()
            report["afterFirstEscText"] = formulaTF.stringValue
            report["canvasFocusedAfterFirstEsc"] = (offWindow.firstResponder is MetalCanvasView)
            if let ed2 = formulaTF.currentEditor() as? NSTextView {
                _ = formulaTF.delegate?.control?(formulaTF, textView: ed2, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
                await pumpUI()
            }
            report["canvasFocusedAfterSecondEsc"] = (offWindow.firstResponder is MetalCanvasView)
        }

        // 4. CJK IME composition (`hasMarkedText() == true`): Down/Tab/Escape MUST NOT be intercepted!
        if let ed = await focusAndSet("=S") {
            ed.setMarkedText("す", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            await pumpUI()
            let imeDown = formulaTF.delegate?.control?(formulaTF, textView: ed, doCommandBy: #selector(NSResponder.moveDown(_:))) ?? false
            let imeTab = formulaTF.delegate?.control?(formulaTF, textView: ed, doCommandBy: #selector(NSResponder.insertTab(_:))) ?? false
            let imeEsc = formulaTF.delegate?.control?(formulaTF, textView: ed, doCommandBy: #selector(NSResponder.cancelOperation(_:))) ?? false
            ed.unmarkText()
            report["imeHasMarkedTextBlocksIntercept"] = (!imeDown && !imeTab && !imeEsc)
        }

        // 5. Commit "=SUM(Income)" via Return -> cell gets formula & canvas regains focus
        if let ed = await focusAndSet("=SUM(Income)") {
            _ = formulaTF.delegate?.control?(formulaTF, textView: ed, doCommandBy: #selector(NSResponder.insertNewline(_:)))
            await pumpUI()
            report["committedText"] = workbench.activeDocument?.one?.text ?? ""
            report["committedType"] = Int(workbench.activeDocument?.one?.type ?? 0)
            report["canvasFocusedAfterCommit"] = (offWindow.firstResponder is MetalCanvasView)
        }

        _ = args
        return report
    }

    /// Live-window E2E audit for `CLEARSEARCH` & `CLEARREPLACE` (`upstream/src/document.h:2889-2899`):
    /// verifies that focusing search/replace fields and executing `CLEARSEARCH` / `CLEARREPLACE`
    /// clears the corresponding string AND restores `window.firstResponder` to `MetalCanvasView`.
    static func exerciseClearSearchReplaceFocus(
        for workbench: WorkbenchState
    ) async -> [String: Any] {
        let offWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1024, height: 680),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        offWindow.isReleasedWhenClosed = false
        let previousMainWindow = workbench.mainWindow
        let previousFindMode = workbench.findMode
        workbench.mainWindow = offWindow
        defer {
            workbench.findMode = previousFindMode
            workbench.mainWindow = previousMainWindow
            offWindow.close()
        }

        workbench.findMode = .replace
        workbench.updateSearch("Alpha")
        workbench.replaceText = "Omega"

        let hosting = NSHostingView(rootView: MainWindowView(workbench: workbench))
        hosting.frame = NSRect(x: 0, y: 0, width: 1024, height: 680)
        offWindow.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        try? await Task.sleep(nanoseconds: 40_000_000)
        hosting.layoutSubtreeIfNeeded()

        func pumpUI() async {
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 35_000_000)
            hosting.layoutSubtreeIfNeeded()
        }

        var report: [String: Any] = [:]

        // 1. Focus search field -> run CLEARSEARCH -> query empty & MetalCanvasView focused
        if let searchTF = WorkbenchFocusHelper.findTextField(withIdentifier: "search", in: offWindow) {
            _ = offWindow.makeFirstResponder(searchTF)
            await pumpUI()
            report["searchFieldFocusedBeforeClear"] = !(offWindow.firstResponder is MetalCanvasView)
            workbench.runCommand("CLEARSEARCH")
            await pumpUI()
            report["searchQueryAfterClear"] = workbench.settings.viewOptions.search
            report["canvasFocusedAfterClearSearch"] = (offWindow.firstResponder is MetalCanvasView)
        } else {
            report["searchFieldFound"] = false
        }

        // 2. Focus replace field -> run CLEARREPLACE -> replaceText empty & MetalCanvasView focused
        if let replaceTF = WorkbenchFocusHelper.findTextField(withIdentifier: "replace", in: offWindow) {
            _ = offWindow.makeFirstResponder(replaceTF)
            await pumpUI()
            report["replaceFieldFocusedBeforeClear"] = !(offWindow.firstResponder is MetalCanvasView)
            workbench.runCommand("CLEARREPLACE")
            await pumpUI()
            report["replaceTextAfterClear"] = workbench.replaceText
            report["canvasFocusedAfterClearReplace"] = (offWindow.firstResponder is MetalCanvasView)
        } else {
            report["replaceFieldFound"] = false
        }

        return report
    }
}
