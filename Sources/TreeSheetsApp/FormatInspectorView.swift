import AppKit
import SwiftUI
import TreeSheetsCore

enum InspectorAppearancePickerKind: String, Identifiable, Equatable, Sendable {
    case cell = "Cell"
    case text = "Text"
    case border = "Border"
    case symbol = "Image"
    var id: String { rawValue }
}

struct FormatInspectorView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization

    @State private var formulaDraft: String = ""
    @State private var formulaFocused: Bool = false
    @State private var formulaRequestToken: Int = 0
    @State private var shouldFocusFormula: Bool = false
    @State private var formulaAutocomplete = FormulaAutocompleteState()
    @State private var formulaCaretUTF16: Int = 0
    @State private var formulaApplyCaretUTF16: Int? = nil
    @State private var formulaApplyCaretToken: Int = 0
    @State private var hoveredCompletionIndex: Int? = nil
    @FocusState private var focusedSwatch: InspectorAppearancePickerKind?

    var body: some View {
        let _ = workbench.revisionToken
        let doc = workbench.activeDocument
        let sel = doc?.doc.selection
        let hasSelection = (sel != nil && (sel?.w ?? 0) > 0 && (sel?.h ?? 0) > 0)
        let one = doc?.one
        let onePath = doc?.onePath
        let selectionIdentity = "\(doc?.id ?? "")/\(onePath?.map(String.init).joined(separator: ".") ?? "none"):\(one?.text ?? "")"

        VStack(spacing: 0) {
            // Header (`43pt` height, `FormatInspector.tsx` lines 151–155 & `style.css` lines 102, 111–115)
            HStack {
                Text(localization.tr("Format"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(WorkbenchPalette.text)
                Spacer()
                WorkbenchToolButton(
                    icon: .close,
                    tooltip: localization.tr("Close inspector"),
                    width: 30,
                    height: 30,
                    iconSize: 14
                ) { _ in
                    workbench.closeInspector()
                }
            }
            .padding(.leading, 17)
            .padding(.trailing, 14)
            .frame(height: 43)
            .background(WorkbenchPalette.chrome)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(WorkbenchPalette.line)
                    .frame(height: 1)
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    if !hasSelection {
                        Text(localization.tr("Select a cell to format it."))
                            .font(.system(size: 12))
                            .foregroundStyle(WorkbenchPalette.secondary)
                            .padding(.top, 14)
                    }

                    // 1. Image Section (`PictureSection` in `FormatInspector.tsx` lines 100–133 & `style.css` lines 145–148)
                    if let doc, let path = onePath, let metrics = workbench.photoMetrics(in: doc, at: path) {
                        formatSection(title: localization.tr("Image")) {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 5) {
                                    Text(localization.tr("Size in this view"))
                                        .font(.system(size: 12))
                                        .foregroundStyle(WorkbenchPalette.secondary)
                                    Spacer(minLength: 5)
                                    Text("\(metrics.shownWidth) × \(metrics.shownHeight) px")
                                        .font(.system(size: 12).monospacedDigit())
                                        .foregroundStyle(WorkbenchPalette.text)
                                }
                                HStack(spacing: 5) {
                                    Text(localization.tr("Original pixels"))
                                        .font(.system(size: 12))
                                        .foregroundStyle(WorkbenchPalette.secondary)
                                    Spacer(minLength: 5)
                                    Text("\(metrics.pixelWidth) × \(metrics.pixelHeight) px")
                                        .font(.system(size: 12).monospacedDigit())
                                        .foregroundStyle(WorkbenchPalette.text)
                                }
                                .padding(.bottom, 5)

                                WorkbenchPanelButton(
                                    title: localization.tr("Resize in this view…"),
                                    disabled: metrics.pixelWidth <= 0 || metrics.pixelHeight <= 0,
                                    fullWidth: true
                                ) {
                                    workbench.runCommand("IMGRESIZE")
                                }

                                HStack(spacing: 6) {
                                    WorkbenchPanelButton(
                                        title: localization.tr("Reset"),
                                        disabled: abs(metrics.viewScale - 1.0) < 0.001,
                                        fullWidth: true
                                    ) {
                                        workbench.runCommand("IMAGESCN")
                                    }

                                    WorkbenchPanelButton(
                                        title: localization.tr("Remove"),
                                        fullWidth: true
                                    ) {
                                        workbench.runCommand("IMAGER")
                                    }
                                }
                            }
                        }
                    }

                    // 2. Text Style Section (`FormatInspector.tsx` lines 159–166)
                    formatSection(title: localization.tr("Text style")) {
                        VStack(alignment: .leading, spacing: 7) {
                            segmentedBar {
                                styleSegment(icon: .bold, state: doc?.styleState(for: .bold) ?? .off, command: "BOLD", tooltip: "\(localization.tr("Bold")) (⌘B)", disabled: !hasSelection)
                                styleSegment(icon: .italic, state: doc?.styleState(for: .italic) ?? .off, command: "ITALIC", tooltip: "\(localization.tr("Italic")) (⌘I)", disabled: !hasSelection)
                                styleSegment(icon: .underline, state: doc?.styleState(for: .underline) ?? .off, command: "UNDERLINE", tooltip: "\(localization.tr("Underline")) (⌘U)", disabled: !hasSelection)
                                styleSegment(icon: .strikethrough, state: doc?.styleState(for: .strikethrough) ?? .off, command: "STRIKETHROUGH", tooltip: "\(localization.tr("Strikethrough")) (⌘T)", disabled: !hasSelection)
                                styleSegment(icon: .typewriter, state: doc?.styleState(for: .fixed) ?? .off, command: "TT", tooltip: "\(localization.tr("Monospace")) (⌥⌘T)", disabled: !hasSelection)
                            }

                            HStack(spacing: 2) {
                                WorkbenchToolButton(
                                    icon: .link,
                                    caption: localization.tr("Link"),
                                    captionFontSize: 12,
                                    tooltip: "\(localization.tr("Link")) (⌘K)",
                                    pressed: doc?.selectionHasLink ?? false,
                                    disabled: one == nil,
                                    height: 25,
                                    iconSize: 15
                                ) { recursive in
                                    workbench.runCommand("HYPERLINK", recursive: recursive)
                                }

                                WorkbenchToolButton(
                                    icon: .note,
                                    caption: localization.tr("Note"),
                                    captionFontSize: 12,
                                    tooltip: "\(localization.tr("Edit Note…")) (⌘E)",
                                    pressed: doc?.selectionHasNote ?? false,
                                    disabled: one == nil && !(sel?.isThin ?? false),
                                    height: 25,
                                    iconSize: 15
                                ) { recursive in
                                    workbench.runCommand("EDITNOTE", recursive: recursive)
                                }
                            }
                        }
                    }

                    // 3. Alignment Section (`FormatInspector.tsx` lines 167–171)
                    formatSection(title: localization.tr("Alignment")) {
                        let hState: (align: UInt8?, mixed: Bool) = doc?.horizontalAlignmentState() ?? (align: nil, mixed: false)
                        let vState: (valign: UInt8?, mixed: Bool) = doc?.verticalAlignmentState() ?? (valign: nil, mixed: false)

                        VStack(alignment: .leading, spacing: 7) {
                            segmentedBar {
                                alignSegment(icon: .alignauto, active: !hState.mixed && hState.align == 0, mixed: hState.mixed, command: "ALIGNAUTO", tooltip: "\(localization.tr("Align Auto")) (⇧⌘D)", disabled: !hasSelection)
                                alignSegment(icon: .alignleft, active: !hState.mixed && hState.align == 1, mixed: false, command: "ALIGNLEFT", tooltip: "\(localization.tr("Align Left")) (⇧⌘L)", disabled: !hasSelection)
                                alignSegment(icon: .aligncenter, active: !hState.mixed && hState.align == 2, mixed: false, command: "ALIGNCENTER", tooltip: "\(localization.tr("Align Center")) (⇧⌘E)", disabled: !hasSelection)
                                alignSegment(icon: .alignright, active: !hState.mixed && hState.align == 3, mixed: false, command: "ALIGNRIGHT", tooltip: "\(localization.tr("Align Right")) (⇧⌘R)", disabled: !hasSelection)
                            }

                            segmentedBar {
                                alignSegment(icon: .valignauto, active: !vState.mixed && vState.valign == 0, mixed: vState.mixed, command: "VALIGNAUTO", tooltip: localization.tr("Vertical Align Auto"), disabled: !hasSelection)
                                alignSegment(icon: .aligntop, active: !vState.mixed && vState.valign == 1, mixed: false, command: "ALIGNTOP", tooltip: localization.tr("Align Top"), disabled: !hasSelection)
                                alignSegment(icon: .alignmiddle, active: !vState.mixed && vState.valign == 2, mixed: false, command: "ALIGNMIDDLE", tooltip: localization.tr("Align Middle"), disabled: !hasSelection)
                                alignSegment(icon: .alignbottom, active: !vState.mixed && vState.valign == 3, mixed: false, command: "ALIGNBOTTOM", tooltip: localization.tr("Align Bottom"), disabled: !hasSelection)
                            }
                        }
                    }

                    // 4. Cell Appearance Section (`Appearance` in `FormatInspector.tsx` lines 20–85)
                    formatSection(title: localization.tr("Cell appearance")) {
                        appearanceContent(doc: doc, one: one, hasSelection: hasSelection)
                    }

                    // 5. Formula Bar Section (`FormatInspector.tsx` lines 173–193 & `upstream/src/tsframe.h:28-41, 1210-1252`)
                    formatSection(title: localization.label("Formula bar"), showBottomBorder: false) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 0) {
                                WorkbenchTextField(
                                    fieldIdentifier: "formula",
                                    text: $formulaDraft,
                                    accessibilityLabelText: localization.label("Formula bar"),
                                    isDisabled: one == nil,
                                    focusToken: formulaRequestToken,
                                    shouldRequestFocus: shouldFocusFormula,
                                    applyCaretUTF16: formulaApplyCaretUTF16,
                                    applyCaretToken: formulaApplyCaretToken,
                                    onFocusChange: { isFocused in
                                        if formulaFocused != isFocused {
                                            formulaFocused = isFocused
                                        }
                                        if isFocused {
                                            if workbench.activeInspectorPicker != nil {
                                                workbench.activeInspectorPicker = nil
                                            }
                                            formulaAutocomplete.reset(availableNames: computeFormulaAvailableNames())
                                            let nextLen = (formulaDraft as NSString).length
                                            if formulaCaretUTF16 != nextLen {
                                                formulaCaretUTF16 = nextLen
                                            }
                                            formulaAutocomplete.update(
                                                text: formulaDraft,
                                                caretUTF16: nextLen,
                                                isFocused: true,
                                                isComposing: false,
                                                resetDismissed: true
                                            )
                                        } else {
                                            if shouldFocusFormula {
                                                shouldFocusFormula = false
                                            }
                                            if !formulaAutocomplete.suggestions.isEmpty {
                                                formulaAutocomplete.suggestions = []
                                            }
                                            if formulaAutocomplete.selectedIndex != nil {
                                                formulaAutocomplete.selectedIndex = nil
                                            }
                                            if formulaAutocomplete.dismissed {
                                                formulaAutocomplete.dismissed = false
                                            }
                                            if hoveredCompletionIndex != nil {
                                                hoveredCompletionIndex = nil
                                            }
                                            syncDrafts()
                                        }
                                    },
                                    onTextAndCaretChange: { nextText, caret, isComposing in
                                        if !formulaFocused {
                                            formulaFocused = true
                                            formulaAutocomplete.reset(availableNames: computeFormulaAvailableNames())
                                        }
                                        formulaCaretUTF16 = caret
                                        formulaAutocomplete.update(
                                            text: nextText,
                                            caretUTF16: caret,
                                            isFocused: true,
                                            isComposing: isComposing,
                                            resetDismissed: true
                                        )
                                    },
                                    onMoveUp: {
                                        formulaAutocomplete.moveUp()
                                    },
                                    onMoveDown: {
                                        formulaAutocomplete.moveDown()
                                    },
                                    onReturn: { _ in
                                        if let accepted = formulaAutocomplete.accept(
                                            requireExplicitSelection: true,
                                            text: formulaDraft,
                                            caretUTF16: formulaCaretUTF16
                                        ) {
                                            applyFormulaCompletion(accepted)
                                            return
                                        }
                                        commitFormulaBar()
                                    },
                                    onEscape: {
                                        if formulaAutocomplete.dismiss() {
                                            return
                                        }
                                        formulaDraft = workbench.activeDocument?.one?.text ?? ""
                                        formulaFocused = false
                                        shouldFocusFormula = false
                                        workbench.focusActiveCanvas()
                                    },
                                    onTab: { _ in
                                        if let accepted = formulaAutocomplete.accept(
                                            requireExplicitSelection: false,
                                            text: formulaDraft,
                                            caretUTF16: formulaCaretUTF16
                                        ) {
                                            applyFormulaCompletion(accepted)
                                            return
                                        }
                                        formulaDraft = workbench.activeDocument?.one?.text ?? ""
                                        formulaFocused = false
                                        shouldFocusFormula = false
                                        workbench.focusActiveCanvas()
                                    }
                                )
                                .frame(maxWidth: .infinity)
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(WorkbenchPalette.surface)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(
                                        formulaFocused ? WorkbenchPalette.accent : WorkbenchPalette.line,
                                        lineWidth: formulaFocused ? 1.5 : 1
                                    )
                            )
                            .opacity(one == nil ? 0.5 : 1.0)

                            if formulaFocused && formulaAutocomplete.isVisible {
                                formulaCompletionPopup
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
        .frame(width: 253)
        .background(WorkbenchPalette.chrome)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(WorkbenchPalette.line)
                .frame(width: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(localization.tr("Format"))
        .onAppear {
            syncDrafts()
            if let activeKind = workbench.activeInspectorPicker {
                focusedSwatch = activeKind
            }
        }
        .onChange(of: selectionIdentity) { _, _ in
            // Match `FormatInspector.tsx:175` `key={d.id + '/' + (c ? selectedPath(d.doc).join('.') + ':' + c.text : '')}`:
            // whenever the selected cell or its committed text changes, synchronize `formulaDraft` immediately.
            syncDrafts()
        }
        .onChange(of: workbench.revisionToken) { _, _ in
            if !formulaFocused {
                syncDrafts()
            }
        }
        .onChange(of: workbench.activeDocumentID) { _, _ in
            syncDrafts()
        }
        .onChange(of: workbench.formulaFocusToken) { _, _ in
            shouldFocusFormula = true
            formulaFocused = true
            formulaRequestToken &+= 1
        }
        .onChange(of: workbench.activeInspectorPicker) { _, nextKind in
            if let nextKind {
                focusedSwatch = nextKind
            }
        }
        .onKeyPress(.escape) {
            handleEscapeKey()
            return .handled
        }
        .onExitCommand {
            handleEscapeKey()
        }
    }

    // MARK: - Two-Stage Escape & Formula Commit (`FormatInspector.tsx` lines 41–47, 149–151, 178–191)

    private func handleEscapeKey() {
        if let openKind = workbench.activeInspectorPicker {
            workbench.activeInspectorPicker = nil
            focusedSwatch = openKind
            return
        }
        if formulaFocused {
            if formulaAutocomplete.dismiss() {
                return
            }
            formulaDraft = workbench.activeDocument?.one?.text ?? ""
            formulaFocused = false
            shouldFocusFormula = false
            workbench.focusActiveCanvas()
            return
        }
        workbench.closeInspector()
    }

    private func computeFormulaAvailableNames() -> [String] {
        guard let doc = workbench.activeDocument, let path = doc.onePath else {
            return []
        }
        let evaluated = doc.evaluatedFormulas(variables: workbench.variables(for: doc))
        return TreeSheetsFormulas.availableNames(in: doc.doc, from: path, evaluated: evaluated)
    }

    private func applyFormulaCompletion(_ accepted: (text: String, caretUTF16: Int)) {
        formulaDraft = accepted.text
        formulaCaretUTF16 = accepted.caretUTF16
        formulaApplyCaretUTF16 = accepted.caretUTF16
        formulaApplyCaretToken &+= 1
    }

    private var formulaCompletionPopup: some View {
        let items = formulaAutocomplete.suggestions
        let rowHeight: CGFloat = 24
        let listHeight = min(CGFloat(items.count) * rowHeight + 8, 168)

        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(items.enumerated()), id: \.offset) { idx, suggestion in
                        let isSelected = (formulaAutocomplete.selectedIndex == idx)
                        let isHovered = (hoveredCompletionIndex == idx)
                        HStack(spacing: 6) {
                            Text(suggestion)
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.head)
                                .foregroundStyle(isSelected ? Color.white : WorkbenchPalette.text)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: rowHeight)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(
                                    isSelected
                                        ? WorkbenchPalette.accent
                                        : (isHovered ? WorkbenchPalette.subtle : Color.clear)
                                )
                        )
                        .contentShape(Rectangle())
                        .id(idx)
                        .onHover { hovering in
                            hoveredCompletionIndex = hovering ? idx : (hoveredCompletionIndex == idx ? nil : hoveredCompletionIndex)
                        }
                        .onTapGesture {
                            if let accepted = formulaAutocomplete.accept(
                                index: idx,
                                requireExplicitSelection: false,
                                text: formulaDraft,
                                caretUTF16: formulaCaretUTF16
                            ) {
                                applyFormulaCompletion(accepted)
                            }
                        }
                    }
                }
                .padding(4)
            }
            .frame(height: listHeight)
            .onChange(of: formulaAutocomplete.selectedIndex) { _, nextIdx in
                if let nextIdx {
                    proxy.scrollTo(nextIdx, anchor: .center)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(WorkbenchPalette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(WorkbenchPalette.line, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.14), radius: 6, x: 0, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(localization.tr("Formula completions"))
    }

    private func syncDrafts() {
        let nextText = workbench.activeDocument?.one?.text ?? ""
        if formulaDraft != nextText {
            formulaDraft = nextText
        }
        let nextCaret = (nextText as NSString).length
        if formulaCaretUTF16 != nextCaret {
            formulaCaretUTF16 = nextCaret
        }
        if !formulaFocused {
            if !formulaAutocomplete.suggestions.isEmpty {
                formulaAutocomplete.suggestions = []
            }
            if formulaAutocomplete.selectedIndex != nil {
                formulaAutocomplete.selectedIndex = nil
            }
            if formulaAutocomplete.dismissed {
                formulaAutocomplete.dismissed = false
            }
        }
    }

    private func commitFormulaBar() {
        defer {
            formulaFocused = false
            shouldFocusFormula = false
            formulaAutocomplete.suggestions = []
            formulaAutocomplete.selectedIndex = nil
            formulaAutocomplete.dismissed = false
            workbench.focusActiveCanvas()
        }
        guard let doc = workbench.activeDocument,
              let path = doc.onePath,
              let current = doc.one else {
            return
        }
        let nextText = formulaDraft
        if nextText != current.text {
            doc.change {
                doc.doc.root.modifyCell(at: path) { cell in
                    TreeSheetsRichText.updateText(&cell, next: nextText)
                    if cell.type == 0 || cell.type == 6 {
                        cell.type = (nextText.hasPrefix("=") && nextText.utf16.count > 1) ? 6 : 0
                    }
                }
            }
            workbench.syncLinkedViews(from: doc)
            workbench.bumpRevision()
        }
    }

    // MARK: - Section & Segmented Layout Helpers (`style.css` lines 118–128)

    @ViewBuilder
    private func formatSection<Content: View>(
        title: String,
        showBottomBorder: Bool = true,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.text)
            content()
        }
        .padding(.vertical, 15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
            if showBottomBorder {
                Rectangle()
                    .fill(WorkbenchPalette.line)
                    .frame(height: 1)
            }
        }
    }

    @ViewBuilder
    private func segmentedBar<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 2) {
            content()
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(WorkbenchPalette.subtle)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(WorkbenchPalette.line, lineWidth: 1)
        )
    }

    private func styleSegment(
        icon: WorkbenchIconKind,
        state: FormattingState,
        command: String,
        tooltip: String,
        disabled: Bool
    ) -> some View {
        WorkbenchToolButton(
            icon: icon,
            tooltip: tooltip,
            pressed: state == .on,
            mixed: state == .mixed,
            disabled: disabled,
            segmented: true,
            height: 25,
            iconSize: 15
        ) { recursive in
            workbench.runCommand(command, recursive: recursive)
        }
    }

    private func alignSegment(
        icon: WorkbenchIconKind,
        active: Bool,
        mixed: Bool,
        command: String,
        tooltip: String,
        disabled: Bool
    ) -> some View {
        WorkbenchToolButton(
            icon: icon,
            tooltip: tooltip,
            pressed: active,
            mixed: mixed,
            disabled: disabled,
            segmented: true,
            height: 25,
            iconSize: 15
        ) { recursive in
            workbench.runCommand(command, recursive: recursive)
        }
    }

    // MARK: - 2×2 Swatches + 9-Column `.picker-pop` (`FormatInspector.tsx` lines 20–85 & `style.css` lines 130–143)

    @ViewBuilder
    private func appearanceContent(doc: SheetDocument?, one: Cell?, hasSelection: Bool) -> some View {
        let oneDisplay: String = {
            if let doc, let p = doc.onePath {
                return doc.cellDisplayText(at: p, variables: workbench.variables(for: doc))
            }
            return one?.text ?? ""
        }()
        let tagColors = (doc != nil && one != nil) ? doc!.doc.tagColors(for: oneDisplay) : nil
        let fillNative = tagColors?.background ?? one?.background ?? workbench.settings.cellColor
        let textNative = tagColors?.foreground ?? one?.color ?? workbench.settings.textColor
        let borderNative = (doc?.doc.selection != nil ? doc?.grid?.border : nil) ?? workbench.settings.borderColor
        let icons = AppResources.allNuvolaIconNames()
        let currentIconName = workbench.settings.lastIconName.isEmpty ? (icons.first ?? "") : workbench.settings.lastIconName

        VStack(alignment: .leading, spacing: 7) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                swatchPickerButton(kind: .cell, title: localization.tr("Cell fill"), color: fillNative, disabled: !hasSelection)
                swatchPickerButton(kind: .text, title: localization.tr("Text color"), color: textNative, disabled: !hasSelection)
                swatchPickerButton(kind: .border, title: localization.tr("Grid border"), color: borderNative, disabled: !hasSelection)
                symbolPickerButton(title: localization.tr("Symbol"), iconName: currentIconName, disabled: !hasSelection)
            }

            if let activeKind = workbench.activeInspectorPicker, hasSelection {
                // `repeat(auto-fill, minmax(20px, 1fr))` across 204pt inner width = 9 columns (`9 * 20 + 8 * 3 = 204`)!
                let cols = Array(repeating: GridItem(.flexible(minimum: 18), spacing: 3), count: 9)

                if activeKind == .symbol {
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVGrid(columns: cols, spacing: 3) {
                            ForEach(icons, id: \.self) { iconName in
                                Button {
                                    let recursive = NSEvent.modifierFlags.contains(.shift)
                                    workbench.activeInspectorPicker = nil
                                    workbench.insertSymbolIcon(named: iconName, recursive: recursive)
                                    workbench.focusActiveCanvas()
                                } label: {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 3)
                                            .stroke(WorkbenchPalette.pickerCellBorder, lineWidth: 1)
                                            .frame(height: 21)
                                        if let nsImg = AppResources.nuvolaNSImage(named: iconName) {
                                            Image(nsImage: nsImg)
                                                .resizable()
                                                .interpolation(.high)
                                                .scaledToFit()
                                                .frame(width: 15, height: 15)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(iconName)
                                .help(iconName)
                            }
                        }
                        .padding(7)
                    }
                    .frame(maxHeight: 175)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(WorkbenchPalette.surface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(WorkbenchPalette.line, lineWidth: 1)
                    )
                } else {
                    let colorTarget: ColorTarget = (activeKind == .cell) ? .cell : ((activeKind == .text) ? .text : .border)

                    LazyVGrid(columns: cols, spacing: 3) {
                        // Cell #0: `.custom-color` inline custom color cell (`FormatInspector.tsx` lines 69–77 & `style.css` lines 139–143)
                        Button {
                            let recursive = NSEvent.modifierFlags.contains(.shift)
                            workbench.activeInspectorPicker = nil
                            workbench.activeDialog = .customColorPrompt(
                                currentColor: workbench.settings.customColor,
                                applyTarget: colorTarget,
                                recursive: recursive
                            )
                        } label: {
                            ZStack {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(WorkbenchPalette.subtle)
                                    .frame(height: 21)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 3)
                                            .stroke(WorkbenchPalette.pickerCellBorder, lineWidth: 1)
                                    )
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(Self.swiftUIColor(from: workbench.settings.customColor))
                                    .frame(width: 11, height: 10)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 1.5)
                                            .stroke(WorkbenchPalette.pickerCellBorder, lineWidth: 0.75)
                                    )
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(localization.tr("Custom color"))
                        .help(localization.tr("Custom color"))

                        // Cells #1..#41: 41 classic TreeSheets colors (`FormatInspector.tsx` lines 10–15, 78–79)
                        ForEach(TreeSheetsPalette.classicColors, id: \.self) { nativeCol in
                            let hexLabel = TreeSheetsColor.cssHex(nativeCol)
                            Button {
                                let recursive = NSEvent.modifierFlags.contains(.shift)
                                workbench.applyColor(nativeCol, target: colorTarget, recursive: recursive)
                                workbench.activeInspectorPicker = nil
                                workbench.focusActiveCanvas()
                            } label: {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Self.swiftUIColor(from: nativeCol))
                                    .frame(height: 21)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 3)
                                            .stroke(WorkbenchPalette.pickerCellBorder, lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(hexLabel)
                            .help(hexLabel)
                        }
                    }
                    .padding(7)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(WorkbenchPalette.surface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(WorkbenchPalette.line, lineWidth: 1)
                    )
                }
            }
        }
    }

    private func swatchPickerButton(
        kind: InspectorAppearancePickerKind,
        title: String,
        color: UInt32,
        disabled: Bool
    ) -> some View {
        let isExpanded = (workbench.activeInspectorPicker == kind)
        return SwatchButtonContainer(title: title, isExpanded: isExpanded, disabled: disabled) {
            workbench.activeInspectorPicker = isExpanded ? nil : kind
            if !isExpanded {
                focusedSwatch = kind
            }
        } content: {
            RoundedRectangle(cornerRadius: 4)
                .fill(Self.swiftUIColor(from: color))
                .frame(width: 15, height: 15)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(WorkbenchPalette.swatchBorder, lineWidth: 1)
                )
            Text(title)
                .font(.system(size: 12))
                .lineLimit(1)
                .minimumScaleFactor(0.95)
        }
        .focused($focusedSwatch, equals: kind)
    }

    private func symbolPickerButton(
        title: String,
        iconName: String,
        disabled: Bool
    ) -> some View {
        let isExpanded = (workbench.activeInspectorPicker == .symbol)
        return SwatchButtonContainer(title: title, isExpanded: isExpanded, disabled: disabled) {
            workbench.activeInspectorPicker = isExpanded ? nil : .symbol
            if !isExpanded {
                focusedSwatch = .symbol
            }
        } content: {
            if workbench.settings.lastIconName.isEmpty,
               let lastPic = workbench.lastPicture,
               let picImg = NSImage(data: lastPic.bytes) {
                Image(nsImage: picImg)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 15, height: 15)
            } else if let iconImg = AppResources.nuvolaNSImage(named: iconName) {
                Image(nsImage: iconImg)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 15, height: 15)
            } else if let lastPic = workbench.lastPicture,
                      let picImg = NSImage(data: lastPic.bytes) {
                Image(nsImage: picImg)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 15, height: 15)
            } else {
                Image(systemName: "star.square")
                    .font(.system(size: 13))
                    .frame(width: 15, height: 15)
            }
            Text(title)
                .font(.system(size: 12))
                .lineLimit(1)
                .minimumScaleFactor(0.95)
        }
        .focused($focusedSwatch, equals: .symbol)
    }

    // MARK: - Color Conversions (`R024`)

    static func swiftUIColor(from native: UInt32) -> Color {
        let (r, g, b) = TreeSheetsColor.normalizedComponents(native)
        return Color(.sRGB, red: Double(r), green: Double(g), blue: Double(b), opacity: 1.0)
    }

    static func nativeColor(from color: Color) -> UInt32 {
        let nsColor = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.white
        let r = UInt8(clamping: Int((nsColor.redComponent * 255.0).rounded()))
        let g = UInt8(clamping: Int((nsColor.greenComponent * 255.0).rounded()))
        let b = UInt8(clamping: Int((nsColor.blueComponent * 255.0).rounded()))
        return TreeSheetsColor.make(r: r, g: g, b: b)
    }
}

private struct SwatchButtonContainer<Content: View>: View {
    let title: String
    let isExpanded: Bool
    let disabled: Bool
    let action: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var hovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(isExpanded ? WorkbenchPalette.accent : WorkbenchPalette.text)
            .padding(.horizontal, 9)
            .frame(minHeight: 27)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(
                        isExpanded
                            ? WorkbenchPalette.tint
                            : (hovered && !disabled ? WorkbenchPalette.hover : WorkbenchPalette.surface)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(WorkbenchPalette.line, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1.0)
        .accessibilityLabel(title)
        .accessibilityValue(isExpanded ? "expanded" : "collapsed")
        .onHover { hovered = $0 }
    }
}
