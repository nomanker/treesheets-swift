import AppKit
import SwiftUI
import UniformTypeIdentifiers
import TreeSheetsCore
import TreeSheetsMetal

/// AppKit sheet first-responder helper matching `Dialog.tsx` lines 29–31:
/// Automatically focuses the first editable input in a presented sheet and selects all of its initial text
/// so typing immediately replaces the default value (e.g. `⌘N` -> type `15` + `Enter` -> `15×15` sheet).
@MainActor
enum DialogSheetFocusHelper {
    private static func findFirstEditableInput(in view: NSView) -> NSView? {
        if let tf = view as? NSTextField, tf.isEditable, !tf.isHidden, tf.isEnabled {
            return tf
        }
        if let tv = view as? NSTextView, tv.isEditable, !tv.isHidden {
            return tv
        }
        for sub in view.subviews {
            if let found = findFirstEditableInput(in: sub) {
                return found
            }
        }
        return nil
    }

    static func focusAndSelectFirstInput(in parentWindow: NSWindow?, accessibilityTitle: String? = nil) {
        let sheetWindow = parentWindow?.attachedSheet ?? NSApp.keyWindow
        guard let win = sheetWindow, let contentView = win.contentView else { return }

        if let accessibilityTitle, !accessibilityTitle.isEmpty {
            if win !== parentWindow {
                win.title = accessibilityTitle
                win.setAccessibilityTitle(accessibilityTitle)
                win.setAccessibilityLabel(accessibilityTitle)
            }
            contentView.setAccessibilityLabel(accessibilityTitle)
        }

        if !(win.firstResponder is NSTextView),
           let firstInput = findFirstEditableInput(in: contentView) {
            win.makeFirstResponder(firstInput)
        }
        if let fieldEditor = win.firstResponder as? NSTextView, fieldEditor.isEditable {
            fieldEditor.selectAll(nil)
        }
    }
}

