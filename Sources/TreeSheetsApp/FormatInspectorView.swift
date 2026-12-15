import AppKit
import SwiftUI
import TreeSheetsCore

struct FormatInspectorView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization

    @State private var expandedAppearancePicker: AppearancePickerKind? = nil
    @State private var formulaDraft: String = ""
    @State private var noteDraft: String = ""
    @FocusState private var formulaFocused: Bool

    private enum AppearancePickerKind: String, Identifiable {
        case cell
        case text
        case border
        case symbol
        var id: String { rawValue }
    }

    var body: some View {
        let _ = workbench.revisionToken
        let doc = workbench.activeDocument
        let sel = doc?.doc.selection
        let hasSelection = (sel != nil && (sel?.w ?? 0) > 0 && (sel?.h ?? 0) > 0)
        let one = doc?.one
        let onePath = doc?.onePath

        VStack(spacing: 0) {
            // Header
            HStack {
                Text(localization.tr("Format"))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button {
                    workbench.inspectorOpen = false
                    workbench.bumpRevision(persistSession: true)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(localization.tr("Close inspector"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 14) {
                    if !hasSelection {
                        Text(localization.tr("Select a cell to format it."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                    }

                    // 1. Image Section (when selected cell contains an image)
                    if let doc, let path = onePath, let metrics = workbench.photoMetrics(in: doc, at: path) {
                        inspectorSection(title: localization.tr("Image")) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(localization.tr("Size in this view"))
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text("\(metrics.shownWidth) × \(metrics.shownHeight) px")
                                        .font(.system(size: 11.5, design: .monospaced))
                                }
                                HStack {
                                    Text(localization.tr("Original pixels"))
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text("\(metrics.pixelWidth) × \(metrics.pixelHeight) px")
                                        .font(.system(size: 11.5, design: .monospaced))
                                }

                                Button {
                                    workbench.runCommand("IMGRESIZE")
                                } label: {
                                    Text(localization.tr("Resize in this view…"))
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                HStack(spacing: 4) {
                                    Button(localization.tr("Scale %")) {
                                        workbench.runCommand("IMAGESCF")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)

                                    Button(localization.tr("Reset scale")) {
                                        workbench.runCommand("IMAGESCN")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)

                                    Button(localization.tr("Resample…")) {
                                        workbench.runCommand("IMGRESAMPLE")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                        }
                    }

                    // 2. Text Style Section (`R096` tri-state)
                    inspectorSection(title: localization.tr("Text style")) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 4) {
                                styleToggleButton(
                                    label: "B",
                                    font: .system(size: 12, weight: .bold),
                                    state: doc?.styleState(for: .bold) ?? .off,
                                    command: "BOLD",
                                    tooltip: "\(localization.tr("Bold")) (⌘B)",
                                    disabled: !hasSelection
                                )
                                styleToggleButton(
                                    label: "I",
                                    font: .system(size: 12, weight: .regular).italic(),
                                    state: doc?.styleState(for: .italic) ?? .off,
                                    command: "ITALIC",
                                    tooltip: "\(localization.tr("Italic")) (⌘I)",
                                    disabled: !hasSelection
                                )
                                styleToggleButton(
                                    label: "U",
                                    font: .system(size: 12, weight: .regular),
                                    underline: true,
                                    state: doc?.styleState(for: .underline) ?? .off,
                                    command: "UNDERLINE",
                                    tooltip: "\(localization.tr("Underline")) (⌘U)",
                                    disabled: !hasSelection
                                )
                                styleToggleButton(
                                    label: "S",
                                    font: .system(size: 12, weight: .regular),
                                    strikethrough: true,
                                    state: doc?.styleState(for: .strikethrough) ?? .off,
                                    command: "STRIKETHROUGH",
                                    tooltip: localization.tr("Strikethrough"),
                                    disabled: !hasSelection
                                )
                                styleToggleButton(
                                    label: "<>",
                                    font: .system(size: 11, weight: .medium, design: .monospaced),
                                    state: doc?.styleState(for: .fixed) ?? .off,
                                    command: "TT",
                                    tooltip: localization.tr("Monospace"),
                                    disabled: !hasSelection
                                )
                            }

                            // Relative font size stepper
                            HStack {
                                Text(localization.tr("Relative size"))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("−") {
                                    workbench.runCommand("DECSIZE", recursive: NSEvent.modifierFlags.contains(.shift))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .disabled(!hasSelection)

                                Text("\(one.map { Int(-$0.size) } ?? 0)")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .frame(minWidth: 26)

                                Button("+") {
                                    workbench.runCommand("INCSIZE", recursive: NSEvent.modifierFlags.contains(.shift))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .disabled(!hasSelection)

                                Button("0") {
                                    workbench.runCommand("RESETSIZE")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .disabled(!hasSelection)
                                .help(localization.tr("Reset Text Size"))
                            }

                            // Link & Note Quick Buttons
                            HStack(spacing: 6) {
                                Button {
                                    workbench.runCommand("HYPERLINK")
                                } label: {
                                    Label(localization.tr("Link"), systemImage: "link")
                                        .font(.system(size: 11.5))
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .tint((one?.links.isEmpty == false) ? .accentColor : nil)
                                .controlSize(.small)
                                .disabled(one == nil)

                                Button {
                                    workbench.runCommand("EDITNOTE")
                                } label: {
                                    Label(localization.tr("Note"), systemImage: "note.text")
                                        .font(.system(size: 11.5))
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .tint((one?.note.isEmpty == false) ? .accentColor : nil)
                                .controlSize(.small)
                                .disabled(one == nil)
                            }
                        }
                    }

                    // 3. Alignment & Grid Layout Section
                    inspectorSection(title: localization.tr("Alignment")) {
                        let hState: (align: UInt8?, mixed: Bool) = doc?.horizontalAlignmentState() ?? (align: nil, mixed: false)
                        let vState: (valign: UInt8?, mixed: Bool) = doc?.verticalAlignmentState() ?? (valign: nil, mixed: false)

                        VStack(alignment: .leading, spacing: 8) {
                            // Horizontal alignment
                            HStack(spacing: 4) {
                                alignButton(symbol: "text.alignleft", badge: "A", active: !hState.mixed && hState.align == 0, mixed: hState.mixed, command: "ALIGNAUTO", tooltip: localization.tr("Align Auto"), disabled: !hasSelection)
                                alignButton(symbol: "text.alignleft", active: !hState.mixed && hState.align == 1, mixed: false, command: "ALIGNLEFT", tooltip: localization.tr("Align Left"), disabled: !hasSelection)
                                alignButton(symbol: "text.aligncenter", active: !hState.mixed && hState.align == 2, mixed: false, command: "ALIGNCENTER", tooltip: localization.tr("Align Center"), disabled: !hasSelection)
                                alignButton(symbol: "text.alignright", active: !hState.mixed && hState.align == 3, mixed: false, command: "ALIGNRIGHT", tooltip: localization.tr("Align Right"), disabled: !hasSelection)
                            }

                            // Vertical alignment
                            HStack(spacing: 4) {
                                alignButton(symbol: "arrow.up.and.down.text.horizontal", badge: "A", active: !vState.mixed && vState.valign == 0, mixed: vState.mixed, command: "VALIGNAUTO", tooltip: localization.tr("Vertical Align Auto"), disabled: !hasSelection)
                                alignButton(symbol: "align.vertical.top", active: !vState.mixed && vState.valign == 1, mixed: false, command: "ALIGNTOP", tooltip: localization.tr("Align Top"), disabled: !hasSelection)
                                alignButton(symbol: "align.vertical.center", active: !vState.mixed && vState.valign == 2, mixed: false, command: "ALIGNMIDDLE", tooltip: localization.tr("Align Middle"), disabled: !hasSelection)
                                alignButton(symbol: "align.vertical.bottom", active: !vState.mixed && vState.valign == 3, mixed: false, command: "ALIGNBOTTOM", tooltip: localization.tr("Align Bottom"), disabled: !hasSelection)
                            }

                            // Child Orientation & Cell Draw Style
                            HStack {
                                Text(localization.tr("Child layout"))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    workbench.runCommand("ORIENTATION")
                                } label: {
                                    Text((one?.vertical ?? true) ? localization.tr("Vertical Orientation") : localization.tr("Horizontal Orientation"))
                                        .font(.system(size: 11))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .disabled(!hasSelection)
                            }

                            HStack {
                                Text(localization.tr("Draw style"))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                HStack(spacing: 3) {
                                    drawModeButton(title: "Grid", drawValue: 0, current: one?.draw, command: "STYLEGRID", disabled: !hasSelection)
                                    drawModeButton(title: "Bubble", drawValue: 1, current: one?.draw, command: "STYLEBUBBLE", disabled: !hasSelection)
                                    drawModeButton(title: "Line", drawValue: 2, current: one?.draw, command: "STYLELINE", disabled: !hasSelection)
                                }
                            }

                            // Grid spacing & Column width
                            if let doc, let s = sel, let g = doc.grid {
                                let colWidth = (s.x >= 0 && s.x < g.widths.count) ? g.widths[s.x] : workbench.settings.defaultColumnWidth
                                HStack {
                                    Text(localization.tr("Column width"))
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button("−") {
                                        workbench.runCommand("DECWIDTH", recursive: NSEvent.modifierFlags.contains(.shift))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)

                                    Text("\(colWidth)")
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .frame(minWidth: 32)

                                    Button("+") {
                                        workbench.runCommand("INCWIDTH", recursive: NSEvent.modifierFlags.contains(.shift))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }

                                HStack {
                                    Text(localization.tr("Grid spacing"))
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Stepper(
                                        value: Binding(
                                            get: { max(0, min(9, g.spacing - 1)) },
                                            set: { next in workbench.runCommand("BORD\(max(0, min(9, next)))") }
                                        ),
                                        in: 0...9
                                    ) {
                                        Text("\(g.spacing)")
                                            .font(.system(size: 11.5, design: .monospaced))
                                    }
                                    .controlSize(.mini)
                                }
                            }

                            if one?.grid != nil {
                                Toggle(
                                    localization.tr("Fold / Unfold Subgrid"),
                                    isOn: Binding(
                                        get: { one?.grid?.folded ?? false },
                                        set: { _ in workbench.runCommand("FOLD") }
                                    )
                                )
                                .font(.system(size: 11.5))
                                .controlSize(.small)
                            }
                        }
                    }

                    // 4. Appearance Section (41-Color TreeSheets Palette + Custom ColorPicker + Nuvola Symbols)
                    inspectorSection(title: localization.tr("Cell appearance")) {
                        appearanceContent(doc: doc, one: one, hasSelection: hasSelection)
                    }

                    // 5. Formula & Content Bar + Tags
                    inspectorSection(title: localization.tr("Formula bar")) {
                        VStack(alignment: .leading, spacing: 8) {
                            TextField(
                                "=SUM(...)",
                                text: $formulaDraft
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .disabled(one == nil)
                            .focused($formulaFocused)
                            .onSubmit {
                                commitFormulaBar()
                            }
                            .onExitCommand {
                                formulaDraft = one?.text ?? ""
                                formulaFocused = false
                            }

                            if let doc, !doc.doc.tags.isEmpty || one != nil {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(localization.tr("Tags"))
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        if let one, !one.text.isEmpty {
                                            Button(localization.tr("Add tag")) {
                                                workbench.runCommand("TAGADD")
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.mini)
                                        }
                                    }

                                    if !doc.doc.tags.isEmpty {
                                        ScrollView(.horizontal, showsIndicators: false) {
                                            HStack(spacing: 4) {
                                                ForEach(doc.doc.tags, id: \.name) { tag in
                                                    Button {
                                                        workbench.runCommand("tag:\(tag.name)")
                                                    } label: {
                                                        Text(tag.name)
                                                            .font(.system(size: 10.5, weight: .medium))
                                                            .foregroundStyle(Self.swiftUIColor(from: tag.foreground))
                                                            .padding(.horizontal, 7)
                                                            .padding(.vertical, 2)
                                                            .background(
                                                                Capsule()
                                                                    .fill(Self.swiftUIColor(from: tag.background))
                                                            )
                                                            .overlay(
                                                                Capsule()
                                                                    .stroke(Color.primary.opacity(0.18), lineWidth: 0.8)
                                                            )
                                                    }
                                                    .buttonStyle(.plain)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(12)
            }
        }
        .frame(width: 276)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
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
    }

    private func syncDrafts() {
        let one = workbench.activeDocument?.one
        formulaDraft = one?.text ?? ""
        noteDraft = one?.note ?? ""
    }

    private func commitFormulaBar() {
        guard let doc = workbench.activeDocument,
              let path = doc.onePath,
              let current = doc.one,
              formulaDraft != current.text else {
            return
        }
        let nextText = formulaDraft
        doc.change {
            doc.doc.root.modifyCell(at: path) { cell in
                TreeSheetsRichText.updateText(&cell, next: nextText)
                cell.type = SheetDocument.editedType(for: cell)
            }
        }
        workbench.bumpRevision()
    }

    // MARK: - Subviews

    @ViewBuilder
    private func inspectorSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            content()
            Divider()
                .padding(.top, 4)
        }
    }

    private func styleToggleButton(
        label: String,
        font: Font,
        underline: Bool = false,
        strikethrough: Bool = false,
        state: FormattingState,
        command: String,
        tooltip: String,
        disabled: Bool
    ) -> some View {
        Button {
            let recursive = NSEvent.modifierFlags.contains(.shift)
            workbench.runCommand(command, recursive: recursive)
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Text(label)
                    .font(font)
                    .underline(underline)
                    .strikethrough(strikethrough)
                    .frame(maxWidth: .infinity, minHeight: 26)

                if state == .mixed {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 5, height: 5)
                        .padding(3)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(
                        state == .on
                            ? Color.accentColor.opacity(0.24)
                            : (state == .mixed ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.05))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(state != .off ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.10), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1.0)
        .help(tooltip)
    }

    private func alignButton(
        symbol: String,
        badge: String? = nil,
        active: Bool,
        mixed: Bool,
        command: String,
        tooltip: String,
        disabled: Bool
    ) -> some View {
        Button {
            let recursive = NSEvent.modifierFlags.contains(.shift)
            workbench.runCommand(command, recursive: recursive)
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .frame(maxWidth: .infinity, minHeight: 25)
                if let badge {
                    Text(badge)
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 3)
                        .padding(.bottom, 1)
                }
                if mixed {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 4, height: 4)
                        .padding(2)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(active ? Color.accentColor.opacity(0.24) : Color.primary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(active ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.10), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1.0)
        .help(tooltip)
    }

    private func drawModeButton(title: String, drawValue: UInt8, current: UInt8?, command: String, disabled: Bool) -> some View {
        let isActive = (current == drawValue)
        return Button {
            workbench.runCommand(command)
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: isActive ? .semibold : .regular))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isActive ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.05))
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1.0)
    }

    @ViewBuilder
    private func appearanceContent(doc: SheetDocument?, one: Cell?, hasSelection: Bool) -> some View {
        let tagColors = (doc != nil && one != nil) ? doc!.doc.tagColors(for: one!.text) : nil
        let fillNative = tagColors?.background ?? one?.background ?? workbench.settings.cellColor
        let textNative = tagColors?.foreground ?? one?.color ?? workbench.settings.textColor
        let borderNative = doc?.grid?.border ?? workbench.settings.borderColor
        let icons = AppResources.allNuvolaIconNames()

        VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                swatchHeaderButton(kind: .cell, title: localization.tr("Cell fill"), color: fillNative, disabled: !hasSelection)
                swatchHeaderButton(kind: .text, title: localization.tr("Text color"), color: textNative, disabled: !hasSelection)
                swatchHeaderButton(kind: .border, title: localization.tr("Grid border"), color: borderNative, disabled: !hasSelection)
                Button {
                    expandedAppearancePicker = (expandedAppearancePicker == .symbol) ? nil : .symbol
                } label: {
                    HStack(spacing: 6) {
                        if let iconImg = AppResources.nuvolaNSImage(named: workbench.settings.lastIconName.isEmpty ? (icons.first ?? "") : workbench.settings.lastIconName) {
                            Image(nsImage: iconImg)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: 14, height: 14)
                        } else {
                            Image(systemName: "star.square")
                                .font(.system(size: 12))
                        }
                        Text(localization.tr("Symbol"))
                            .font(.system(size: 11.5))
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(expandedAppearancePicker == .symbol ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05))
                    )
                }
                .buttonStyle(.plain)
                .disabled(!hasSelection)
                .opacity(hasSelection ? 1.0 : 0.4)
            }

            if let activeKind = expandedAppearancePicker, hasSelection {
                if activeKind == .symbol {
                    let cols = Array(repeating: GridItem(.fixed(26), spacing: 4), count: 8)
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVGrid(columns: cols, spacing: 4) {
                            ForEach(icons, id: \.self) { iconName in
                                Button {
                                    workbench.insertSymbolIcon(named: iconName)
                                    expandedAppearancePicker = nil
                                } label: {
                                    if let nsImg = AppResources.nuvolaNSImage(named: iconName) {
                                        Image(nsImage: nsImg)
                                            .resizable()
                                            .interpolation(.high)
                                            .frame(width: 18, height: 18)
                                            .frame(width: 24, height: 24)
                                    } else {
                                        Text("•")
                                            .frame(width: 24, height: 24)
                                    }
                                }
                                .buttonStyle(.plain)
                                .background(
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(Color.primary.opacity(0.04))
                                )
                                .help(iconName)
                            }
                        }
                        .padding(4)
                    }
                    .frame(maxHeight: 168)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                } else {
                    let colorTarget: ColorTarget = (activeKind == .cell) ? .cell : ((activeKind == .text) ? .text : .border)
                    let currentNative: UInt32 = (activeKind == .cell) ? fillNative : ((activeKind == .text) ? textNative : borderNative)
                    let cols = Array(repeating: GridItem(.fixed(22), spacing: 4), count: 9)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(localization.tr("Custom color"))
                                .font(.system(size: 11.5))
                            Spacer()
                            ColorPicker(
                                "",
                                selection: Binding(
                                    get: { Self.swiftUIColor(from: currentNative) },
                                    set: { newColor in
                                        let native = Self.nativeColor(from: newColor)
                                        workbench.settings.customColor = native
                                        let recursive = NSEvent.modifierFlags.contains(.shift)
                                        workbench.applyColor(native, target: colorTarget, recursive: recursive)
                                    }
                                ),
                                supportsOpacity: false
                            )
                            .labelsHidden()
                        }

                        LazyVGrid(columns: cols, spacing: 4) {
                            ForEach(TreeSheetsPalette.classicColors, id: \.self) { nativeCol in
                                Button {
                                    let recursive = NSEvent.modifierFlags.contains(.shift)
                                    workbench.applyColor(nativeCol, target: colorTarget, recursive: recursive)
                                    expandedAppearancePicker = nil
                                } label: {
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(Self.swiftUIColor(from: nativeCol))
                                        .frame(width: 20, height: 18)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 3)
                                                .stroke(Color.primary.opacity(0.22), lineWidth: 0.75)
                                        )
                                }
                                .buttonStyle(.plain)
                                .help(TreeSheetsColor.cssHex(nativeCol))
                            }
                        }
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                }
            }
        }
    }

    private func swatchHeaderButton(
        kind: AppearancePickerKind,
        title: String,
        color: UInt32,
        disabled: Bool
    ) -> some View {
        Button {
            expandedAppearancePicker = (expandedAppearancePicker == kind) ? nil : kind
        } label: {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Self.swiftUIColor(from: color))
                    .frame(width: 14, height: 14)
                    .overlay(
                        RoundedRectangle(cornerRadius: 3)
                            .stroke(Color.primary.opacity(0.25), lineWidth: 0.8)
                    )
                Text(title)
                    .font(.system(size: 11.5))
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(expandedAppearancePicker == kind ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05))
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1.0)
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