struct WorkbenchDialogSheetView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    let dialog: WorkbenchDialog

    private enum DialogFocusField: Hashable {
        case primary
        case secondary
    }

    @FocusState private var focusedField: DialogFocusField?

    @State private var passwordInput: String = ""
    @State private var confirmPasswordInput: String = ""
    @State private var textFieldInput: String = ""
    @State private var secondaryTextInput: String = ""
    @State private var internalLinkToggle: Bool = false
    @State private var noteText: String = ""
    @State private var intValue1: Int = 12
    @State private var selectedPaper: PrintPaperSize = .a4
    @State private var landscapeToggle: Bool = false
    @State private var marginText: String = "0"
    @State private var printScaleText: String = "0"
    @State private var printHorizontalPagesValue: Int = 1
    @State private var printVerticalPagesValue: Int = 1
    @State private var selectedTag: String = ""
    @State private var selectedFilterTags: Set<String> = []
    @State private var selectedExampleNames: Set<String> = []
    @State private var selectedListValue: String = ""
    @State private var shortcutCommandID: String = "NEW"
    @State private var shortcutKeyInput: String = ""
    @State private var isRecordingKeystroke: Bool = false
    @State private var keyRecorderMonitor: Any? = nil
    @State private var colorSelection: Color = .white
    @State private var prefCursorColor: Color = .green
    @State private var prefHoverShadowColor: Color = .gray
    @State private var prefSearchColor: Color = .red
    @State private var prefLinkColor: Color = .blue
    @State private var prefOperationColor: Color = .red
    @State private var prefVarAssignColor: Color = .blue
    @State private var prefVarReadColor: Color = .blue
    @State private var prefViewColor: Color = .green
    @State private var prefCustomColor: Color = .white
    @State private var scriptCode: String = ""
    @State private var pluginFilterQuery: String = ""
    @State private var pluginFilterCategory: PluginManagerFilterCategory = .all
    @State private var showNewPluginCreator: Bool = false
    @State private var newPluginKind: UserPluginKind = .transition
    @State private var newPluginDisplayName: String = ""
    @State private var newPluginID: String = ""
    @State private var newPluginIDEditedManually: Bool = false
    @State private var newPluginDescription: String = ""
    @State private var newPluginValidationError: String = ""
    @State private var editingThemePluginID: String? = nil
    @State private var themeEditCursorColor: Color = .green
    @State private var themeEditHoverShadowColor: Color = .gray
    @State private var themeEditSearchColor: Color = .red
    @State private var themeEditLinkColor: Color = .blue
    @State private var themeEditOperationColor: Color = .red
    @State private var themeEditVarAssignColor: Color = .blue
    @State private var themeEditVarReadColor: Color = .blue
    @State private var themeEditViewColor: Color = .green
    @State private var themeEditCustomColor: Color = .white
    @State private var themeEditError: String = ""
    @State private var editingTransitionPluginID: String? = nil
    @State private var transitionEditDisplayName: String = ""
    @State private var transitionEditDuration: Double = 0.30
    @State private var transitionEditBasePreset: String = SmoothCameraZoomTransitionPlugin.pluginID
    @State private var transitionEditRespectsReduceMotion: Bool = true
    @State private var transitionEditError: String = ""
    @State private var showTransitionShaderEditor: Bool = false
    @State private var transitionShaderSourceDraft: String = ""
    @State private var transitionShaderEntryPoint: String = ""
    @State private var transitionShaderCompileError: String? = nil
    @State private var transitionShaderStatusError: String = ""
    @State private var editingScriptPluginID: String? = nil
    @State private var scriptEditDisplayName: String = ""
    @State private var scriptEditDescription: String = ""
    @State private var scriptEditAuthor: String = ""
    @State private var scriptEditVersion: String = ""
    @State private var scriptEditError: String = ""
    @State private var showScriptSourceEditor: Bool = false
    @State private var scriptSourceDraft: String = ""
    @State private var scriptSourceStatusError: String = ""
    @State private var quickJumpQuery: String = ""
    @State private var quickJumpSelectedIndex: Int = 0
    @State private var errorBanner: String = ""
    @State private var isRunningScript: Bool = false

    static func pluginMatchesFilter(query: String, fields: [String]) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return fields.contains { !$0.isEmpty && $0.localizedCaseInsensitiveContains(trimmed) }
    }

    private var isOpenEncryptedDialog: Bool {
        if case .openEncryptedPassword = dialog { return true }
        return false
    }

    private var activeEncryptedErrorBanner: String {
        !workbench.encryptedDialogErrorMessage.isEmpty ? workbench.encryptedDialogErrorMessage : errorBanner
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            dialogBody

            if !isOpenEncryptedDialog && !errorBanner.isEmpty {
                Text(errorBanner)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
            }
        }
        .padding(20)
        .frame(minWidth: minDialogWidth)
        .foregroundStyle(WorkbenchPalette.text)
        .background(WorkbenchPalette.surface)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityLabel(dialog.accessibilityTitle(using: localization))
        .onAppear {
            initializeFields()
            scheduleInitialFocusAndSelectAll()
        }
        .onDisappear {
            stopRecordingKeystroke()
        }
        .onKeyPress(.escape) {
            if isRecordingKeystroke {
                stopRecordingKeystroke()
                return .handled
            }
            closeSheet(wasCancelled: true)
            return .handled
        }
        .onExitCommand {
            if isRecordingKeystroke {
                stopRecordingKeystroke()
            } else {
                closeSheet(wasCancelled: true)
            }
        }
    }

    private var minDialogWidth: CGFloat {
        switch dialog {
        case .lobsterScriptRunner: return 680
        case .pluginManager: return 740
        case .quickJump: return 540
        case .customizeShortcuts: return 460
        case .editNote: return 440
        case .about: return 440
        case .checkUpdates: return 420
        case .colorsPreferences: return 400
        default: return 380
        }
    }

    private func scheduleInitialFocusAndSelectAll() {
        focusedField = .primary
        let parentWin = workbench.mainWindow
        let dialogTitle = dialog.accessibilityTitle(using: localization)
        DispatchQueue.main.async {
            DialogSheetFocusHelper.focusAndSelectFirstInput(in: parentWin, accessibilityTitle: dialogTitle)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            DialogSheetFocusHelper.focusAndSelectFirstInput(in: parentWin, accessibilityTitle: dialogTitle)
        }
    }

    private func closeSheet(wasCancelled: Bool = false) {
        stopRecordingKeystroke()
        if wasCancelled, case .openEncryptedPassword = dialog {
            _ = workbench.cancelPendingEncryptedDialog()
            workbench.focusActiveCanvas()
            return
        }
        if wasCancelled, case .gridSizePrompt(let isSubgrid) = dialog {
            workbench.cancelGridSizePrompt(isSubgrid: isSubgrid)
            workbench.focusActiveCanvas()
            return
        }
        if wasCancelled, case .lobsterScriptRunner = dialog {
            // `upstream/src/tsframe.h:1728`: persist drafted script code even on Cancel/Close.
            workbench.cancelLobsterScriptEditor(code: scriptCode)
            workbench.focusActiveCanvas()
            return
        }
        if wasCancelled, case .setPassword = dialog {
            // `upstream/src/document.h:2519, 2526`: emit localized `"Password unchanged."` without dirtying.
            workbench.cancelSetPasswordDialog()
            workbench.focusActiveCanvas()
            return
        }
        if wasCancelled, case .filterByTag = dialog {
            workbench.cancelFilterByTagsDialog()
            workbench.focusActiveCanvas()
            return
        }
        if wasCancelled, case .customizeShortcuts = dialog {
            // `upstream/src/document.h:3005`: emit localized `"Keybinding cancelled."`.
            workbench.cancelCustomizeShortcuts()
            workbench.focusActiveCanvas()
            return
        }
        if wasCancelled, case .fontPrompt = dialog {
            // `upstream/src/document.h:2715-2734`: cancel leaves font unchanged with zero dirty/redraw thrash.
            workbench.cancelFontDialog()
            workbench.focusActiveCanvas()
            return
        }
        workbench.encryptedDialogErrorMessage = ""
        workbench.activeDialog = nil
        workbench.focusActiveCanvas()
    }

    private func initializeFields() {
        errorBanner = ""
        switch dialog {
        case .openEncryptedPassword:
            passwordInput = ""
        case .setPassword:
            passwordInput = ""
            confirmPasswordInput = ""
        case .editHyperlink(let target, let isInternal):
            textFieldInput = target
            internalLinkToggle = isInternal
            workbench.hyperlinkDialogDraft.reset(target: target, internalLink: isInternal)
        case .editNote(let initialNote):
            noteText = initialNote
        case .resizeImageInView(let currentW, _, _):
            textFieldInput = "\(currentW)"
        case .scaleOrResampleImage(_, let initialVal):
            textFieldInput = "\(initialVal)"
        case .filterDateRange(let from, let to):
            textFieldInput = from
            secondaryTextInput = to
        case .filterByTag(let tags, let preselected):
            selectedTag = preselected.first ?? tags.first ?? ""
            selectedFilterTags = Set(preselected).intersection(Set(tags))
        case .applyTagPrompt(let tags):
            selectedTag = tags.first ?? ""
        case .gridSizePrompt:
            if workbench.gridSizePromptDraft.rowsText.isEmpty || workbench.gridSizePromptDraft.columnsText.isEmpty {
                workbench.gridSizePromptDraft.reset(rows: 10, columns: 10)
            }
        case .pageSetup(let settings):
            selectedPaper = settings.paper
            landscapeToggle = settings.landscape
            marginText = String(format: "%.0f", settings.marginMM)
            printScaleText = String(format: "%.0f", settings.scaleWidthPixels)
            printHorizontalPagesValue = settings.effectiveHorizontalPages
            printVerticalPagesValue = settings.effectiveVerticalPages
        case .numberPrompt(_, let val):
            textFieldInput = "\(val)"
        case .backgroundColorPrompt(let current):
            colorSelection = FormatInspectorView.swiftUIColor(from: current)
        case .colorsPreferences:
            loadColorPreferences(ColorPreferencesDraft(from: workbench.settings))
        case .customColorPrompt(let current, _, _):
            colorSelection = FormatInspectorView.swiftUIColor(from: current)
        case .fontPrompt(let isFixed):
            textFieldInput = isFixed ? workbench.settings.viewOptions.fixedFont : workbench.settings.viewOptions.font
            intValue1 = Int(workbench.settings.viewOptions.baseSize.rounded())
        case .languagePrompt(let currentPreference):
            let options = localization.supportedLanguageOptions().map(\.code)
            if options.contains(currentPreference) {
                selectedListValue = currentPreference
            } else {
                let resolved = AppLocalization.resolveCatalogCode(preference: currentPreference)
                selectedListValue = currentPreference.isEmpty ? "" : (options.contains(resolved) ? resolved : "en")
            }
        case .customizeShortcuts(let initialCommandID):
            let commands = AppMenuController.customizableCommands(
                localization: localization,
                scriptPlugins: workbench.enabledScriptPlugins,
                transitionPlugins: HierarchyTransitionRegistry.shared.allPlugins,
                themePlugins: workbench.allThemePlugins
            )
            let requested = initialCommandID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let targetCmd: String
            if let requested, !requested.isEmpty, commands.contains(where: { $0.id == requested }) {
                targetCmd = requested
            } else {
                targetCmd = "NEW"
            }
            shortcutCommandID = targetCmd
            shortcutKeyInput = workbench.effectiveShortcut(for: targetCmd)
        case .removeFromList(_, let items):
            selectedListValue = items.first ?? ""
        case .saveTemplateNamePrompt(let suggestedName):
            textFieldInput = suggestedName
        case .openExamplePicker:
            let examples = AppResources.allExampleNames()
            let defaultPick = examples.contains("todo_calendar.cts") ? "todo_calendar.cts" : (examples.first ?? "")
            selectedListValue = defaultPick
            selectedExampleNames = defaultPick.isEmpty ? [] : [defaultPick]
        case .lobsterScriptRunner(let initialCode, let initialFile):
            scriptCode = initialCode
            if workbench.lobsterScriptEditorDraft.code != initialCode || workbench.lobsterScriptEditorDraft.scriptFile != initialFile {
                workbench.lobsterScriptEditorDraft = WorkbenchState.LobsterScriptEditorDraft(
                    code: initialCode,
                    scriptFile: initialFile,
                    errorMessage: ""
                )
            }
        case .pluginManager:
            pluginFilterQuery = ""
            pluginFilterCategory = .all
            editingThemePluginID = nil
            themeEditError = ""
            editingTransitionPluginID = nil
            transitionEditError = ""
            resetInlineTransitionShaderEditorState()
            editingScriptPluginID = nil
            scriptEditError = ""
            resetInlineScriptSourceEditorState()
            resetNewPluginCreator(collapse: true)
        case .quickJump(let initialQuery):
            quickJumpQuery = initialQuery
            quickJumpSelectedIndex = defaultQuickJumpSelectionIndex(for: workbench.activeDocument, query: initialQuery)
        case .dirtyReloadConflict, .about, .checkUpdates:
            break
        }
    }

    @ViewBuilder
    private var dialogBody: some View {
        switch dialog {
        case .openEncryptedPassword(let fileURL, _, _, _, _, _, _):
            Text(localization.tr("Password"))
                .font(.headline)
            Text(localization.tr("Enter the password for %s").replacingOccurrences(of: "%s", with: fileURL.lastPathComponent))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            SecureField(localization.tr("Password"), text: $passwordInput)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .primary)
                .onSubmit {
                    submitOpenEncrypted()
                }
            if !activeEncryptedErrorBanner.isEmpty {
                Text(activeEncryptedErrorBanner)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            dialogButtons(primaryTitle: localization.tr("OK")) {
                submitOpenEncrypted()
            }

        case .setPassword:
            Text(localization.tr("Set Password…"))
                .font(.headline)
            Text(localization.tr("An empty password removes password protection."))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            SecureField(localization.tr("Password"), text: $passwordInput)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .primary)
                .onSubmit { focusedField = .secondary }
            SecureField(localization.tr("Confirm password"), text: $confirmPasswordInput)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .secondary)
                .onSubmit { submitSetPassword() }
            dialogButtons(primaryTitle: localization.tr("Apply")) {
                submitSetPassword()
            }

        case .editHyperlink:
            Text(localization.tr("Edit Hyperlink…"))
                .font(.headline)
            TextField(localization.tr("Empty to remove the link"), text: $textFieldInput)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .primary)
                .onChange(of: textFieldInput) { _, newValue in
                    // `upstream/src/document.h:3903-3908`: A pasted or typed URL is meant as one, not as the text of a cell.
                    workbench.hyperlinkDialogDraft.updateTarget(newValue)
                    if TreeSheetsRichText.isURL(newValue.trimmingCharacters(in: .whitespacesAndNewlines)) {
                        internalLinkToggle = false
                    }
                }
                .onSubmit { submitEditHyperlink() }
            Picker(localization.tr("Link Type"), selection: $internalLinkToggle) {
                Text(localization.tr("External URL or File")).tag(false)
                Text(localization.tr("Internal Cell Title")).tag(true)
            }
            .pickerStyle(.segmented)
            .onChange(of: internalLinkToggle) { _, newValue in
                workbench.hyperlinkDialogDraft.internalLink = newValue
            }

            HStack {
                Button(localization.tr("Remove Link"), role: .destructive) {
                    _ = try? workbench.commitHyperlink(target: "", internalLink: false)
                    closeSheet()
                }
                Spacer()
                Button(localization.tr("Cancel"), role: .cancel) { closeSheet(wasCancelled: true) }
                    .keyboardShortcut(.cancelAction)
                Button(localization.tr("Apply")) {
                    submitEditHyperlink()
                }
                .keyboardShortcut(.defaultAction)
            }

        case .editNote:
            Text(localization.tr("Edit Note…"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            TextEditor(text: $noteText)
                .font(.system(size: 12.5))
                .frame(minHeight: 150)
                .accessibilityLabel(localization.tr("Note"))
                .focused($focusedField, equals: .primary)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.primary.opacity(0.15), lineWidth: 1)
                )
            dialogButtons(primaryTitle: localization.tr("Apply")) {
                do {
                    try workbench.activeDocument?.setNote(noteText)
                    workbench.bumpRevision()
                    closeSheet()
                } catch {
                    errorBanner = error.localizedDescription
                }
            }

        case .resizeImageInView(_, let minW, let maxW):
            Text(localization.tr("Resize in this view…"))
                .font(.headline)
            Text("\(localization.tr("Width (px)")) (\(minW) – \(maxW))")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextField(localization.tr("Width (px)"), text: $textFieldInput)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .primary)
                .onSubmit { submitResizeImageInView(minW: minW, maxW: maxW) }
            dialogButtons(primaryTitle: localization.tr("Apply")) {
                submitResizeImageInView(minW: minW, maxW: maxW)
            }

        case .scaleOrResampleImage(let mode, _):
            Text(localization.tr(mode.titleKey))
                .font(.headline)
            Text(localization.tr(mode.promptKey))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextField(localization.tr(mode.fieldLabelKey), text: $textFieldInput)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .primary)
                .onSubmit { submitScaleOrResample(mode: mode) }
            dialogButtons(primaryTitle: localization.tr("Apply")) {
                submitScaleOrResample(mode: mode)
            }

        case .filterDateRange:
            Text(localization.tr("Filter by Date Range…"))
                .font(.headline)
            TextField(localization.tr("From (YYYY-MM-DD)"), text: $textFieldInput)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .primary)
                .onSubmit { submitFilterDateRange() }
            TextField(localization.tr("To (YYYY-MM-DD)"), text: $secondaryTextInput)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .secondary)
                .onSubmit { submitFilterDateRange() }
            dialogButtons(primaryTitle: localization.tr("Apply")) {
                submitFilterDateRange()
            }

        case .filterByTag(let tags, _):
            Text(localization.tr("Filter by tags"))
                .font(.headline)
            Text(localization.tr("Show cells with any of these tags:"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(tags, id: \.self) { t in
                        Toggle(t, isOn: Binding(
                            get: { selectedFilterTags.contains(t) },
                            set: { on in
                                if on {
                                    selectedFilterTags.insert(t)
                                } else {
                                    selectedFilterTags.remove(t)
                                }
                            }
                        ))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 180)
            dialogButtons(primaryTitle: localization.tr("Apply")) {
                guard let doc = workbench.activeDocument else { closeSheet(); return }
                do {
                    _ = try workbench.applyFilterByTagsDialog(selectedTags: selectedFilterTags, for: doc)
                    closeSheet()
                } catch {
                    errorBanner = localization.tr(error.localizedDescription)
                }
            }

        case .applyTagPrompt(let tags):
            Text(localization.tr("Apply Tag…"))
                .font(.headline)
            Picker(localization.tr("Tags"), selection: $selectedTag) {
                ForEach(tags, id: \.self) { t in
                    Text(t).tag(t)
                }
            }
            dialogButtons(primaryTitle: localization.tr("Apply")) {
                guard let doc = workbench.activeDocument else { closeSheet(); return }
                do {
                    try workbench.applyTagToSelection(selectedTag, in: doc)
                    workbench.syncLinkedViews(from: doc)
                    workbench.bumpRevision()
                    closeSheet()
                } catch {
                    errorBanner = error.localizedDescription
                }
            }

        case .gridSizePrompt(let isSubgrid):
            Text(isSubgrid ? localization.tr("New subgrid") : localization.tr("New Sheet"))
                .font(.headline)
            Text(
                isSubgrid
                    ? localization.tr("What subgrid size would you like to start with?")
                    : localization.tr("What size grid would you like to start with?")
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)

            // Field 1: `Rows:` (first & auto-selected on open; editing `rows` auto-syncs `columns` while `columns` hasn't been manually edited — `Dialog.tsx` lines 54–62)
            HStack(spacing: 8) {
                Text(localization.tr("Rows:"))
                    .frame(width: 84, alignment: .leading)
                TextField(
                    "10",
                    text: Binding(
                        get: { workbench.gridSizePromptDraft.rowsText },
                        set: { next in
                            workbench.gridSizePromptDraft.updateRows(next)
                        }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .primary)
                .onSubmit { submitGridSize(isSubgrid: isSubgrid) }

                Stepper(
                    "",
                    value: Binding(
                        get: {
                            max(
                                GridSizePromptState.minDimension,
                                min(GridSizePromptState.maxDimension, Int(workbench.gridSizePromptDraft.rowsText) ?? 10)
                            )
                        },
                        set: { next in
                            workbench.gridSizePromptDraft.updateRows("\(next)")
                        }
                    ),
                    in: GridSizePromptState.minDimension...GridSizePromptState.maxDimension
                )
                .labelsHidden()
            }

            // Field 2: `Columns:` (editing `columns` independently breaks row->column auto-sync — `Dialog.tsx` line 60)
            HStack(spacing: 8) {
                Text(localization.tr("Columns:"))
                    .frame(width: 84, alignment: .leading)
                TextField(
                    "10",
                    text: Binding(
                        get: { workbench.gridSizePromptDraft.columnsText },
                        set: { next in
                            workbench.gridSizePromptDraft.updateColumns(next)
                        }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .secondary)
                .onSubmit { submitGridSize(isSubgrid: isSubgrid) }

                Stepper(
                    "",
                    value: Binding(
                        get: {
                            max(
                                GridSizePromptState.minDimension,
                                min(GridSizePromptState.maxDimension, Int(workbench.gridSizePromptDraft.columnsText) ?? 10)
                            )
                        },
                        set: { next in
                            workbench.gridSizePromptDraft.updateColumns("\(next)")
                        }
                    ),
                    in: GridSizePromptState.minDimension...GridSizePromptState.maxDimension
                )
                .labelsHidden()
            }

            dialogButtons(primaryTitle: localization.tr("OK")) {
                submitGridSize(isSubgrid: isSubgrid)
            }

        case .pageSetup:
            Text(localization.tr("Page setup"))
                .font(.headline)
            Picker(localization.tr("Paper size"), selection: $selectedPaper) {
                ForEach(PrintPaperSize.allCases, id: \.self) { paper in
                    Text(paper.rawValue).tag(paper)
                }
            }
            Picker(localization.tr("Orientation"), selection: $landscapeToggle) {
                Text(localization.tr("Portrait")).tag(false)
                Text(localization.tr("Landscape")).tag(true)
            }
            .pickerStyle(.segmented)
            TextField(localization.tr("Margins (mm)"), text: $marginText)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .primary)
                .onSubmit { submitPageSetup() }
            TextField(localization.tr("Print scale width (px, 0 = auto fit)"), text: $printScaleText)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .secondary)
                .onSubmit { submitPageSetup() }
            HStack(spacing: 12) {
                Stepper(
                    "\(localization.tr("Pages wide")): \(printHorizontalPagesValue)",
                    value: $printHorizontalPagesValue,
                    in: 1...10
                )
                Stepper(
                    "\(localization.tr("Pages tall")): \(printVerticalPagesValue)",
                    value: $printVerticalPagesValue,
                    in: 1...10
                )
            }
            dialogButtons(primaryTitle: localization.tr("Apply")) {
                submitPageSetup()
            }

        case .numberPrompt(let kind, _):
            Text(kind == .defaultColumnWidth ? localization.tr("Default Column Width…") : localization.tr("Set Print Scale"))
                .font(.headline)
            if kind == .printScaleWidth {
                Text(localization.tr("How many pixels wide should a page be? (0 for auto fit)"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            TextField(kind == .printScaleWidth ? localization.tr("scale:") : "", text: $textFieldInput)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .primary)
                .onSubmit { submitNumberPrompt(kind: kind) }
            dialogButtons(primaryTitle: localization.tr("Apply")) {
                submitNumberPrompt(kind: kind)
            }

        case .backgroundColorPrompt:
            Text(localization.tr("Document Background Color…"))
                .font(.headline)
            ColorPicker(localization.tr("Custom color"), selection: $colorSelection, supportsOpacity: false)
            dialogButtons(primaryTitle: localization.tr("Apply")) {
                if let doc = workbench.activeDocument {
                    let native = FormatInspectorView.nativeColor(from: colorSelection)
                    workbench.applyDocumentBackgroundColor(native, to: doc)
                }
                closeSheet()
            }

        case .colorsPreferences:
            // Full 9-color dialog matching `ColorsDialog` (`upstream/src/wxtools.h:474-505`, `system.h:104-114`).
            Text(localization.tr("Colors"))
                .font(.headline)
            VStack(alignment: .leading, spacing: 8) {
                colorPreferenceRow(localization.tr("Cursor"), selection: $prefCursorColor)
                colorPreferenceRow(localization.tr("Hover shadow"), selection: $prefHoverShadowColor)
                colorPreferenceRow(localization.tr("Search results"), selection: $prefSearchColor)
                colorPreferenceRow(localization.tr("Links"), selection: $prefLinkColor)
                colorPreferenceRow(localization.tr("Operations"), selection: $prefOperationColor)
                colorPreferenceRow(localization.tr("Variable assignments"), selection: $prefVarAssignColor)
                colorPreferenceRow(localization.tr("Variable reads"), selection: $prefVarReadColor)
                colorPreferenceRow(localization.tr("Views"), selection: $prefViewColor)
                colorPreferenceRow(localization.tr("Custom dropdown color"), selection: $prefCustomColor)
            }
            HStack {
                Button(localization.tr("Defaults")) {
                    loadColorPreferences(.defaults)
                }
                Spacer()
                Button(localization.tr("Cancel")) {
                    closeSheet(wasCancelled: true)
                }
                .keyboardShortcut(.cancelAction)
                Button(localization.tr("OK")) {
                    let draft = ColorPreferencesDraft(
                        cursorColor: FormatInspectorView.nativeColor(from: prefCursorColor),
                        hoverShadowColor: FormatInspectorView.nativeColor(from: prefHoverShadowColor),
                        searchColor: FormatInspectorView.nativeColor(from: prefSearchColor),
                        linkColor: FormatInspectorView.nativeColor(from: prefLinkColor),
                        operationColor: FormatInspectorView.nativeColor(from: prefOperationColor),
                        varAssignColor: FormatInspectorView.nativeColor(from: prefVarAssignColor),
                        varReadColor: FormatInspectorView.nativeColor(from: prefVarReadColor),
                        viewColor: FormatInspectorView.nativeColor(from: prefViewColor),
                        customColor: FormatInspectorView.nativeColor(from: prefCustomColor)
                    )
                    workbench.applyColorPreferences(draft)
                    closeSheet()
                }
                .keyboardShortcut(.defaultAction)
            }

        case .customColorPrompt(_, let applyTarget, let recursive):
            Text(localization.tr("Colors…"))
                .font(.headline)
            ColorPicker(localization.tr("Custom color"), selection: $colorSelection, supportsOpacity: false)
            dialogButtons(primaryTitle: localization.tr("Apply")) {
                let chosen = FormatInspectorView.nativeColor(from: colorSelection)
                workbench.settings.customColor = chosen
                if let applyTarget {
                    workbench.applyColor(chosen, target: applyTarget, recursive: recursive)
                } else {
                    workbench.savePreferences()
                    workbench.bumpRevision()
                }
                closeSheet()
            }

        case .fontPrompt(let isFixed):
            Text(isFixed ? localization.tr("Typewriter Font…") : localization.tr("Font…"))
                .font(.headline)
            TextField(localization.tr("Font"), text: $textFieldInput)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .primary)
                .onSubmit { submitFontPrompt(isFixed: isFixed) }
            Stepper(
                "\(localization.tr("Size")): \(intValue1)",
                value: $intValue1,
                in: TreeSheetsConstants.minDefaultTextSize...TreeSheetsConstants.maxDefaultTextSize
            )
            dialogButtons(primaryTitle: localization.tr("Apply")) {
                submitFontPrompt(isFixed: isFixed)
            }

        case .languagePrompt:
            let langOptions = localization.supportedLanguageOptions()
            Text(localization.tr("Change language..."))
                .font(.headline)
            Picker(localization.tr("Language"), selection: $selectedListValue) {
                ForEach(langOptions, id: \.code) { opt in
                    Text(opt.label).tag(opt.code)
                }
            }
            dialogButtons(primaryTitle: localization.tr("OK")) {
                do {
                    try localization.trySetLanguage(selectedListValue)
                    workbench.settings.languagePreference = selectedListValue
                    workbench.savePreferences()
                    workbench.bumpRevision()
                    closeSheet()
                } catch {
                    errorBanner = error.localizedDescription
                }
            }

        case .customizeShortcuts:
            let commands = AppMenuController.customizableCommands(
                localization: localization,
                scriptPlugins: workbench.enabledScriptPlugins,
                transitionPlugins: HierarchyTransitionRegistry.shared.allPlugins,
                themePlugins: workbench.allThemePlugins
            )
            Text(localization.tr("Customize Shortcuts…"))
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(localization.tr("Keymap Preset"))
                        .font(.subheadline.weight(.medium))
                    Picker("", selection: Binding<KeymapPreset>(
                        get: { workbench.settings.keymapPreset },
                        set: { nextPreset in
                            workbench.setKeymapPreset(nextPreset)
                            shortcutKeyInput = workbench.effectiveShortcut(for: shortcutCommandID)
                        }
                    )) {
                        Text(localization.tr(KeymapPreset.macbookModern.localizationKey))
                            .tag(KeymapPreset.macbookModern)
                        Text(localization.tr(KeymapPreset.classic.localizationKey))
                            .tag(KeymapPreset.classic)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                Text(localization.tr(workbench.settings.keymapPreset.descriptionKey))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button(localization.tr("MacBook Modern Tutorial")) {
                        closeSheet()
                        _ = workbench.openMacBookModernTutorial()
                    }
                    .controlSize(.small)
                    Button(localization.tr("Shortcut Cheat Sheet")) {
                        closeSheet()
                        _ = workbench.openShortcutCheatSheet()
                    }
                    .controlSize(.small)
                }
            }
            .padding(8)
            .background(Color.secondary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Picker(localization.tr("Command"), selection: $shortcutCommandID) {
                ForEach(commands, id: \.id) { entry in
                    let current = workbench.effectiveShortcut(for: entry.id)
                    let suffix = current.isEmpty ? "" : " (\(ShortcutManager.displayString(for: current)))"
                    Text("\(entry.title)\(suffix)").tag(entry.id)
                }
            }
            .onChange(of: shortcutCommandID) { _, nextID in
                shortcutKeyInput = workbench.effectiveShortcut(for: nextID)
            }

            HStack(spacing: 8) {
                TextField(localization.tr("Shortcut (e.g. CTRL+SHIFT+F4 or CTRL+SHIFT++)"), text: $shortcutKeyInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5, design: .monospaced))
                    .focused($focusedField, equals: .primary)
                    .onSubmit {
                        workbench.setCustomShortcut(commandID: shortcutCommandID, shortcut: shortcutKeyInput)
                        closeSheet()
                    }

                Button(isRecordingKeystroke ? localization.tr("Press keys…") : localization.tr("Record Key")) {
                    toggleRecordKeystroke()
                }

                Button(localization.tr("Clear")) {
                    shortcutKeyInput = ""
                }
            }

            HStack {
                if !workbench.settings.shortcuts.isEmpty {
                    Button(localization.tr("Reset All"), role: .destructive) {
                        workbench.resetAllCustomShortcuts()
                        shortcutKeyInput = workbench.effectiveShortcut(for: shortcutCommandID)
                    }
                }
                Spacer()
                Button(localization.tr("Cancel"), role: .cancel) {
                    closeSheet(wasCancelled: true)
                }
                .keyboardShortcut(.cancelAction)
                Button(localization.tr("Apply")) {
                    workbench.setCustomShortcut(commandID: shortcutCommandID, shortcut: shortcutKeyInput)
                    closeSheet()
                }
                .keyboardShortcut(.defaultAction)
            }

        case .removeFromList(let kind, let items):
            Text(kind == .template ? localization.tr("Remove Template…") : localization.tr("Remove Script from Menu…"))
                .font(.headline)
            Picker(localization.tr("File"), selection: $selectedListValue) {
                ForEach(items, id: \.self) { item in
                    Text((item as NSString).lastPathComponent).tag(item)
                }
            }
            dialogButtons(primaryTitle: localization.tr("OK")) {
                if kind == .template {
                    workbench.removeTemplate(path: selectedListValue)
                } else {
                    _ = workbench.removeUserScript(at: selectedListValue)
                }
                workbench.bumpRevision()
                closeSheet()
            }

        case .saveTemplateNamePrompt:
            Text(localization.tr("Save Current Document as Template…"))
                .font(.headline)
            TextField(localization.tr("Template name"), text: $textFieldInput)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .primary)
                .onSubmit { submitSaveTemplate() }
            dialogButtons(primaryTitle: localization.tr("Save")) {
                submitSaveTemplate()
            }

        case .openExamplePicker:
            let examples = AppResources.allExampleNames()
            Text(localization.tr("Open example..."))
                .font(.headline)
            Text(localization.tr("Please select example file(s) to load:"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(examples, id: \.self) { ex in
                        Toggle(ex, isOn: Binding(
                            get: { selectedExampleNames.contains(ex) },
                            set: { on in
                                if on {
                                    selectedExampleNames.insert(ex)
                                } else {
                                    selectedExampleNames.remove(ex)
                                }
                            }
                        ))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
            HStack {
                Button(localization.tr("Browse…")) {
                    closeSheet()
                    workbench.openExamplesWithSystemPanel()
                }
                Spacer()
                Button(localization.tr("Cancel"), role: .cancel) {
                    closeSheet(wasCancelled: true)
                }
                .keyboardShortcut(.cancelAction)
                Button(localization.tr("OK")) {
                    let chosen = examples.filter { selectedExampleNames.contains($0) }
                    if !chosen.isEmpty {
                        _ = try? workbench.openExamples(named: chosen)
                    }
                    closeSheet()
                }
                .keyboardShortcut(.defaultAction)
            }

        case .lobsterScriptRunner:
            HStack {
                Text(workbench.lobsterScriptEditorTitle)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }

            TextEditor(text: $scriptCode)
                .font(.system(size: 12, design: .monospaced))
                .frame(minHeight: 260)
                .focused($focusedField, equals: .primary)
                .onChange(of: scriptCode) { _, newValue in
                    workbench.lobsterScriptEditorDraft.code = newValue
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.primary.opacity(0.16), lineWidth: 1)
                )

            if !workbench.lobsterScriptEditorDraft.errorMessage.isEmpty {
                Text(workbench.lobsterScriptEditorDraft.errorMessage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 6) {
                Button(localization.tr("Open…")) {
                    let panel = NSOpenPanel()
                    panel.title = localization.tr("Please select the Lobster script to open:")
                    panel.allowsMultipleSelection = false
                    panel.canChooseDirectories = false
                    panel.allowedContentTypes = [UTType(filenameExtension: "lobster") ?? .plainText]
                    if let initialDir = workbench.scriptPickerInitialDirectoryURL() {
                        panel.directoryURL = initialDir
                    }
                    if panel.runModal() == .OK, let chosen = panel.url {
                        if workbench.openLobsterScriptIntoEditor(at: chosen) {
                            scriptCode = workbench.lobsterScriptEditorDraft.code
                            errorBanner = ""
                        } else {
                            errorBanner = workbench.lobsterScriptEditorDraft.errorMessage
                        }
                    }
                }
                Menu(localization.tr("Open from Menu…")) {
                    ForEach(workbench.availableMenuScriptsForEditor(), id: \.path) { item in
                        Button(item.label) {
                            if workbench.openLobsterScriptFromMenu(item.path) {
                                scriptCode = workbench.lobsterScriptEditorDraft.code
                                errorBanner = ""
                            } else {
                                errorBanner = workbench.lobsterScriptEditorDraft.errorMessage
                            }
                        }
                    }
                }
                .fixedSize()
                .disabled(!workbench.canOpenLobsterScriptFromMenu)
                Button(localization.tr("Save")) {
                    if workbench.saveLobsterScriptFromEditor(code: scriptCode, addToMenu: false) {
                        errorBanner = ""
                    } else if !workbench.lobsterScriptEditorDraft.errorMessage.isEmpty {
                        errorBanner = workbench.lobsterScriptEditorDraft.errorMessage
                    }
                }
                Button(localization.tr("Save and Add to Menu")) {
                    if workbench.saveLobsterScriptFromEditor(code: scriptCode, addToMenu: true) {
                        errorBanner = ""
                    } else if !workbench.lobsterScriptEditorDraft.errorMessage.isEmpty {
                        errorBanner = workbench.lobsterScriptEditorDraft.errorMessage
                    }
                }
                .disabled(!workbench.canSaveAndAddLobsterScriptToMenu)
                Spacer()
                Button(localization.tr("Cancel"), role: .cancel) {
                    closeSheet(wasCancelled: true)
                }
                .keyboardShortcut(.cancelAction)
                Button(localization.tr("Run")) {
                    runLobsterSnippet()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isRunningScript)
            }

        case .dirtyReloadConflict(let documentID, let fileURL):
            let prompt = workbench.externalReloadConflictPrompt(for: fileURL)
            Text(prompt.title)
                .font(.headline)
            Text(prompt.message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(localization.tr("No"), role: .cancel) {
                    workbench.resolveDirtyReloadConflict(documentID: documentID, fileURL: fileURL, reloadFromDisk: false)
                    closeSheet()
                }
                .keyboardShortcut(.cancelAction)
                Button(localization.tr("Yes"), role: .destructive) {
                    workbench.resolveDirtyReloadConflict(documentID: documentID, fileURL: fileURL, reloadFromDisk: true)
                    closeSheet()
                }
                .keyboardShortcut(.defaultAction)
            }

        case .pluginManager:
            pluginManagerSheetBody

        case .quickJump:
            quickJumpSheetBody

        case .about:
            let about = workbench.aboutInfo()
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(about.name)
                        .font(.title2.bold())
                    Text(about.version)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Text(about.tagline)
                    .font(.body)
                Text(about.copyright)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(about.usesLabel):")
                        .font(.subheadline.weight(.semibold))
                    ForEach(about.libraries, id: \.self) { lib in
                        Text(lib)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(about.iconsAttributionHeader)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(about.iconsSourceURL)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text(about.iconsLicenseURL)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                HStack {
                    Spacer()
                    Button(localization.tr("Close")) {
                        closeSheet()
                    }
                    .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 4)
            }

        case .checkUpdates:
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(localization.tr("Software Update"))
                            .font(.headline)
                        Text(
                            localization.tr("Current version: v%s (%a)")
                                .replacingOccurrences(of: "%s", with: AppUpdater.currentVersion)
                                .replacingOccurrences(of: "%a", with: AppUpdater.currentArch)
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                Divider()

                switch workbench.updateState {
                case .idle, .checking:
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text(localization.tr("Checking GitHub Releases for updates…"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)

                case .upToDate:
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(
                            localization.tr("You're up to date (v%s).")
                                .replacingOccurrences(of: "%s", with: AppUpdater.currentVersion)
                        )
                        .font(.subheadline)
                    }
                    .padding(.vertical, 6)

                case .available(let info):
                    VStack(alignment: .leading, spacing: 6) {
                        Text(
                            localization.tr("New version v%s is available!")
                                .replacingOccurrences(of: "%s", with: info.version)
                        )
                        .font(.subheadline.weight(.semibold))
                        Text(localization.tr("One-click atomic self-update will download, verify, replace TreeSheets.app, and relaunch automatically."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                case .downloading(let message):
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text(message)
                            .font(.subheadline)
                    }
                    .padding(.vertical, 6)

                case .failed(let errorMessage):
                    VStack(alignment: .leading, spacing: 4) {
                        Label(localization.tr("Update check failed"), systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 4)
                }

                HStack(spacing: 8) {
                    if case .available(let info) = workbench.updateState, let notesURL = info.releaseNotesURL {
                        Button(localization.tr("Release Notes")) {
                            NSWorkspace.shared.open(notesURL)
                        }
                    } else if let releasesURL = URL(string: "\(AppUpdater.repoBase)/releases") {
                        Button(localization.tr("Releases Page")) {
                            NSWorkspace.shared.open(releasesURL)
                        }
                    }

                    Spacer()

                    if case .available = workbench.updateState {
                        Button(localization.tr("Later")) {
                            closeSheet()
                        }
                        .keyboardShortcut(.cancelAction)
                        Button(localization.tr("Update & Restart")) {
                            workbench.installAvailableUpdate()
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                    } else if case .downloading = workbench.updateState {
                        Button(localization.tr("Hide")) {
                            closeSheet()
                        }
                    } else {
                        Button(localization.tr("Check Again")) {
                            workbench.checkForUpdates(silent: false)
                        }
                        Button(localization.tr("Close")) {
                            closeSheet()
                        }
                        .keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var pluginManagerSheetBody: some View {
        let activeThemeID = workbench.activeMatchingThemePluginID
        let durationScale = HierarchyTransitionSpeedPreset.clampDurationScale(
            workbench.settings.hierarchyTransitionDurationScale
        )
        let trimmedFilter = pluginFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isTextFiltering = !trimmedFilter.isEmpty
        let filterEval = workbench.pluginManagerFilterEvaluation(
            category: pluginFilterCategory,
            query: pluginFilterQuery
        )
        let effectiveCategory = filterEval.effectiveCategory
        let totalCounts = filterEval.totalCounts
        let visibleCategories = PluginManagerFilterCategory.visibleCategories(errorCount: totalCounts.errors)
        let filteredTransitions = filterEval.filteredTransitions
        let filteredScripts = filterEval.filteredScripts
        let filteredThemes = filterEval.filteredThemes
        let filteredDiagnostics = filterEval.filteredDiagnostics
        let isFiltering = isTextFiltering || effectiveCategory != .all
        let summaryCountText = String(
            format: localization.tr("%d transitions · %d scripts · %d themes"),
            filteredTransitions.count,
            filteredScripts.count,
            filteredThemes.count
        )

        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(localization.tr("Plugins"))
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Text(workbench.pluginsDirectoryURL().path)
                        .font(.caption)
                        .foregroundStyle(WorkbenchPalette.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    Button {
                        if showNewPluginCreator {
                            resetNewPluginCreator(collapse: true)
                        } else {
                            resetNewPluginCreator(collapse: false)
                            showNewPluginCreator = true
                        }
                    } label: {
                        Label(
                            localization.tr("New Plugin…"),
                            systemImage: showNewPluginCreator ? "chevron.up" : "plus"
                        )
                    }
                    .controlSize(.small)
                    .accessibilityLabel(localization.tr("New Plugin…"))
                    .accessibilityHint(localization.tr("Create a new transition, script, or theme plugin"))

                    pluginBadge(summaryCountText, tint: WorkbenchPalette.secondary, fill: WorkbenchPalette.subtle)
                        .fixedSize()
                }
            }

            if showNewPluginCreator {
                newPluginCreatorCard
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(WorkbenchPalette.secondary)
                TextField(localization.tr("Filter plugins…"), text: $pluginFilterQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($focusedField, equals: .primary)
                    .accessibilityLabel(localization.tr("Filter plugins…"))
                    .accessibilityValue(pluginFilterQuery)
                    .accessibilityHint(localization.tr("Filter transitions, scripts, and themes by name or ID"))
                if !pluginFilterQuery.isEmpty {
                    Button {
                        pluginFilterQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(WorkbenchPalette.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(localization.tr("Clear"))
                    .accessibilityLabel(localization.tr("Clear"))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(WorkbenchPalette.chrome)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(WorkbenchPalette.line.opacity(0.85), lineWidth: 1)
            )

            // Kind Filter Pills: All · Transitions · Scripts · Themes · (amber Errors (N) when errors exist)
            HStack(spacing: 6) {
                ForEach(visibleCategories) { category in
                    let isSelected = (effectiveCategory == category)
                    let count = totalCounts.count(for: category)
                    let title = localization.tr(category.titleKey)
                    let isErrorsPill = (category == .errors)
                    let pillTint: Color = isErrorsPill
                        ? Color.orange
                        : (isSelected ? WorkbenchPalette.accent : WorkbenchPalette.secondary)
                    let pillFill: Color = isErrorsPill
                        ? Color.orange.opacity(isSelected ? 0.22 : 0.12)
                        : (isSelected ? WorkbenchPalette.tint : WorkbenchPalette.chrome)
                    let pillStroke: Color = isErrorsPill
                        ? Color.orange.opacity(isSelected ? 0.8 : 0.45)
                        : (isSelected ? WorkbenchPalette.accent.opacity(0.6) : WorkbenchPalette.line.opacity(0.75))

                    Button {
                        pluginFilterCategory = category
                    } label: {
                        HStack(spacing: 4) {
                            if isErrorsPill {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            Text(isErrorsPill ? "\(title) (\(count))" : "\(title) \(count)")
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        }
                        .foregroundStyle(pillTint)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(pillFill, in: Capsule())
                        .overlay(
                            Capsule()
                                .stroke(pillStroke, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(title) (\(count))")
                    .accessibilityHint(localization.tr("Filter plugins by category"))
                    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
                }
                Spacer(minLength: 0)
            }
            .onChange(of: totalCounts.errors) { _, nextErrorCount in
                if pluginFilterCategory == .errors && nextErrorCount == 0 {
                    pluginFilterCategory = .all
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if isFiltering && filterEval.isEmptyResult {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(WorkbenchPalette.secondary)
                            Text(
                                isTextFiltering
                                    ? localization.tr("No plugins match \"%s\".")
                                        .replacingOccurrences(of: "%s", with: trimmedFilter)
                                    : localization.tr("No plugins in this category.")
                            )
                            .font(.caption)
                            .foregroundStyle(WorkbenchPalette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button(isTextFiltering ? localization.tr("Clear") : localization.tr("Show All")) {
                                pluginFilterQuery = ""
                                pluginFilterCategory = .all
                            }
                            .controlSize(.small)
                            .accessibilityLabel(isTextFiltering ? localization.tr("Clear") : localization.tr("Show All"))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(WorkbenchPalette.chrome)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(WorkbenchPalette.line.opacity(0.75), lineWidth: 1)
                        )
                    }

                    // Section 1: Hierarchy Transition Plugins + Speed Multiplier
                    if filterEval.showsTransitionsSection && (!isTextFiltering || !filteredTransitions.isEmpty) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 10) {
                            let selectedSpeedPreset = HierarchyTransitionSpeedPreset.nearest(to: durationScale)
                            let selectedSpeedValue: String = {
                                switch selectedSpeedPreset {
                                case .fast: return "\(localization.tr("Fast")) (0.65×)"
                                case .smooth: return "\(localization.tr("Smooth")) (1.0×)"
                                case .cinematic: return "\(localization.tr("Cinematic")) (1.45×)"
                                }
                            }()
                            Text(localization.tr("Hierarchy Transition Plugins"))
                                .font(.subheadline.weight(.semibold))
                                .accessibilityAddTraits(.isHeader)
                            Spacer(minLength: 8)
                            HStack(spacing: 6) {
                                Text(localization.tr("Transition Speed"))
                                    .font(.caption)
                                    .foregroundStyle(WorkbenchPalette.secondary)
                                Picker(
                                    localization.tr("Transition Speed"),
                                    selection: Binding<HierarchyTransitionSpeedPreset>(
                                        get: { HierarchyTransitionSpeedPreset.nearest(to: durationScale) },
                                        set: { preset in
                                            _ = workbench.setHierarchyTransitionDurationScale(preset.durationScale)
                                        }
                                    )
                                ) {
                                    Text("\(localization.tr("Fast")) (0.65×)")
                                        .tag(HierarchyTransitionSpeedPreset.fast)
                                    Text("\(localization.tr("Smooth")) (1.0×)")
                                        .tag(HierarchyTransitionSpeedPreset.smooth)
                                    Text("\(localization.tr("Cinematic")) (1.45×)")
                                        .tag(HierarchyTransitionSpeedPreset.cinematic)
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .controlSize(.small)
                                .fixedSize()
                                .accessibilityLabel(localization.tr("Transition Speed"))
                                .accessibilityValue(selectedSpeedValue)
                                .accessibilityHint(localization.tr("Transition Speed"))
                            }
                        }

                        HStack(alignment: .center, spacing: 16) {
                            Toggle(
                                localization.tr("Show Spatial Depth HUD"),
                                isOn: Binding(
                                    get: { workbench.settings.showSpatialDepthHUD },
                                    set: { desired in
                                        if workbench.settings.showSpatialDepthHUD != desired {
                                            workbench.runCommand("SHOWDEPTHHUD")
                                        }
                                    }
                                )
                            )
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .font(.caption)
                            .accessibilityLabel(localization.tr("Show Spatial Depth HUD"))

                            Toggle(
                                localization.tr("Show Spatial Minimap"),
                                isOn: Binding(
                                    get: { workbench.settings.showSpatialMinimap },
                                    set: { desired in
                                        if workbench.settings.showSpatialMinimap != desired {
                                            workbench.runCommand("SHOWMINIMAP")
                                        }
                                    }
                                )
                            )
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .font(.caption)
                            .accessibilityLabel(localization.tr("Show Spatial Minimap"))
                            Spacer(minLength: 8)
                        }

                        VStack(spacing: 6) {
                            ForEach(filteredTransitions, id: \.id) { plugin in
                                let isBuiltIn = HierarchyTransitionRegistry.builtInPluginIDs.contains(plugin.id)
                                let isActive = workbench.settings.hierarchyTransitionPluginID == plugin.id
                                let effectiveMs = Int((plugin.defaultDuration * durationScale * 1000.0).rounded())
                                let durationText = plugin.defaultDuration <= 0
                                    ? localization.tr("Instant")
                                    : "\(effectiveMs)ms"
                                let title = isBuiltIn ? localization.tr(plugin.displayName) : plugin.displayName
                                let desc = isBuiltIn ? localization.tr(plugin.descriptionText) : plugin.descriptionText
                                let boundShortcut = workbench.effectiveShortcut(for: "transition:\(plugin.id)")
                                let shortcutBadge = ShortcutManager.displayString(for: boundShortcut)
                                let shaderError = workbench.pluginShaderErrorsByID[plugin.id]
                                let isEditingTransition = (!isBuiltIn && editingTransitionPluginID == plugin.id)

                                VStack(alignment: .leading, spacing: 8) {
                                HStack(alignment: .center, spacing: 10) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(title)
                                                .font(.system(size: 13, weight: .medium))
                                            pluginBadge(durationText, tint: WorkbenchPalette.secondary, fill: WorkbenchPalette.subtle)
                                            pluginBadge(
                                                isBuiltIn ? localization.tr("Built-in") : localization.tr("User"),
                                                tint: isBuiltIn ? WorkbenchPalette.secondary : WorkbenchPalette.accent,
                                                fill: isBuiltIn ? WorkbenchPalette.subtle : WorkbenchPalette.tint
                                            )
                                            if !shortcutBadge.isEmpty {
                                                pluginShortcutBadgeButton(
                                                    shortcutBadge,
                                                    commandID: "transition:\(plugin.id)",
                                                    pluginTitle: title,
                                                    isEnabled: true
                                                )
                                            }
                                            if plugin.customFragmentShaderSource != nil {
                                                pluginBadge(
                                                    localization.tr("Custom Metal"),
                                                    tint: Color.purple,
                                                    fill: Color.purple.opacity(0.12)
                                                )
                                            }
                                            if let shaderError {
                                                HStack(spacing: 3) {
                                                    Image(systemName: "exclamationmark.triangle.fill")
                                                        .font(.system(size: 9.5, weight: .semibold))
                                                    Text(localization.tr("Shader Error"))
                                                        .font(.system(size: 10, weight: .semibold))
                                                }
                                                .foregroundStyle(Color.orange)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.orange.opacity(0.14), in: Capsule())
                                                .help(shaderError)
                                                .accessibilityElement(children: .combine)
                                                .accessibilityLabel("\(localization.tr("Shader Error")): \(shaderError)")
                                            }
                                        }
                                        Text(desc)
                                            .font(.caption)
                                            .foregroundStyle(WorkbenchPalette.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        if let shaderError {
                                            Text(shaderError)
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(Color.orange)
                                                .lineLimit(2)
                                                .truncationMode(.tail)
                                                .help(shaderError)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    HStack(spacing: 6) {
                                        if plugin.defaultDuration > 0.001 {
                                            Button {
                                                errorBanner = ""
                                                _ = workbench.previewTransitionPlugin(id: plugin.id)
                                            } label: {
                                                Label(localization.tr("Preview"), systemImage: "play.fill")
                                            }
                                            .controlSize(.small)
                                            .disabled(workbench.activeDocument == nil)
                                            .help(localization.tr("Preview"))
                                            .accessibilityLabel(
                                                localization.tr("Preview %s").replacingOccurrences(of: "%s", with: title)
                                            )
                                            .accessibilityHint(localization.tr("Preview"))
                                        }
                                        assignPluginShortcutButton(
                                            commandID: "transition:\(plugin.id)",
                                            pluginTitle: title,
                                            isEnabled: true
                                        )
                                        if isBuiltIn {
                                            Button {
                                                duplicateBuiltInPluginFromManager(kind: .transition, sourceID: plugin.id)
                                            } label: {
                                                Image(systemName: "doc.on.doc")
                                            }
                                            .controlSize(.small)
                                            .help(localization.tr("Duplicate & Customize…"))
                                            .accessibilityLabel(
                                                localization.tr("Duplicate & Customize %s").replacingOccurrences(of: "%s", with: title)
                                            )
                                            .accessibilityHint(localization.tr("Duplicate & Customize…"))
                                        }
                                        if !isBuiltIn {
                                            Button {
                                                if editingTransitionPluginID == plugin.id {
                                                    editingTransitionPluginID = nil
                                                    transitionEditError = ""
                                                    resetInlineTransitionShaderEditorState()
                                                } else {
                                                    loadInlineTransitionEditorValues(for: plugin)
                                                    transitionEditError = ""
                                                    resetInlineTransitionShaderEditorState()
                                                    editingTransitionPluginID = plugin.id
                                                }
                                            } label: {
                                                Image(systemName: "slider.horizontal.3")
                                            }
                                            .controlSize(.small)
                                            .help(localization.tr("Customize Transition"))
                                            .accessibilityLabel(
                                                localization.tr("Customize Transition for %s").replacingOccurrences(of: "%s", with: title)
                                            )
                                            .accessibilityHint(localization.tr("Edit display name, duration, base preset, and Reduce Motion inline"))

                                            Button {
                                                editPluginSourceFromManager(kind: .transition, id: plugin.id)
                                            } label: {
                                                Image(systemName: "square.and.pencil")
                                            }
                                            .controlSize(.small)
                                            .help(localization.tr("Edit File"))
                                            .accessibilityLabel(
                                                localization.tr("Edit %s").replacingOccurrences(of: "%s", with: title)
                                            )
                                            .accessibilityHint(localization.tr("Edit File"))

                                            Button {
                                                duplicateUserPluginFromManager(kind: .transition, sourceID: plugin.id)
                                            } label: {
                                                Image(systemName: "doc.on.doc")
                                            }
                                            .controlSize(.small)
                                            .help(localization.tr("Duplicate"))
                                            .accessibilityLabel(
                                                localization.tr("Duplicate %s").replacingOccurrences(of: "%s", with: title)
                                            )
                                            .accessibilityHint(localization.tr("Create an editable copy of this plugin"))

                                            Button {
                                                exportPluginFromManager(kind: "transition", id: plugin.id)
                                            } label: {
                                                Image(systemName: "square.and.arrow.up")
                                            }
                                            .controlSize(.small)
                                            .help(localization.tr("Export Plugin"))
                                            .accessibilityLabel(
                                                localization.tr("Export %s").replacingOccurrences(of: "%s", with: title)
                                            )
                                            .accessibilityHint(localization.tr("Export Plugin"))

                                            Button {
                                                _ = workbench.revealUserPluginInFinder(kind: "transition", id: plugin.id)
                                            } label: {
                                                Image(systemName: "folder")
                                            }
                                            .controlSize(.small)
                                            .help(localization.tr("Reveal in Finder"))
                                            .accessibilityLabel(
                                                localization.tr("Reveal %s in Finder").replacingOccurrences(of: "%s", with: title)
                                            )
                                            .accessibilityHint(localization.tr("Reveal in Finder"))

                                            Button(role: .destructive) {
                                                uninstallPluginFromManager(kind: "transition", id: plugin.id)
                                            } label: {
                                                Image(systemName: "trash")
                                                    .foregroundStyle(Color.red)
                                            }
                                            .controlSize(.small)
                                            .help(localization.tr("Uninstall"))
                                            .accessibilityLabel(
                                                localization.tr("Uninstall %s").replacingOccurrences(of: "%s", with: title)
                                            )
                                            .accessibilityHint(localization.tr("Uninstall"))
                                        }
                                        if isActive {
                                            HStack(spacing: 4) {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .foregroundStyle(WorkbenchPalette.accent)
                                                Text(localization.tr("Active"))
                                                    .font(.system(size: 12, weight: .semibold))
                                                    .foregroundStyle(WorkbenchPalette.accent)
                                            }
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .background(WorkbenchPalette.tint, in: Capsule())
                                            .accessibilityElement(children: .combine)
                                            .accessibilityLabel("\(title): \(localization.tr("Active"))")
                                        } else {
                                            Button(localization.tr("Activate")) {
                                                workbench.runCommand("transition:\(plugin.id)")
                                            }
                                            .controlSize(.small)
                                            .accessibilityLabel(
                                                localization.tr("Activate %s").replacingOccurrences(of: "%s", with: title)
                                            )
                                            .accessibilityHint(localization.tr("Activate"))
                                        }
                                    }
                                }
                                if isEditingTransition {
                                    inlineUserTransitionCustomizerCard(for: plugin)
                                }
                                }
                                .padding(10)
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(isActive ? WorkbenchPalette.tint.opacity(0.35) : WorkbenchPalette.chrome)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(
                                            shaderError != nil
                                                ? Color.orange.opacity(0.60)
                                                : (isActive ? WorkbenchPalette.accent.opacity(0.45) : WorkbenchPalette.line.opacity(0.75)),
                                            lineWidth: 1
                                        )
                                )
                            }
                        }
                    }
                    }

                    // Section 2: Command / Script Plugins
                    if filterEval.showsScriptsSection && (!isTextFiltering || !filteredScripts.isEmpty) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(localization.tr("Command / Script Plugins"))
                            .font(.subheadline.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)

                        if filteredScripts.isEmpty {
                            HStack(spacing: 8) {
                                Image(systemName: "puzzlepiece.extension")
                                    .foregroundStyle(WorkbenchPalette.secondary)
                                Text(localization.tr("No script plugins installed. Click \"Open Plugins Folder…\" to add a .tsplugin.json + .lobster plugin."))
                                    .font(.caption)
                                    .foregroundStyle(WorkbenchPalette.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(WorkbenchPalette.chrome)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(WorkbenchPalette.line.opacity(0.75), lineWidth: 1)
                            )
                        } else {
                            VStack(spacing: 6) {
                                ForEach(filteredScripts) { plugin in
                                    let isEnabled = workbench.isScriptPluginEnabled(plugin.id)
                                    let canRun = workbench.activeDocument != nil && isEnabled && !isRunningScript
                                    let boundShortcut = workbench.effectiveShortcut(for: "pluginscript:\(plugin.id)")
                                    let shortcutBadge = ShortcutManager.displayString(for: boundShortcut)
                                    let isEditingScript = (editingScriptPluginID == plugin.id)

                                    VStack(alignment: .leading, spacing: 8) {
                                    HStack(alignment: .center, spacing: 10) {
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text(plugin.displayName)
                                                    .font(.system(size: 13, weight: .medium))
                                                    .foregroundStyle(isEnabled ? WorkbenchPalette.text : WorkbenchPalette.secondary)
                                                if !plugin.version.isEmpty {
                                                    pluginBadge("v\(plugin.version)", tint: WorkbenchPalette.secondary, fill: WorkbenchPalette.subtle)
                                                }
                                                if !shortcutBadge.isEmpty {
                                                    pluginShortcutBadgeButton(
                                                        shortcutBadge,
                                                        commandID: "pluginscript:\(plugin.id)",
                                                        pluginTitle: plugin.displayName,
                                                        isEnabled: isEnabled
                                                    )
                                                }
                                                if !plugin.author.isEmpty {
                                                    Text("\(localization.tr("by")) \(plugin.author)")
                                                        .font(.caption)
                                                        .foregroundStyle(WorkbenchPalette.secondary)
                                                }
                                            }
                                            Text(plugin.descriptionText)
                                                .font(.caption)
                                                .foregroundStyle(WorkbenchPalette.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                        Spacer(minLength: 8)
                                        Toggle(
                                            "",
                                            isOn: Binding(
                                                get: { workbench.isScriptPluginEnabled(plugin.id) },
                                                set: { enabled in
                                                    workbench.setScriptPluginEnabled(plugin.id, enabled: enabled)
                                                }
                                            )
                                        )
                                        .toggleStyle(.switch)
                                        .controlSize(.small)
                                        .labelsHidden()
                                        .accessibilityLabel(
                                            localization.tr("Enable %s").replacingOccurrences(of: "%s", with: plugin.displayName)
                                        )
                                        .accessibilityValue(isEnabled ? localization.tr("Active") : localization.tr("Off"))

                                        Button(localization.tr("Run")) {
                                            runScriptPluginFromManager(pluginID: plugin.id)
                                        }
                                        .controlSize(.small)
                                        .disabled(!canRun)
                                        .accessibilityLabel(
                                            localization.tr("Run %s").replacingOccurrences(of: "%s", with: plugin.displayName)
                                        )
                                        .accessibilityHint(localization.tr("Run"))

                                        assignPluginShortcutButton(
                                            commandID: "pluginscript:\(plugin.id)",
                                            pluginTitle: plugin.displayName,
                                            isEnabled: isEnabled
                                        )

                                        Button {
                                            if editingScriptPluginID == plugin.id {
                                                editingScriptPluginID = nil
                                                scriptEditError = ""
                                                resetInlineScriptSourceEditorState()
                                            } else {
                                                loadInlineScriptEditorValues(for: plugin)
                                                scriptEditError = ""
                                                resetInlineScriptSourceEditorState()
                                                editingScriptPluginID = plugin.id
                                            }
                                        } label: {
                                            Image(systemName: "slider.horizontal.3")
                                        }
                                        .controlSize(.small)
                                        .help(localization.tr("Customize Script"))
                                        .accessibilityLabel(
                                            localization.tr("Customize Script for %s").replacingOccurrences(of: "%s", with: plugin.displayName)
                                        )
                                        .accessibilityHint(localization.tr("Edit display name, description, author, and version inline"))

                                        Button {
                                            editPluginSourceFromManager(kind: .script, id: plugin.id)
                                        } label: {
                                            Image(systemName: "square.and.pencil")
                                        }
                                        .controlSize(.small)
                                        .help(localization.tr("Edit File"))
                                        .accessibilityLabel(
                                            localization.tr("Edit %s").replacingOccurrences(of: "%s", with: plugin.displayName)
                                        )
                                        .accessibilityHint(localization.tr("Edit File"))

                                        Button {
                                            duplicateUserPluginFromManager(kind: .script, sourceID: plugin.id)
                                        } label: {
                                            Image(systemName: "doc.on.doc")
                                        }
                                        .controlSize(.small)
                                        .help(localization.tr("Duplicate"))
                                        .accessibilityLabel(
                                            localization.tr("Duplicate %s").replacingOccurrences(of: "%s", with: plugin.displayName)
                                        )
                                        .accessibilityHint(localization.tr("Create an editable copy of this plugin"))

                                        Button {
                                            exportPluginFromManager(kind: "script", id: plugin.id)
                                        } label: {
                                            Image(systemName: "square.and.arrow.up")
                                        }
                                        .controlSize(.small)
                                        .help(localization.tr("Export Plugin"))
                                        .accessibilityLabel(
                                            localization.tr("Export %s").replacingOccurrences(of: "%s", with: plugin.displayName)
                                        )
                                        .accessibilityHint(localization.tr("Export Plugin"))

                                        Button {
                                            _ = workbench.revealUserPluginInFinder(kind: "script", id: plugin.id)
                                        } label: {
                                            Image(systemName: "folder")
                                        }
                                        .controlSize(.small)
                                        .help(localization.tr("Reveal in Finder"))
                                        .accessibilityLabel(
                                            localization.tr("Reveal %s in Finder").replacingOccurrences(of: "%s", with: plugin.displayName)
                                        )
                                        .accessibilityHint(localization.tr("Reveal in Finder"))

                                        Button(role: .destructive) {
                                            uninstallPluginFromManager(kind: "script", id: plugin.id)
                                        } label: {
                                            Image(systemName: "trash")
                                                .foregroundStyle(Color.red)
                                        }
                                        .controlSize(.small)
                                        .help(localization.tr("Uninstall"))
                                        .accessibilityLabel(
                                            localization.tr("Uninstall %s").replacingOccurrences(of: "%s", with: plugin.displayName)
                                        )
                                        .accessibilityHint(localization.tr("Uninstall"))
                                    }
                                    if isEditingScript {
                                        inlineUserScriptCustomizerCard(for: plugin)
                                    }
                                    }
                                    .padding(10)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8)
                                            .fill(WorkbenchPalette.chrome)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8)
                                            .stroke(WorkbenchPalette.line.opacity(0.75), lineWidth: 1)
                                    )
                                }
                            }
                        }
                    }
                    }

                    // Section 3: Color Palette Themes
                    if filterEval.showsThemesSection && (!isTextFiltering || !filteredThemes.isEmpty) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 8) {
                            Text(localization.tr("Color Palette Themes"))
                                .font(.subheadline.weight(.semibold))
                                .accessibilityAddTraits(.isHeader)
                            Spacer(minLength: 8)
                            Button(localization.tr("Reset to Classic")) {
                                workbench.resetThemeColorsToClassic()
                            }
                            .controlSize(.small)
                            .accessibilityLabel(localization.tr("Reset to Classic"))
                        }

                        VStack(spacing: 6) {
                            ForEach(filteredThemes) { theme in
                                let isActive = (activeThemeID == theme.id)
                                let title = theme.isBuiltIn ? localization.tr(theme.displayName) : theme.displayName
                                let desc = theme.isBuiltIn ? localization.tr(theme.descriptionText) : theme.descriptionText
                                let boundShortcut = workbench.effectiveShortcut(for: "theme:\(theme.id)")
                                let shortcutBadge = ShortcutManager.displayString(for: boundShortcut)

                                let isEditingColors = (!theme.isBuiltIn && editingThemePluginID == theme.id)

                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(alignment: .center, spacing: 10) {
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 6) {
                                                Text(title)
                                                    .font(.system(size: 13, weight: .medium))
                                                pluginBadge(
                                                    theme.isBuiltIn ? localization.tr("Built-in") : localization.tr("User"),
                                                    tint: theme.isBuiltIn ? WorkbenchPalette.secondary : WorkbenchPalette.accent,
                                                    fill: theme.isBuiltIn ? WorkbenchPalette.subtle : WorkbenchPalette.tint
                                                )
                                                if !theme.version.isEmpty {
                                                    pluginBadge("v\(theme.version)", tint: WorkbenchPalette.secondary, fill: WorkbenchPalette.subtle)
                                                }
                                                if !shortcutBadge.isEmpty {
                                                    pluginShortcutBadgeButton(
                                                        shortcutBadge,
                                                        commandID: "theme:\(theme.id)",
                                                        pluginTitle: title,
                                                        isEnabled: true
                                                    )
                                                }
                                                if !theme.author.isEmpty {
                                                    Text("\(localization.tr("by")) \(theme.author)")
                                                        .font(.caption)
                                                        .foregroundStyle(WorkbenchPalette.secondary)
                                                }
                                                HStack(spacing: 4) {
                                                    ForEach(Array(theme.previewSwatches.enumerated()), id: \.offset) { _, swatchColor in
                                                        Circle()
                                                            .fill(FormatInspectorView.swiftUIColor(from: swatchColor))
                                                            .frame(width: 10, height: 10)
                                                            .overlay(
                                                                Circle()
                                                                    .stroke(Color.primary.opacity(0.22), lineWidth: 0.75)
                                                            )
                                                    }
                                                }
                                                .padding(.leading, 2)
                                            }
                                            Text(desc)
                                                .font(.caption)
                                                .foregroundStyle(WorkbenchPalette.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                        Spacer(minLength: 8)
                                        HStack(spacing: 6) {
                                            assignPluginShortcutButton(
                                                commandID: "theme:\(theme.id)",
                                                pluginTitle: title,
                                                isEnabled: true
                                            )
                                            if theme.isBuiltIn {
                                                Button {
                                                    duplicateBuiltInPluginFromManager(kind: .theme, sourceID: theme.id)
                                                } label: {
                                                    Image(systemName: "doc.on.doc")
                                                }
                                                .controlSize(.small)
                                                .help(localization.tr("Duplicate & Customize…"))
                                                .accessibilityLabel(
                                                    localization.tr("Duplicate & Customize %s").replacingOccurrences(of: "%s", with: title)
                                                )
                                                .accessibilityHint(localization.tr("Duplicate & Customize…"))
                                            }
                                            if !theme.isBuiltIn {
                                                Button {
                                                    if editingThemePluginID == theme.id {
                                                        editingThemePluginID = nil
                                                        themeEditError = ""
                                                    } else {
                                                        loadInlineThemeEditorColors(theme.colors)
                                                        themeEditError = ""
                                                        editingThemePluginID = theme.id
                                                    }
                                                } label: {
                                                    Image(systemName: "paintpalette")
                                                }
                                                .controlSize(.small)
                                                .help(localization.tr("Customize Colors"))
                                                .accessibilityLabel(
                                                    localization.tr("Customize Colors for %s").replacingOccurrences(of: "%s", with: title)
                                                )
                                                .accessibilityHint(localization.tr("Edit all 9 colors of this user theme inline"))

                                                Button {
                                                    editPluginSourceFromManager(kind: .theme, id: theme.id)
                                                } label: {
                                                    Image(systemName: "square.and.pencil")
                                                }
                                                .controlSize(.small)
                                                .help(localization.tr("Edit File"))
                                                .accessibilityLabel(
                                                    localization.tr("Edit %s").replacingOccurrences(of: "%s", with: title)
                                                )
                                                .accessibilityHint(localization.tr("Edit File"))

                                                Button {
                                                    duplicateUserPluginFromManager(kind: .theme, sourceID: theme.id)
                                                } label: {
                                                    Image(systemName: "doc.on.doc")
                                                }
                                                .controlSize(.small)
                                                .help(localization.tr("Duplicate"))
                                                .accessibilityLabel(
                                                    localization.tr("Duplicate %s").replacingOccurrences(of: "%s", with: title)
                                                )
                                                .accessibilityHint(localization.tr("Create an editable copy of this plugin"))

                                                Button {
                                                    exportPluginFromManager(kind: "theme", id: theme.id)
                                                } label: {
                                                    Image(systemName: "square.and.arrow.up")
                                                }
                                                .controlSize(.small)
                                                .help(localization.tr("Export Plugin"))
                                                .accessibilityLabel(
                                                    localization.tr("Export %s").replacingOccurrences(of: "%s", with: title)
                                                )
                                                .accessibilityHint(localization.tr("Export Plugin"))

                                                Button {
                                                    _ = workbench.revealUserPluginInFinder(kind: "theme", id: theme.id)
                                                } label: {
                                                    Image(systemName: "folder")
                                                }
                                                .controlSize(.small)
                                                .help(localization.tr("Reveal in Finder"))
                                                .accessibilityLabel(
                                                    localization.tr("Reveal %s in Finder").replacingOccurrences(of: "%s", with: title)
                                                )
                                                .accessibilityHint(localization.tr("Reveal in Finder"))

                                                Button(role: .destructive) {
                                                    uninstallPluginFromManager(kind: "theme", id: theme.id)
                                                } label: {
                                                    Image(systemName: "trash")
                                                        .foregroundStyle(Color.red)
                                                }
                                                .controlSize(.small)
                                                .help(localization.tr("Uninstall"))
                                                .accessibilityLabel(
                                                    localization.tr("Uninstall %s").replacingOccurrences(of: "%s", with: title)
                                                )
                                                .accessibilityHint(localization.tr("Uninstall"))
                                            }
                                            if isActive {
                                                HStack(spacing: 4) {
                                                    Image(systemName: "checkmark.circle.fill")
                                                        .foregroundStyle(WorkbenchPalette.accent)
                                                    Text(localization.tr("Active"))
                                                        .font(.system(size: 12, weight: .semibold))
                                                        .foregroundStyle(WorkbenchPalette.accent)
                                                }
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 4)
                                                .background(WorkbenchPalette.tint, in: Capsule())
                                                .accessibilityElement(children: .combine)
                                                .accessibilityLabel("\(title): \(localization.tr("Active"))")
                                            } else {
                                                Button(localization.tr("Apply")) {
                                                    workbench.runCommand("theme:\(theme.id)")
                                                }
                                                .controlSize(.small)
                                                .accessibilityLabel(
                                                    localization.tr("Apply %s").replacingOccurrences(of: "%s", with: title)
                                                )
                                                .accessibilityHint(localization.tr("Apply"))
                                            }
                                        }
                                    }

                                    if isEditingColors {
                                        inlineUserThemeColorEditorCard(for: theme)
                                    }
                                }
                                .padding(10)
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(isActive ? WorkbenchPalette.tint.opacity(0.35) : WorkbenchPalette.chrome)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(isActive ? WorkbenchPalette.accent.opacity(0.45) : WorkbenchPalette.line.opacity(0.75), lineWidth: 1)
                                )
                            }
                        }
                    }
                    }

                    // Section 4: Diagnostics (only when load errors are present)
                    if filterEval.showsDiagnosticsSection {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(Color.orange)
                                Text(localization.tr("Diagnostics"))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.orange)
                                    .accessibilityAddTraits(.isHeader)
                                Spacer(minLength: 8)
                                Button {
                                    _ = workbench.copyPluginDiagnosticsToClipboard()
                                } label: {
                                    Label(localization.tr("Copy Diagnostics"), systemImage: "doc.on.doc")
                                }
                                .controlSize(.small)
                                .help(localization.tr("Copy all plugin diagnostics to the clipboard"))
                                .accessibilityLabel(localization.tr("Copy Diagnostics"))
                                .accessibilityHint(localization.tr("Copy all plugin diagnostics to the clipboard"))
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(filteredDiagnostics.enumerated()), id: \.offset) { _, message in
                                    Text("• \(message)")
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(Color.red)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.orange.opacity(0.10))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(Color.orange.opacity(0.45), lineWidth: 1)
                            )
                        }
                    }
                }
                .padding(.trailing, 4)
            }
            .frame(minHeight: 260, maxHeight: 460)

            Divider()

            HStack(spacing: 8) {
                Button(localization.tr("Install Plugin…")) {
                    errorBanner = ""
                    workbench.runCommand("INSTALLPLUGIN")
                }
                .help(localization.tr("Install a plugin bundle (.tsplugin.zip, .tsplugin.json, folder) or backup ZIP"))
                .accessibilityLabel(localization.tr("Install Plugin…"))
                .accessibilityHint(localization.tr("Install a plugin bundle (.tsplugin.zip, .tsplugin.json, folder) or backup ZIP"))
                Button(localization.tr("Reload Plugins")) {
                    errorBanner = ""
                    _ = workbench.reloadAllPlugins(emitStatus: true)
                }
                .accessibilityLabel(localization.tr("Reload Plugins"))
                Button(localization.tr("Install Starter Samples")) {
                    errorBanner = ""
                    workbench.runCommand("INSTALLSTARTERPLUGINS")
                }
                .accessibilityLabel(localization.tr("Install Starter Samples"))
                Button(localization.tr("Backup Plugins…")) {
                    backupAllUserPluginsFromManager()
                }
                .disabled(workbench.userPluginCount == 0)
                .help(localization.tr("Backup all installed user plugins to a ZIP archive"))
                .accessibilityLabel(localization.tr("Backup Plugins…"))
                .accessibilityHint(localization.tr("Backup all installed user plugins to a ZIP archive"))
                Button(localization.tr("Restore Backup…")) {
                    restoreUserPluginsBackupFromManager()
                }
                .help(localization.tr("Restore user plugins from a backup ZIP archive"))
                .accessibilityLabel(localization.tr("Restore Backup…"))
                .accessibilityHint(localization.tr("Restore user plugins from a backup ZIP archive"))
                Button(localization.tr("Open Plugins Folder…")) {
                    workbench.openPluginsFolder()
                }
                .accessibilityLabel(localization.tr("Open Plugins Folder…"))
                Spacer()
                Button(localization.tr("Close")) {
                    closeSheet()
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityLabel(localization.tr("Close"))
            }
        }
    }

    @ViewBuilder
    private var newPluginCreatorCard: some View {
        let selectedKindLabel: String = {
            switch newPluginKind {
            case .transition: return localization.tr("Transition (.metal)")
            case .script: return localization.tr("Script (.lobster)")
            case .theme: return localization.tr("Theme (Colors)")
            }
        }()
        let pluginIDBinding = Binding<String>(
            get: { newPluginID },
            set: { next in
                newPluginID = next
                let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
                newPluginIDEditedManually = !trimmed.isEmpty
                if !newPluginValidationError.isEmpty {
                    newPluginValidationError = ""
                }
            }
        )

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Text(localization.tr("Create New Plugin"))
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Picker(localization.tr("Plugin Kind"), selection: $newPluginKind) {
                    Text(localization.tr("Transition (.metal)"))
                        .tag(UserPluginKind.transition)
                    Text(localization.tr("Script (.lobster)"))
                        .tag(UserPluginKind.script)
                    Text(localization.tr("Theme (Colors)"))
                        .tag(UserPluginKind.theme)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .accessibilityLabel(localization.tr("Plugin Kind"))
                .accessibilityValue(selectedKindLabel)
                .accessibilityHint(localization.tr("Choose whether to scaffold a transition shader, Lobster script, or color theme"))
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(localization.tr("Display Name"))
                        .font(.caption)
                        .foregroundStyle(WorkbenchPalette.secondary)
                    TextField(localization.tr("e.g. My Pulse Glow"), text: $newPluginDisplayName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5))
                        .accessibilityLabel(localization.tr("Display Name"))
                        .accessibilityValue(newPluginDisplayName)
                        .accessibilityHint(localization.tr("Enter a human-readable name for the new plugin"))
                        .onChange(of: newPluginDisplayName) { _, nextName in
                            if !newPluginIDEditedManually {
                                let trimmedName = nextName.trimmingCharacters(in: .whitespacesAndNewlines)
                                newPluginID = trimmedName.isEmpty
                                    ? ""
                                    : PluginScaffolder.sanitizedPluginID(from: trimmedName)
                            }
                            if !newPluginValidationError.isEmpty {
                                newPluginValidationError = ""
                            }
                        }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(localization.tr("Plugin ID"))
                        .font(.caption)
                        .foregroundStyle(WorkbenchPalette.secondary)
                    TextField(localization.tr("e.g. my-pulse-glow"), text: pluginIDBinding)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .monospaced))
                        .accessibilityLabel(localization.tr("Plugin ID"))
                        .accessibilityValue(newPluginID)
                        .accessibilityHint(localization.tr("Unique identifier using letters, digits, hyphens, or underscores"))
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(localization.tr("Description (optional)"))
                    .font(.caption)
                    .foregroundStyle(WorkbenchPalette.secondary)
                TextField(localization.tr("Short summary shown in Plugins Manager"), text: $newPluginDescription)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5))
                    .accessibilityLabel(localization.tr("Description (optional)"))
                    .accessibilityValue(newPluginDescription)
                    .accessibilityHint(localization.tr("Optional short description for this plugin"))
                    .onSubmit {
                        submitCreateNewPlugin()
                    }
            }

            if !newPluginValidationError.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.red)
                    Text(newPluginValidationError)
                        .font(.caption)
                        .foregroundStyle(Color.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(newPluginValidationError)
            }

            HStack(spacing: 8) {
                Spacer()
                Button(localization.tr("Cancel")) {
                    resetNewPluginCreator(collapse: true)
                }
                .controlSize(.small)
                .accessibilityLabel(localization.tr("Cancel"))

                Button(localization.tr("Create")) {
                    submitCreateNewPlugin()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(localization.tr("Create"))
                .accessibilityHint(localization.tr("Create a new transition, script, or theme plugin"))
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(WorkbenchPalette.chrome)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(WorkbenchPalette.accent.opacity(0.45), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(localization.tr("Create New Plugin"))
    }

    private func resetNewPluginCreator(collapse: Bool) {
        newPluginKind = .transition
        newPluginDisplayName = ""
        newPluginID = ""
        newPluginIDEditedManually = false
        newPluginDescription = ""
        newPluginValidationError = ""
        if collapse {
            showNewPluginCreator = false
        }
    }

    private func submitCreateNewPlugin() {
        errorBanner = ""
        newPluginValidationError = ""
        let trimmedID = newPluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try workbench.createUserPlugin(
                kind: newPluginKind,
                displayName: newPluginDisplayName,
                pluginID: trimmedID.isEmpty ? nil : trimmedID,
                description: newPluginDescription,
                activateImmediately: false
            )
            pluginFilterQuery = ""
            resetNewPluginCreator(collapse: true)
        } catch {
            newPluginValidationError = localization.tr(error.localizedDescription)
        }
    }

    @ViewBuilder
    private var quickJumpSheetBody: some View {
        let doc = workbench.activeDocument
        let entries = workbench.quickJumpEntries(for: doc, query: quickJumpQuery)
        let effectiveIndex = entries.isEmpty ? 0 : min(max(0, quickJumpSelectedIndex), entries.count - 1)
        let trimmedQuery = quickJumpQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isCommandMode = trimmedQuery.hasPrefix(">")
        let isTagMode = !isCommandMode && trimmedQuery.hasPrefix("#")
        let searchIconName = isCommandMode ? "command" : (isTagMode ? "tag.fill" : "magnifyingglass")
        let placeholderText = localization.tr(isCommandMode ? "Run command or plugin…" : "Jump to subgrid or section…")
        let selectedEntryDisabled = isCommandMode && !entries.isEmpty && !entries[effectiveIndex].isEnabled

        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: searchIconName)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(WorkbenchPalette.accent)
                TextField(placeholderText, text: $quickJumpQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($focusedField, equals: .primary)
                    .accessibilityLabel(placeholderText)
                    .accessibilityValue(quickJumpQuery)
                    .accessibilityHint(localization.tr("Filter subgrids, #tags, or >commands"))
                    .onSubmit {
                        submitQuickJump(entries: entries, selectedIndex: effectiveIndex, in: doc)
                    }
                    .onKeyPress(.downArrow) {
                        moveQuickJumpSelection(delta: 1, count: entries.count)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        moveQuickJumpSelection(delta: -1, count: entries.count)
                        return .handled
                    }
                if !quickJumpQuery.isEmpty {
                    Button {
                        quickJumpQuery = ""
                        quickJumpSelectedIndex = defaultQuickJumpSelectionIndex(for: doc, query: "")
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(WorkbenchPalette.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(localization.tr("Clear"))
                    .accessibilityLabel(localization.tr("Clear"))
                }
                pluginBadge(
                    "\(entries.count)",
                    tint: WorkbenchPalette.secondary,
                    fill: WorkbenchPalette.subtle
                )
                .fixedSize()
                .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(WorkbenchPalette.chrome)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(WorkbenchPalette.accent.opacity(0.45), lineWidth: 1)
            )
            .onChange(of: quickJumpQuery) { _, newValue in
                quickJumpSelectedIndex = defaultQuickJumpSelectionIndex(for: doc, query: newValue)
            }

            if entries.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: isCommandMode ? "command" : (isTagMode ? "tag" : "magnifyingglass"))
                        .foregroundStyle(WorkbenchPalette.secondary)
                    Text(localization.tr(
                        isCommandMode
                            ? "No matching commands or plugins."
                            : (isTagMode ? "No matching tagged cells." : "No matching subgrids.")
                    ))
                        .font(.system(size: 12.5))
                        .foregroundStyle(WorkbenchPalette.secondary)
                    Spacer(minLength: 8)
                    if !trimmedQuery.isEmpty {
                        Button(localization.tr("Clear")) {
                            quickJumpQuery = ""
                            quickJumpSelectedIndex = defaultQuickJumpSelectionIndex(for: doc, query: "")
                        }
                        .controlSize(.small)
                        .accessibilityLabel(localization.tr("Clear"))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(WorkbenchPalette.chrome)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(WorkbenchPalette.line.opacity(0.75), lineWidth: 1)
                )
                .frame(minHeight: 160, alignment: .top)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                                let isSelected = (idx == effectiveIndex)
                                let rowA11yLabel: String = {
                                    if entry.isCommand {
                                        var parts: [String] = []
                                        if let cat = entry.categoryLabel, !cat.isEmpty {
                                            parts.append(cat)
                                        }
                                        parts.append(entry.title)
                                        if entry.isCurrentView {
                                            parts.append(localization.tr("Current"))
                                        }
                                        if entry.isRecentView {
                                            parts.append(localization.tr("Recent"))
                                        }
                                        if let sc = entry.shortcutDisplay, !sc.isEmpty {
                                            parts.append(sc)
                                        }
                                        if !entry.isEnabled {
                                            parts.append(localization.tr("Disabled"))
                                        }
                                        return parts.joined(separator: ", ")
                                    }
                                    var parts: [String] = ["L\(entry.depth)"]
                                    if entry.isTagMatch {
                                        parts.append(localization.tr("Tag"))
                                    }
                                    parts.append(entry.title)
                                    if entry.depth > 0 {
                                        parts.append(entry.breadcrumbTrail)
                                    }
                                    if entry.isRecentView && !entry.isCurrentView {
                                        parts.append(localization.tr("Recent"))
                                    }
                                    if entry.isFolded {
                                        parts.append(localization.tr("Folded"))
                                    }
                                    if entry.isCurrentView {
                                        parts.append(localization.tr("Current"))
                                    }
                                    return parts.joined(separator: ", ")
                                }()

                                Button {
                                    quickJumpSelectedIndex = idx
                                    _ = workbench.executeQuickJumpEntry(entry, in: doc)
                                } label: {
                                    HStack(alignment: .center, spacing: 10) {
                                        if entry.isCommand {
                                            let badgeTint = quickJumpCommandCategoryTint(for: entry.commandID ?? "")
                                            Text(entry.categoryLabel ?? localization.tr("Command"))
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(badgeTint)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 3)
                                                .background(badgeTint.opacity(0.14), in: Capsule())
                                        } else {
                                            Text("L\(entry.depth)")
                                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(isSelected || entry.isCurrentView ? WorkbenchPalette.accent : WorkbenchPalette.secondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 3)
                                                .background(
                                                    (isSelected || entry.isCurrentView ? WorkbenchPalette.tint : WorkbenchPalette.subtle),
                                                    in: Capsule()
                                                )
                                        }

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(entry.title)
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundStyle(WorkbenchPalette.text)
                                                .lineLimit(1)
                                            Text(entry.breadcrumbTrail)
                                                .font(.system(size: 11))
                                                .foregroundStyle(WorkbenchPalette.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }

                                        Spacer(minLength: 8)

                                        HStack(spacing: 5) {
                                            if entry.isCommand {
                                                if entry.isRecentView {
                                                    pluginBadge(
                                                        localization.tr("Recent"),
                                                        tint: Color.indigo,
                                                        fill: Color.indigo.opacity(0.14)
                                                    )
                                                }
                                                if entry.isCurrentView {
                                                    pluginBadge(
                                                        localization.tr("Current"),
                                                        tint: WorkbenchPalette.accent,
                                                        fill: WorkbenchPalette.tint
                                                    )
                                                }
                                                if let sc = entry.shortcutDisplay, !sc.isEmpty {
                                                    Text(sc)
                                                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                                        .foregroundStyle(WorkbenchPalette.secondary)
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 2)
                                                        .background(WorkbenchPalette.subtle, in: RoundedRectangle(cornerRadius: 4))
                                                }
                                            } else {
                                                if entry.isTagMatch {
                                                    quickJumpTagBadge(
                                                        name: entry.tagName ?? entry.title,
                                                        bgBGR: entry.tagBg,
                                                        fgBGR: entry.tagFg
                                                    )
                                                }
                                                if entry.isRecentView && !entry.isCurrentView {
                                                    pluginBadge(
                                                        localization.tr("Recent"),
                                                        tint: Color.indigo,
                                                        fill: Color.indigo.opacity(0.14)
                                                    )
                                                }
                                                if entry.isFolded {
                                                    pluginBadge(
                                                        localization.tr("Folded"),
                                                        tint: Color.orange,
                                                        fill: Color.orange.opacity(0.15)
                                                    )
                                                }
                                                if entry.isCurrentView {
                                                    pluginBadge(
                                                        localization.tr("Current"),
                                                        tint: WorkbenchPalette.accent,
                                                        fill: WorkbenchPalette.tint
                                                    )
                                                }
                                                if !entry.isTagMatch || entry.childCount > 0 {
                                                    Text("\(entry.childCount)")
                                                        .font(.system(size: 10.5, design: .monospaced))
                                                        .foregroundStyle(WorkbenchPalette.secondary)
                                                        .padding(.leading, 2)
                                                }
                                            }
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .opacity(entry.isEnabled ? 1.0 : 0.48)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7)
                                            .fill(isSelected ? WorkbenchPalette.tint.opacity(0.45) : WorkbenchPalette.chrome.opacity(0.65))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7)
                                            .stroke(
                                                isSelected ? WorkbenchPalette.accent.opacity(0.65) : WorkbenchPalette.line.opacity(0.45),
                                                lineWidth: isSelected ? 1.2 : 0.75
                                            )
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(entry.isCommand && !entry.isEnabled)
                                .id(entry.id)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(rowA11yLabel)
                                .accessibilityHint(localization.tr(
                                    entry.isCommand
                                        ? "Run this command"
                                        : (entry.isTagMatch ? "Jump to this tagged cell" : "Jump to this subgrid")
                                ))
                                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
                            }
                        }
                        .padding(.vertical, 2)
                        .padding(.trailing, 4)
                    }
                    .frame(minHeight: 160, maxHeight: 340)
                    .onChange(of: quickJumpSelectedIndex) { _, newIdx in
                        guard !entries.isEmpty else { return }
                        let clamped = min(max(0, newIdx), entries.count - 1)
                        proxy.scrollTo(entries[clamped].id, anchor: .center)
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                Text(localization.tr("Type #tag for tags or >cmd for commands"))
                    .font(.caption)
                    .foregroundStyle(WorkbenchPalette.secondary)
                Spacer()
                Button(localization.tr("Cancel"), role: .cancel) {
                    closeSheet(wasCancelled: true)
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(localization.tr("Cancel"))

                Button(localization.tr(isCommandMode ? "Run" : "Jump")) {
                    submitQuickJump(entries: entries, selectedIndex: effectiveIndex, in: doc)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(entries.isEmpty || (!isCommandMode && doc == nil) || selectedEntryDisabled)
                .accessibilityLabel(localization.tr(isCommandMode ? "Run" : "Jump"))
            }
        }
        .onKeyPress(.downArrow) {
            moveQuickJumpSelection(delta: 1, count: entries.count)
            return .handled
        }
        .onKeyPress(.upArrow) {
            moveQuickJumpSelection(delta: -1, count: entries.count)
            return .handled
        }
        .onKeyPress(.return) {
            submitQuickJump(entries: entries, selectedIndex: effectiveIndex, in: doc)
            return .handled
        }
    }

    private func quickJumpCommandCategoryTint(for commandID: String) -> Color {
        if commandID.hasPrefix("pluginscript:") {
            return Color.purple
        }
        if commandID.hasPrefix("transition:") {
            return Color.blue
        }
        if commandID.hasPrefix("theme:") {
            return Color.teal
        }
        return WorkbenchPalette.accent
    }

    private func defaultQuickJumpSelectionIndex(for doc: SheetDocument?, query: String) -> Int {
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let doc else {
            return 0
        }
        let entries = workbench.quickJumpEntries(for: doc, query: "")
        if entries.count > 1 && entries[0].isCurrentView && entries[1].isRecentView {
            return 1
        }
        return 0
    }

    @ViewBuilder
    private func quickJumpTagBadge(name: String, bgBGR: UInt32?, fgBGR: UInt32?) -> some View {
        let bgColor: Color = {
            if let bgBGR {
                let (r, g, b) = TreeSheetsColor.normalizedComponents(bgBGR & 0xFFFFFF)
                return Color(red: Double(r), green: Double(g), blue: Double(b))
            }
            return WorkbenchPalette.tint
        }()
        let fgColor: Color = {
            if let fgBGR {
                let (r, g, b) = TreeSheetsColor.normalizedComponents(fgBGR & 0xFFFFFF)
                return Color(red: Double(r), green: Double(g), blue: Double(b))
            }
            return WorkbenchPalette.accent
        }()
        Text("#\(name)")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(fgColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(bgColor, in: Capsule())
            .overlay(
                Capsule()
                    .stroke(fgColor.opacity(0.35), lineWidth: 0.75)
            )
            .lineLimit(1)
    }

    private func moveQuickJumpSelection(delta: Int, count: Int) {
        guard count > 0 else {
            quickJumpSelectedIndex = 0
            return
        }
        let current = min(max(0, quickJumpSelectedIndex), count - 1)
        quickJumpSelectedIndex = ((current + delta) % count + count) % count
    }

    private func submitQuickJump(
        entries: [QuickJumpOutlineEntry],
        selectedIndex: Int,
        in doc: SheetDocument?
    ) {
        guard !entries.isEmpty else { return }
        let clamped = min(max(0, selectedIndex), entries.count - 1)
        let entry = entries[clamped]
        if entry.isCommand {
            _ = workbench.executeQuickJumpEntry(entry, in: doc)
        } else if let doc {
            _ = workbench.executeQuickJumpEntry(entry, in: doc)
        }
    }

    @ViewBuilder
    private func pluginBadge(_ text: String, tint: Color, fill: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(fill, in: Capsule())
    }

    @ViewBuilder
    private func pluginShortcutBadgeButton(
        _ shortcutBadge: String,
        commandID: String,
        pluginTitle: String,
        isEnabled: Bool
    ) -> some View {
        Button {
            workbench.openCustomizeShortcuts(forCommandID: commandID)
        } label: {
            pluginBadge(shortcutBadge, tint: WorkbenchPalette.accent, fill: WorkbenchPalette.tint)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .help(localization.tr("Assign Shortcut…"))
        .accessibilityLabel(
            localization.tr("Assign Shortcut for %s").replacingOccurrences(of: "%s", with: pluginTitle)
        )
        .accessibilityValue(shortcutBadge)
        .accessibilityHint(localization.tr("Open Customize Shortcuts pre-selected to this plugin"))
    }

    @ViewBuilder
    private func assignPluginShortcutButton(
        commandID: String,
        pluginTitle: String,
        isEnabled: Bool
    ) -> some View {
        Button {
            workbench.openCustomizeShortcuts(forCommandID: commandID)
        } label: {
            Image(systemName: "keyboard")
        }
        .controlSize(.small)
        .disabled(!isEnabled)
        .help(localization.tr("Assign Shortcut…"))
        .accessibilityLabel(
            localization.tr("Assign Shortcut for %s").replacingOccurrences(of: "%s", with: pluginTitle)
        )
        .accessibilityHint(localization.tr("Open Customize Shortcuts pre-selected to this plugin"))
    }

    @ViewBuilder
    private func inlineUserThemeColorEditorCard(for theme: ThemePlugin) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "paintpalette.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(WorkbenchPalette.accent)
                Text(localization.tr("Customize Colors"))
                    .font(.system(size: 12, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
            }

            VStack(alignment: .leading, spacing: 6) {
                inlineThemeColorRow(localization.tr("Cursor"), selection: $themeEditCursorColor)
                inlineThemeColorRow(localization.tr("Hover shadow"), selection: $themeEditHoverShadowColor)
                inlineThemeColorRow(localization.tr("Search results"), selection: $themeEditSearchColor)
                inlineThemeColorRow(localization.tr("Links"), selection: $themeEditLinkColor)
                inlineThemeColorRow(localization.tr("Operations"), selection: $themeEditOperationColor)
                inlineThemeColorRow(localization.tr("Variable assignments"), selection: $themeEditVarAssignColor)
                inlineThemeColorRow(localization.tr("Variable reads"), selection: $themeEditVarReadColor)
                inlineThemeColorRow(localization.tr("Views"), selection: $themeEditViewColor)
                inlineThemeColorRow(localization.tr("Custom dropdown color"), selection: $themeEditCustomColor)
            }

            if !themeEditError.isEmpty {
                Text(themeEditError)
                    .font(.caption)
                    .foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button(localization.tr("Reset")) {
                    loadInlineThemeEditorColors(theme.colors)
                    themeEditError = ""
                }
                .controlSize(.small)
                .accessibilityLabel(localization.tr("Reset"))
                .accessibilityHint(localization.tr("Restore saved colors for this theme"))

                Spacer(minLength: 8)

                Button(localization.tr("Cancel")) {
                    editingThemePluginID = nil
                    themeEditError = ""
                }
                .controlSize(.small)
                .accessibilityLabel(localization.tr("Cancel"))

                Button(localization.tr("Save & Apply")) {
                    saveInlineUserThemeColors(for: theme)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(localization.tr("Save & Apply"))
                .accessibilityHint(localization.tr("Save updated colors to this theme manifest and apply live"))
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(WorkbenchPalette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(WorkbenchPalette.line.opacity(0.85), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func inlineThemeColorRow(_ label: String, selection: Binding<Color>) -> some View {
        let hexString = TreeSheetsColor.cssHex(FormatInspectorView.nativeColor(from: selection.wrappedValue))
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 12))
            Spacer(minLength: 8)
            Text(hexString)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(WorkbenchPalette.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(WorkbenchPalette.subtle, in: RoundedRectangle(cornerRadius: 4))
            ColorPicker("", selection: selection, supportsOpacity: false)
                .labelsHidden()
                .accessibilityLabel(label)
                .accessibilityValue(hexString)
        }
    }

    private func loadInlineThemeEditorColors(_ draft: ColorPreferencesDraft) {
        themeEditCursorColor = FormatInspectorView.swiftUIColor(from: draft.cursorColor)
        themeEditHoverShadowColor = FormatInspectorView.swiftUIColor(from: draft.hoverShadowColor)
        themeEditSearchColor = FormatInspectorView.swiftUIColor(from: draft.searchColor)
        themeEditLinkColor = FormatInspectorView.swiftUIColor(from: draft.linkColor)
        themeEditOperationColor = FormatInspectorView.swiftUIColor(from: draft.operationColor)
        themeEditVarAssignColor = FormatInspectorView.swiftUIColor(from: draft.varAssignColor)
        themeEditVarReadColor = FormatInspectorView.swiftUIColor(from: draft.varReadColor)
        themeEditViewColor = FormatInspectorView.swiftUIColor(from: draft.viewColor)
        themeEditCustomColor = FormatInspectorView.swiftUIColor(from: draft.customColor)
    }

    private func saveInlineUserThemeColors(for theme: ThemePlugin) {
        themeEditError = ""
        errorBanner = ""
        let draft = ColorPreferencesDraft(
            cursorColor: FormatInspectorView.nativeColor(from: themeEditCursorColor),
            hoverShadowColor: FormatInspectorView.nativeColor(from: themeEditHoverShadowColor),
            searchColor: FormatInspectorView.nativeColor(from: themeEditSearchColor),
            linkColor: FormatInspectorView.nativeColor(from: themeEditLinkColor),
            operationColor: FormatInspectorView.nativeColor(from: themeEditOperationColor),
            varAssignColor: FormatInspectorView.nativeColor(from: themeEditVarAssignColor),
            varReadColor: FormatInspectorView.nativeColor(from: themeEditVarReadColor),
            viewColor: FormatInspectorView.nativeColor(from: themeEditViewColor),
            customColor: FormatInspectorView.nativeColor(from: themeEditCustomColor)
        )
        do {
            _ = try workbench.updateUserThemePluginColors(
                pluginID: theme.id,
                colors: draft,
                applyImmediately: true
            )
            editingThemePluginID = nil
        } catch {
            themeEditError = error.localizedDescription
        }
    }

    @ViewBuilder
    private func inlineUserTransitionCustomizerCard(for plugin: any HierarchyTransitionPlugin) -> some View {
        let liveDurationMs = Int((transitionEditDuration * 1000.0).rounded())
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 11.5))
                    .foregroundStyle(WorkbenchPalette.accent)
                Text(localization.tr("Customize Transition"))
                    .font(.system(size: 12, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text(localization.tr("Display Name"))
                        .font(.system(size: 12))
                        .frame(width: 110, alignment: .leading)
                    TextField(localization.tr("Display Name"), text: $transitionEditDisplayName)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .accessibilityLabel(localization.tr("Display Name"))
                }

                HStack(spacing: 10) {
                    Text(localization.tr("Duration"))
                        .font(.system(size: 12))
                        .frame(width: 110, alignment: .leading)
                    Slider(
                        value: $transitionEditDuration,
                        in: TransitionPluginEditor.minDuration...TransitionPluginEditor.maxDuration,
                        step: 0.01
                    )
                    .controlSize(.small)
                    .accessibilityLabel(localization.tr("Duration"))
                    .accessibilityValue("\(liveDurationMs) ms")
                    Text("\(liveDurationMs) ms")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.secondary)
                        .frame(width: 56, alignment: .trailing)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(WorkbenchPalette.subtle, in: RoundedRectangle(cornerRadius: 4))
                }

                HStack(spacing: 10) {
                    Text(localization.tr("Base Preset"))
                        .font(.system(size: 12))
                        .frame(width: 110, alignment: .leading)
                    Picker("", selection: $transitionEditBasePreset) {
                        ForEach(TransitionPluginEditor.basePresetOptions, id: \.id) { option in
                            Text(localization.tr(option.titleKey)).tag(option.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .accessibilityLabel(localization.tr("Base Preset"))
                    Spacer(minLength: 8)
                }

                Toggle(
                    localization.tr("Respect Reduce Motion"),
                    isOn: $transitionEditRespectsReduceMotion
                )
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 12))
                .accessibilityLabel(localization.tr("Respect Reduce Motion"))
            }

            if !transitionEditError.isEmpty {
                Text(transitionEditError)
                    .font(.caption)
                    .foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button(localization.tr("Reset")) {
                    loadInlineTransitionEditorValues(for: plugin)
                    transitionEditError = ""
                }
                .controlSize(.small)
                .accessibilityLabel(localization.tr("Reset"))
                .accessibilityHint(localization.tr("Restore saved settings for this transition"))

                Spacer(minLength: 8)

                Button(localization.tr("Cancel")) {
                    editingTransitionPluginID = nil
                    transitionEditError = ""
                    resetInlineTransitionShaderEditorState()
                }
                .controlSize(.small)
                .accessibilityLabel(localization.tr("Cancel"))

                Button(localization.tr("Save")) {
                    saveInlineUserTransitionSettings(for: plugin)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(localization.tr("Save"))
                .accessibilityHint(localization.tr("Save updated settings to this transition manifest"))
            }

            if plugin.customFragmentShaderSource != nil {
                let effectiveShaderError = transitionShaderCompileError ?? workbench.pluginShaderErrorsByID[plugin.id]
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        toggleInlineTransitionShaderEditor(for: plugin)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: showTransitionShaderEditor ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(WorkbenchPalette.secondary)
                            Text(localization.tr("Edit Metal Shader"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(WorkbenchPalette.text)
                            if let shaderErr = effectiveShaderError {
                                HStack(spacing: 3) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.system(size: 9.5, weight: .semibold))
                                    Text(localization.tr("Shader Error"))
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                .foregroundStyle(Color.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                                .help(shaderErr)
                            } else {
                                HStack(spacing: 3) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 9.5, weight: .semibold))
                                    Text(localization.tr("Shader OK"))
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                .foregroundStyle(Color.green)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.14), in: Capsule())
                            }
                            Spacer(minLength: 8)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(localization.tr("Edit Metal Shader"))
                    .accessibilityHint(localization.tr("Edit the Metal Shading Language fragment shader for this transition"))

                    if showTransitionShaderEditor {
                        TextEditor(text: $transitionShaderSourceDraft)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(height: 140)
                            .scrollContentBackground(.hidden)
                            .padding(4)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(WorkbenchPalette.chrome)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(
                                        effectiveShaderError != nil
                                            ? Color.orange.opacity(0.65)
                                            : WorkbenchPalette.line.opacity(0.85),
                                        lineWidth: 1
                                    )
                            )
                            .accessibilityLabel(localization.tr("Metal Shader Source"))
                            .accessibilityHint(localization.tr("Edit the Metal Shading Language fragment shader for this transition"))

                        if let shaderErr = effectiveShaderError {
                            Text(shaderErr)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Color.orange)
                                .lineLimit(3)
                                .fixedSize(horizontal: false, vertical: true)
                                .help(shaderErr)
                        }

                        if !transitionShaderStatusError.isEmpty {
                            Text(transitionShaderStatusError)
                                .font(.caption)
                                .foregroundStyle(Color.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        HStack(spacing: 8) {
                            if !transitionShaderEntryPoint.isEmpty {
                                Text(transitionShaderEntryPoint)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(WorkbenchPalette.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            if plugin.defaultDuration > 0.001 {
                                Button {
                                    errorBanner = ""
                                    _ = workbench.previewTransitionPlugin(id: plugin.id)
                                } label: {
                                    Label(localization.tr("Preview"), systemImage: "play.fill")
                                }
                                .controlSize(.small)
                                .disabled(workbench.activeDocument == nil)
                                .accessibilityLabel(
                                    localization.tr("Preview %s").replacingOccurrences(of: "%s", with: plugin.displayName)
                                )
                                .accessibilityHint(localization.tr("Preview"))
                            }
                            Button(localization.tr("Save & Compile")) {
                                saveAndCompileInlineTransitionShader(for: plugin)
                            }
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                            .accessibilityLabel(localization.tr("Save & Compile"))
                            .accessibilityHint(localization.tr("Save Metal shader source and compile live on GPU"))
                        }
                    }
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(WorkbenchPalette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(WorkbenchPalette.line.opacity(0.85), lineWidth: 1)
        )
    }

    private func resetInlineTransitionShaderEditorState() {
        showTransitionShaderEditor = false
        transitionShaderSourceDraft = ""
        transitionShaderEntryPoint = ""
        transitionShaderCompileError = nil
        transitionShaderStatusError = ""
    }

    private func toggleInlineTransitionShaderEditor(for plugin: any HierarchyTransitionPlugin) {
        if showTransitionShaderEditor {
            showTransitionShaderEditor = false
            transitionShaderStatusError = ""
            return
        }
        transitionShaderStatusError = ""
        do {
            let loaded = try workbench.readUserTransitionShaderSource(pluginID: plugin.id)
            transitionShaderSourceDraft = loaded.source
            transitionShaderEntryPoint = loaded.entryPoint
            transitionShaderCompileError = workbench.pluginShaderErrorsByID[plugin.id]
            showTransitionShaderEditor = true
        } catch {
            transitionShaderStatusError = error.localizedDescription
            showTransitionShaderEditor = true
        }
    }

    private func saveAndCompileInlineTransitionShader(for plugin: any HierarchyTransitionPlugin) {
        transitionShaderStatusError = ""
        errorBanner = ""
        do {
            let compileErr = try workbench.updateUserTransitionShaderSource(
                pluginID: plugin.id,
                source: transitionShaderSourceDraft
            )
            transitionShaderCompileError = compileErr
        } catch {
            transitionShaderStatusError = error.localizedDescription
        }
    }

    private func loadInlineTransitionEditorValues(for plugin: any HierarchyTransitionPlugin) {
        transitionEditDisplayName = plugin.displayName
        let clampedDuration = max(
            TransitionPluginEditor.minDuration,
            min(TransitionPluginEditor.maxDuration, plugin.defaultDuration)
        )
        transitionEditDuration = (clampedDuration * 100.0).rounded() / 100.0
        let rawBasePreset = (plugin as? CustomMetalTransitionPlugin)?.basePlugin.id ?? SmoothCameraZoomTransitionPlugin.pluginID
        transitionEditBasePreset = TransitionPluginEditor.normalizeBasePreset(rawBasePreset) ?? SmoothCameraZoomTransitionPlugin.pluginID
        transitionEditRespectsReduceMotion = plugin.respectsReduceMotionByFallingBackToCrossfade
    }

    private func saveInlineUserTransitionSettings(for plugin: any HierarchyTransitionPlugin) {
        transitionEditError = ""
        errorBanner = ""
        do {
            _ = try workbench.updateUserTransitionPluginSettings(
                pluginID: plugin.id,
                displayName: transitionEditDisplayName,
                duration: transitionEditDuration,
                basePreset: transitionEditBasePreset,
                respectsReduceMotion: transitionEditRespectsReduceMotion
            )
            editingTransitionPluginID = nil
            resetInlineTransitionShaderEditorState()
        } catch {
            transitionEditError = error.localizedDescription
        }
    }

    @ViewBuilder
    private func inlineUserScriptCustomizerCard(for plugin: ScriptPlugin) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 11.5))
                    .foregroundStyle(WorkbenchPalette.accent)
                Text(localization.tr("Customize Script"))
                    .font(.system(size: 12, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text(localization.tr("Display Name"))
                        .font(.system(size: 12))
                        .frame(width: 110, alignment: .leading)
                    TextField(localization.tr("Display Name"), text: $scriptEditDisplayName)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .accessibilityLabel(localization.tr("Display Name"))
                }

                HStack(spacing: 10) {
                    Text(localization.tr("Description"))
                        .font(.system(size: 12))
                        .frame(width: 110, alignment: .leading)
                    TextField(localization.tr("Description"), text: $scriptEditDescription)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .accessibilityLabel(localization.tr("Description"))
                }

                HStack(spacing: 10) {
                    Text(localization.tr("Author"))
                        .font(.system(size: 12))
                        .frame(width: 110, alignment: .leading)
                    TextField(localization.tr("Author"), text: $scriptEditAuthor)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .accessibilityLabel(localization.tr("Author"))
                }

                HStack(spacing: 10) {
                    Text(localization.tr("Version"))
                        .font(.system(size: 12))
                        .frame(width: 110, alignment: .leading)
                    TextField(localization.tr("Version"), text: $scriptEditVersion)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .accessibilityLabel(localization.tr("Version"))
                }
            }

            if !scriptEditError.isEmpty {
                Text(scriptEditError)
                    .font(.caption)
                    .foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button(localization.tr("Reset")) {
                    loadInlineScriptEditorValues(for: plugin)
                    scriptEditError = ""
                }
                .controlSize(.small)
                .accessibilityLabel(localization.tr("Reset"))
                .accessibilityHint(localization.tr("Restore saved metadata for this script"))

                Spacer(minLength: 8)

                Button(localization.tr("Cancel")) {
                    editingScriptPluginID = nil
                    scriptEditError = ""
                    resetInlineScriptSourceEditorState()
                }
                .controlSize(.small)
                .accessibilityLabel(localization.tr("Cancel"))

                Button(localization.tr("Save")) {
                    saveInlineUserScriptMetadata(for: plugin)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(localization.tr("Save"))
                .accessibilityHint(localization.tr("Save updated metadata to this script manifest"))
            }

            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    toggleInlineScriptSourceEditor(for: plugin)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showScriptSourceEditor ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(WorkbenchPalette.secondary)
                        Text(localization.tr("Edit Lobster Script"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WorkbenchPalette.text)
                        pluginBadge(plugin.scriptFile, tint: WorkbenchPalette.secondary, fill: WorkbenchPalette.subtle)
                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(localization.tr("Edit Lobster Script"))
                .accessibilityHint(localization.tr("Edit the Lobster source code for this script plugin"))

                if showScriptSourceEditor {
                    TextEditor(text: $scriptSourceDraft)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(height: 140)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(WorkbenchPalette.chrome)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(WorkbenchPalette.line.opacity(0.85), lineWidth: 1)
                        )
                        .accessibilityLabel(localization.tr("Lobster Script Source"))
                        .accessibilityHint(localization.tr("Edit the Lobster source code for this script plugin"))

                    if !scriptSourceStatusError.isEmpty {
                        Text(scriptSourceStatusError)
                            .font(.caption)
                            .foregroundStyle(Color.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 8) {
                        Spacer(minLength: 8)
                        Button(localization.tr("Save Script")) {
                            saveInlineUserScriptSource(for: plugin, runImmediately: false)
                        }
                        .controlSize(.small)
                        .accessibilityLabel(localization.tr("Save Script"))
                        .accessibilityHint(localization.tr("Save updated Lobster script source to disk"))

                        Button(localization.tr("Save & Run")) {
                            saveInlineUserScriptSource(for: plugin, runImmediately: true)
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .disabled(
                            workbench.activeDocument == nil
                                || !workbench.isScriptPluginEnabled(plugin.id)
                                || isRunningScript
                        )
                        .accessibilityLabel(localization.tr("Save & Run"))
                        .accessibilityHint(localization.tr("Save updated Lobster script source and run it on the active sheet"))
                    }
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(WorkbenchPalette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(WorkbenchPalette.line.opacity(0.85), lineWidth: 1)
        )
    }

    private func resetInlineScriptSourceEditorState() {
        showScriptSourceEditor = false
        scriptSourceDraft = ""
        scriptSourceStatusError = ""
    }

    private func toggleInlineScriptSourceEditor(for plugin: ScriptPlugin) {
        if showScriptSourceEditor {
            showScriptSourceEditor = false
            scriptSourceStatusError = ""
            return
        }
        scriptSourceStatusError = ""
        do {
            let loaded = try workbench.readUserScriptSource(pluginID: plugin.id)
            scriptSourceDraft = loaded.source
            showScriptSourceEditor = true
        } catch {
            scriptSourceStatusError = error.localizedDescription
            showScriptSourceEditor = true
        }
    }

    private func saveInlineUserScriptSource(for plugin: ScriptPlugin, runImmediately: Bool) {
        scriptSourceStatusError = ""
        errorBanner = ""
        do {
            _ = try workbench.updateUserScriptSource(
                pluginID: plugin.id,
                source: scriptSourceDraft,
                runImmediately: false
            )
            if runImmediately {
                runScriptPluginFromManager(pluginID: plugin.id)
            }
        } catch {
            scriptSourceStatusError = error.localizedDescription
        }
    }

    private func loadInlineScriptEditorValues(for plugin: ScriptPlugin) {
        scriptEditDisplayName = plugin.displayName
        scriptEditDescription = plugin.descriptionText
        scriptEditAuthor = plugin.author
        scriptEditVersion = plugin.version
    }

    private func saveInlineUserScriptMetadata(for plugin: ScriptPlugin) {
        scriptEditError = ""
        errorBanner = ""
        do {
            _ = try workbench.updateUserScriptPluginMetadata(
                pluginID: plugin.id,
                displayName: scriptEditDisplayName,
                description: scriptEditDescription,
                author: scriptEditAuthor,
                version: scriptEditVersion
            )
            editingScriptPluginID = nil
            resetInlineScriptSourceEditorState()
        } catch {
            scriptEditError = error.localizedDescription
        }
    }

    private func runScriptPluginFromManager(pluginID: String) {
        errorBanner = ""
        isRunningScript = true
        Task { @MainActor in
            defer { isRunningScript = false }
            do {
                _ = try await workbench.runScriptPlugin(id: pluginID)
                workbench.bumpRevision()
            } catch {
                errorBanner = error.localizedDescription
            }
        }
    }

    private func exportPluginFromManager(kind: String, id: String) {
        errorBanner = ""
        do {
            _ = try workbench.promptExportUserPlugin(kind: kind, id: id)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func backupAllUserPluginsFromManager() {
        errorBanner = ""
        do {
            _ = try workbench.exportAllUserPlugins(to: nil)
        } catch {
            errorBanner = localization.tr(error.localizedDescription)
        }
    }

    private func restoreUserPluginsBackupFromManager() {
        errorBanner = ""
        do {
            _ = try workbench.restoreUserPluginsBackup(from: nil, emitStatus: true)
        } catch {
            errorBanner = localization.tr("Plugin install failed: %s")
                .replacingOccurrences(of: "%s", with: error.localizedDescription)
        }
    }

    private func uninstallPluginFromManager(kind: String, id: String) {
        errorBanner = ""
        do {
            _ = try workbench.uninstallUserPlugin(kind: kind, id: id)
            if kind == "theme" && editingThemePluginID == id {
                editingThemePluginID = nil
                themeEditError = ""
            }
            if kind == "transition" && editingTransitionPluginID == id {
                editingTransitionPluginID = nil
                transitionEditError = ""
                resetInlineTransitionShaderEditorState()
            }
            if kind == "script" && editingScriptPluginID == id {
                editingScriptPluginID = nil
                scriptEditError = ""
                resetInlineScriptSourceEditorState()
            }
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func editPluginSourceFromManager(kind: UserPluginKind, id: String) {
        errorBanner = ""
        _ = workbench.openPluginSourceFileInEditor(pluginID: id, kind: kind)
    }

    private func duplicateBuiltInPluginFromManager(kind: UserPluginKind, sourceID: String) {
        errorBanner = ""
        do {
            _ = try workbench.duplicateBuiltInPlugin(kind: kind, sourceID: sourceID)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func duplicateUserPluginFromManager(kind: UserPluginKind, sourceID: String) {
        errorBanner = ""
        do {
            _ = try workbench.duplicateUserPlugin(kind: kind, sourceID: sourceID)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    @ViewBuilder
    private func colorPreferenceRow(_ label: String, selection: Binding<Color>) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.system(size: 13))
            Spacer()
            ColorPicker("", selection: selection, supportsOpacity: false)
                .labelsHidden()
        }
    }

    private func loadColorPreferences(_ draft: ColorPreferencesDraft) {
        prefCursorColor = FormatInspectorView.swiftUIColor(from: draft.cursorColor)
        prefHoverShadowColor = FormatInspectorView.swiftUIColor(from: draft.hoverShadowColor)
        prefSearchColor = FormatInspectorView.swiftUIColor(from: draft.searchColor)
        prefLinkColor = FormatInspectorView.swiftUIColor(from: draft.linkColor)
        prefOperationColor = FormatInspectorView.swiftUIColor(from: draft.operationColor)
        prefVarAssignColor = FormatInspectorView.swiftUIColor(from: draft.varAssignColor)
        prefVarReadColor = FormatInspectorView.swiftUIColor(from: draft.varReadColor)
        prefViewColor = FormatInspectorView.swiftUIColor(from: draft.viewColor)
        prefCustomColor = FormatInspectorView.swiftUIColor(from: draft.customColor)
    }

    @ViewBuilder
    private func dialogButtons(primaryTitle: String, onPrimary: @escaping () -> Void) -> some View {
        HStack {
            Spacer()
            Button(localization.tr("Cancel"), role: .cancel) {
                closeSheet(wasCancelled: true)
            }
            .keyboardShortcut(.cancelAction)
            Button(primaryTitle) {
                onPrimary()
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    private func submitEditHyperlink() {
        do {
            // `upstream/src/document.h:3916-3926`: trim whitespace, apply link, and report unmatched internal target.
            _ = try workbench.commitHyperlink(target: textFieldInput, internalLink: internalLinkToggle)
            closeSheet()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func submitFilterDateRange() {
        guard let doc = workbench.activeDocument else { closeSheet(); return }
        do {
            let fOpts = FilterOptions(
                union: workbench.settings.filterUnion,
                showSubgrids: workbench.settings.filterShowSubgrids,
                showRows: workbench.settings.filterShowRows
            )
            try doc.applyFilter(
                .dateRange(from: textFieldInput, to: secondaryTextInput),
                options: fOpts,
                variables: workbench.variables(for: doc)
            )
            workbench.bumpRevision()
            closeSheet()
        } catch {
            errorBanner = localization.tr(error.localizedDescription)
        }
    }

    private func submitGridSize(isSubgrid: Bool) {
        do {
            try workbench.submitGridSizePrompt(isSubgrid: isSubgrid)
            closeSheet()
        } catch {
            errorBanner = localization.tr("Enter rows and columns between 1 and 256.")
        }
    }

    private func submitPageSetup() {
        guard let doc = workbench.activeDocument else { closeSheet(); return }
        let marginVal = Double(marginText) ?? 0.0
        let scaleVal = Double(printScaleText) ?? 0.0
        let candidate = PrintSettings(
            paper: selectedPaper,
            landscape: landscapeToggle,
            marginMM: max(0.0, marginVal),
            scaleWidthPixels: max(0.0, scaleVal),
            printHorizontalPages: max(1, printHorizontalPagesValue),
            printVerticalPages: max(1, printVerticalPagesValue)
        )
        do {
            _ = try TreeSheetsVectorPDFRenderer.computeTilingPlan(
                documentSize: CGSize(width: 400, height: 400),
                settings: candidate
            )
            doc.printing = candidate
            workbench.bumpRevision()
            closeSheet()
        } catch {
            errorBanner = localization.tr("The margins must leave space on the page.")
        }
    }

    private func submitNumberPrompt(kind: NumberPromptKind) {
        guard let val = Int(textFieldInput.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            errorBanner = localization.tr("Enter a valid whole number.")
            return
        }
        if kind == .defaultColumnWidth {
            workbench.setDefaultColumnWidth(val)
            closeSheet()
        } else {
            do {
                try workbench.applyPrintScaleDialog(value: val)
                closeSheet()
            } catch {
                errorBanner = error.localizedDescription
            }
        }
    }

    private func submitFontPrompt(isFixed: Bool) {
        _ = workbench.applyFontSettings(
            isFixedFont: isFixed,
            fontFamily: textFieldInput,
            pointSize: intValue1
        )
        closeSheet()
    }

    private func submitSaveTemplate() {
        do {
            _ = try workbench.saveCurrentDocumentAsTemplate(named: textFieldInput)
            closeSheet()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func toggleRecordKeystroke() {
        if isRecordingKeystroke {
            stopRecordingKeystroke()
            return
        }
        isRecordingKeystroke = true
        keyRecorderMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let recorded = ShortcutManager.shortcut(from: event)
            if recorded == "ESC" {
                stopRecordingKeystroke()
                return nil
            }
            if !recorded.isEmpty {
                shortcutKeyInput = recorded
                stopRecordingKeystroke()
            }
            return nil
        }
    }

    private func stopRecordingKeystroke() {
        if let mon = keyRecorderMonitor {
            NSEvent.removeMonitor(mon)
            keyRecorderMonitor = nil
        }
        isRecordingKeystroke = false
    }

    private func submitOpenEncrypted() {
        if workbench.attemptUnlockPendingEncryptedDialog(password: passwordInput) {
            errorBanner = ""
            closeSheet()
        } else {
            errorBanner = workbench.encryptedDialogErrorMessage
            passwordInput = ""
            scheduleInitialFocusAndSelectAll()
        }
    }

    private func submitSetPassword() {
        if let err = workbench.applySetPasswordDialog(
            password: passwordInput,
            confirm: confirmPasswordInput,
            for: workbench.activeDocument
        ) {
            errorBanner = err
            return
        }
        closeSheet()
    }

    private func submitResizeImageInView(minW: Int, maxW: Int) {
        guard let val = Double(textFieldInput.trimmingCharacters(in: .whitespacesAndNewlines)),
              val >= Double(minW), val <= Double(maxW) else {
            errorBanner = "Enter a width between \(minW) and \(maxW) px."
            return
        }
        if let doc = workbench.activeDocument {
            doc.resizePictureInView(toPixelWidth: val)
            workbench.syncLinkedViews(from: doc)
        }
        workbench.bumpRevision()
        closeSheet()
    }

    private func submitScaleOrResample(mode: ImageSizePromptMode) {
        guard let doc = workbench.activeDocument,
              let val = Int(textFieldInput.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            errorBanner = localization.tr("Enter a valid whole number.")
            return
        }
        do {
            try workbench.applyScaleOrResampleImageDialog(mode: mode, value: val, for: doc)
            closeSheet()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func runLobsterSnippet() {
        errorBanner = ""
        isRunningScript = true
        let codeToRun = scriptCode
        Task { @MainActor in
            defer { isRunningScript = false }
            do {
                _ = try await workbench.runLobsterScriptFromEditor(code: codeToRun)
                workbench.focusActiveCanvas()
            } catch {
                errorBanner = error.localizedDescription
            }
        }
    }
}
