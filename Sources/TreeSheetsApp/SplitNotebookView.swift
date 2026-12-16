import AppKit
import SwiftUI
import TreeSheetsCore
import TreeSheetsMetal
import UniformTypeIdentifiers

// MARK: - Drag-Tab Preview State (`Notebook.tsx` lines 14, 198–264)

struct TabDropPreview: Equatable, Sendable {
    var groupAnchorID: String
    var targetTabID: String
    var position: TabDropPosition
}

enum TabDragPayload {
    static let prefix = "treesheets-tab:"
    /// Uses `UTType.data` (`public.data`) so `MetalCanvasView` (`[.fileURL, .png, .tiff, .string]`) lets AppKit route tab drags
    /// over the entire canvas directly to `NotebookPaneView`'s `DropDelegate` with exact cursor coordinates!
    static let utType: UTType = .data

    static func makeItemProvider(tabID: String) -> NSItemProvider {
        let bytes = Data("\(prefix)\(tabID)".utf8)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: utType.identifier, visibility: .ownProcess) { completion in
            completion(bytes, nil)
            return nil
        }
        return provider
    }

    @MainActor
    static func extractTabID(from providers: [NSItemProvider], fallbackTabID: String?, completion: @escaping @MainActor (String?) -> Void) {
        if let fallbackTabID, !fallbackTabID.isEmpty {
            completion(fallbackTabID)
            return
        }
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(utType.identifier) }) else {
            completion(nil)
            return
        }
        provider.loadDataRepresentation(forTypeIdentifier: utType.identifier) { data, _ in
            let parsed: String?
            if let data, let str = String(data: data, encoding: .utf8), str.hasPrefix(prefix) {
                parsed = String(str.dropFirst(prefix.count))
            } else {
                parsed = nil
            }
            Task { @MainActor in
                completion(parsed)
            }
        }
    }
}

// MARK: - SplitNotebookView

struct SplitNotebookView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization

    var body: some View {
        let _ = workbench.revisionToken
        Group {
            if let layout = workbench.tabLayout {
                SplitLayoutNodeView(
                    workbench: workbench,
                    localization: localization,
                    node: layout,
                    splitPath: []
                )
            } else {
                WorkbenchPalette.chrome
            }
        }
    }
}

private struct SplitLayoutNodeView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    let node: TabLayout
    let splitPath: [Int]

    var body: some View {
        switch node {
        case .group(let group):
            NotebookPaneView(
                workbench: workbench,
                localization: localization,
                group: group
            )

        case .split(let axis, let fraction, let first, let second):
            GeometryReader { geo in
                let isHorizontal = (axis == .x)
                let dividerThickness: CGFloat = 5.0
                let totalSpan = max(1.0, (isHorizontal ? geo.size.width : geo.size.height) - dividerThickness)
                let clampedFraction = TabLayout.clampFraction(fraction)
                let firstSpan = CGFloat(clampedFraction) * totalSpan
                let secondSpan = max(0.0, totalSpan - firstSpan)

                if isHorizontal {
                    HStack(spacing: 0) {
                        SplitLayoutNodeView(
                            workbench: workbench,
                            localization: localization,
                            node: first,
                            splitPath: splitPath + [0]
                        )
                        .frame(width: firstSpan)

                        SplitDividerView(
                            workbench: workbench,
                            localization: localization,
                            splitPath: splitPath,
                            isVerticalLine: true,
                            fraction: clampedFraction
                        )
                        .frame(width: dividerThickness)
                        .gesture(
                            DragGesture(minimumDistance: 1, coordinateSpace: .named("split-\(splitPath)"))
                                .onChanged { value in
                                    let nextFrac = Double((value.location.x - dividerThickness * 0.5) / totalSpan)
                                    workbench.resizeSplit(at: splitPath, fraction: nextFrac, persist: false)
                                }
                                .onEnded { _ in
                                    workbench.saveSession()
                                }
                        )

                        SplitLayoutNodeView(
                            workbench: workbench,
                            localization: localization,
                            node: second,
                            splitPath: splitPath + [1]
                        )
                        .frame(width: secondSpan)
                    }
                    .coordinateSpace(name: "split-\(splitPath)")
                } else {
                    VStack(spacing: 0) {
                        SplitLayoutNodeView(
                            workbench: workbench,
                            localization: localization,
                            node: first,
                            splitPath: splitPath + [0]
                        )
                        .frame(height: firstSpan)

                        SplitDividerView(
                            workbench: workbench,
                            localization: localization,
                            splitPath: splitPath,
                            isVerticalLine: false,
                            fraction: clampedFraction
                        )
                        .frame(height: dividerThickness)
                        .gesture(
                            DragGesture(minimumDistance: 1, coordinateSpace: .named("split-\(splitPath)"))
                                .onChanged { value in
                                    let nextFrac = Double((value.location.y - dividerThickness * 0.5) / totalSpan)
                                    workbench.resizeSplit(at: splitPath, fraction: nextFrac, persist: false)
                                }
                                .onEnded { _ in
                                    workbench.saveSession()
                                }
                        )

                        SplitLayoutNodeView(
                            workbench: workbench,
                            localization: localization,
                            node: second,
                            splitPath: splitPath + [1]
                        )
                        .frame(height: secondSpan)
                    }
                    .coordinateSpace(name: "split-\(splitPath)")
                }
            }
        }
    }
}

// MARK: - Focusable & Keyboard-Resizable `SplitDividerView` (`Notebook.tsx` lines 159–192)

private struct SplitDividerView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    let splitPath: [Int]
    let isVerticalLine: Bool
    let fraction: Double

    @State private var isHovered: Bool = false

    var body: some View {
        Rectangle()
            .fill(
                isHovered
                    ? WorkbenchPalette.accent.opacity(0.45)
                    : WorkbenchPalette.line
            )
            .contentShape(Rectangle())
            .accessibilityElement()
            .accessibilityLabel(localization.tr("Resize panes"))
            .accessibilityValue("\(Int((fraction * 100.0).rounded()))%")
            .onHover { hovering in
                isHovered = hovering
                if hovering {
                    if isVerticalLine {
                        NSCursor.resizeLeftRight.push()
                    } else {
                        NSCursor.resizeUpDown.push()
                    }
                } else {
                    NSCursor.pop()
                }
            }
    }
}

// MARK: - NotebookPaneView (Tab Strip + Metal Canvas + Edge-Split Drop Overlay)

private struct NotebookPaneView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    @Environment(\.colorScheme) private var colorScheme
    let group: TabGroup

    private var groupAnchorID: String {
        group.tabs.first ?? group.selected
    }

    private var groupDocuments: [SheetDocument] {
        group.tabs.compactMap { tabID in
            workbench.documents.first(where: { $0.id == tabID })
        }
    }

    private var selectedDocument: SheetDocument? {
        workbench.documents.first(where: { $0.id == group.selected }) ?? groupDocuments.first
    }

    private var panePreview: TabDropPreview? {
        guard let preview = workbench.activeTabDropPreview,
              preview.groupAnchorID == groupAnchorID else {
            return nil
        }
        return preview
    }

    var body: some View {
        let isFocusedPane = (selectedDocument?.id == workbench.activeDocument?.id)
        let bottomTabs = workbench.settings.bottomTabs
        let multiplePanes = (workbench.tabLayout?.groups.count ?? 1) > 1

        VStack(spacing: 0) {
            if !bottomTabs {
                tabBar(isFocusedPane: isFocusedPane, multiplePanes: multiplePanes)
                Rectangle()
                    .fill(WorkbenchPalette.line)
                    .frame(height: 1)
            }

            GeometryReader { canvasGeo in
                ZStack {
                    if let doc = selectedDocument {
                        // Keep `TreeSheetsMetalCanvas` mounted per-pane (without `.id(doc.id)`) so `CanvasInteractionController`
                        // preserves each tab's independent viewport scroll/zoom camera across tab switches!
                        TreeSheetsMetalCanvas(
                            document: doc,
                            configuration: workbench.canvasConfiguration(
                                for: doc,
                                isDarkAppearance: colorScheme == .dark
                            ),
                            onActivate: { activated in
                                if workbench.activeInspectorPicker != nil {
                                    workbench.activeInspectorPicker = nil
                                }
                                if workbench.activeDocument?.id != activated.id {
                                    workbench.activateDocument(activated, focusCanvas: false)
                                }
                            },
                            onMutate: { mutated in
                                workbench.syncLinkedViews(from: mutated)
                                workbench.bumpRevision()
                            },
                            onCommand: { targetDoc, cmdID, recursive in
                                if workbench.activeDocument?.id != targetDoc.id {
                                    workbench.activateDocument(targetDoc, focusCanvas: false)
                                }
                                workbench.runCommand(cmdID, recursive: recursive)
                            },
                            onOpenExternalLink: { targetDoc, urlStr in
                                workbench.openLinkTarget(urlStr, internalLink: false, in: targetDoc)
                            },
                            onDropFiles: { targetDoc, urls in
                                workbench.handleDroppedFiles(urls, on: targetDoc)
                            },
                            onInsertPicture: { _, picture in
                                workbench.lastPicture = picture
                            },
                            onContextMenu: { targetDoc, tagPopup in
                                if workbench.activeDocument?.id != targetDoc.id {
                                    workbench.activateDocument(targetDoc, focusCanvas: false)
                                }
                                return workbench.makeCanvasContextMenu(tagPopup: tagPopup)
                            },
                            onHoverSelection: { targetDoc, hoverSel in
                                workbench.updateHoverStatus(for: targetDoc, selection: hoverSel)
                            },
                            onStatusMessage: { _, rawMessage in
                                workbench.statusMessage = rawMessage.isEmpty ? "" : workbench.localization.tr(rawMessage)
                                workbench.bumpRevision()
                            }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if !workbench.launchConfig.headless && (workbench.settings.showSpatialDepthHUD || workbench.settings.showSpatialMinimap) {
                            HierarchyOrientationHUD(
                                workbench: workbench,
                                localization: workbench.localization,
                                document: doc
                            )
                        }
                    } else {
                        WorkbenchPalette.surface
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }

                    // Crisp translucent `#247ac3` edge-split / pane-merge landing preview (`style.css` lines 303–326)
                    if let preview = panePreview,
                       [.left, .right, .top, .bottom, .end].contains(preview.position) {
                        edgeDropOverlay(for: preview.position, in: canvasGeo.size)
                            .allowsHitTesting(false)
                    }
                }
                .onDrop(
                    of: [TabDragPayload.utType],
                    delegate: CanvasEdgeDropDelegate(
                        workbench: workbench,
                        group: group,
                        groupAnchorID: groupAnchorID,
                        paneSize: canvasGeo.size
                    )
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if bottomTabs {
                tabBar(isFocusedPane: isFocusedPane, multiplePanes: multiplePanes)
            }
        }
    }

    @ViewBuilder
    private func edgeDropOverlay(for position: TabDropPosition, in size: CGSize) -> some View {
        let halfW = max(1, size.width * 0.5)
        let halfH = max(1, size.height * 0.5)
        let box: (width: CGFloat, height: CGFloat, alignment: Alignment) = {
            switch position {
            case .left:
                return (halfW, size.height, .leading)
            case .right:
                return (halfW, size.height, .trailing)
            case .top:
                return (size.width, halfH, .top)
            case .bottom:
                return (size.width, halfH, .bottom)
            default:
                return (size.width, size.height, .center)
            }
        }()

        ZStack(alignment: box.alignment) {
            Color.clear
            Rectangle()
                .fill(WorkbenchPalette.dropFill)
                .overlay(
                    Rectangle()
                        .strokeBorder(WorkbenchPalette.dropBorder, lineWidth: 2)
                )
                .frame(width: box.width, height: box.height)
        }
        .frame(width: size.width, height: size.height)
    }

    @ViewBuilder
    private func tabBar(isFocusedPane: Bool, multiplePanes: Bool) -> some View {
        let tabs = groupDocuments

        HStack(spacing: 2) {
            ScrollViewReader { scrollProxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        ForEach(Array(tabs.enumerated()), id: \.element.id) { index, doc in
                            let chipInsert: TabDropPosition? = {
                                guard let preview = panePreview,
                                      preview.targetTabID == doc.id,
                                      (preview.position == .before || preview.position == .after) else {
                                    return nil
                                }
                                return preview.position
                            }()

                            TabChipView(
                                workbench: workbench,
                                localization: localization,
                                group: group,
                                groupAnchorID: groupAnchorID,
                                doc: doc,
                                isSelectedInGroup: group.selected == doc.id,
                                isFocusedPane: isFocusedPane,
                                insertIndicator: chipInsert
                            )
                            .id("tab-\(doc.id)")
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                }
                .onAppear {
                    let selected = group.selected
                    if !selected.isEmpty {
                        DispatchQueue.main.async {
                            scrollProxy.scrollTo("tab-\(selected)", anchor: .center)
                        }
                    }
                }
                .onChange(of: group.selected) { _, nextSelected in
                    guard !nextSelected.isEmpty else { return }
                    withAnimation(.easeOut(duration: 0.12)) {
                        scrollProxy.scrollTo("tab-\(nextSelected)", anchor: .center)
                    }
                }
                .onDrop(
                    of: [TabDragPayload.utType],
                    delegate: TabStripEndDropDelegate(
                        workbench: workbench,
                        group: group,
                        groupAnchorID: groupAnchorID
                    )
                )

                if tabs.count > 4 {
                    TabNavButton(label: "‹", tooltip: localization.tr("Scroll tabs left")) {
                        if let firstID = tabs.first?.id {
                            withAnimation(.easeOut(duration: 0.15)) {
                                scrollProxy.scrollTo("tab-\(firstID)", anchor: .leading)
                            }
                        }
                    }
                    TabNavButton(label: "›", tooltip: localization.tr("Scroll tabs right")) {
                        if let lastID = tabs.last?.id {
                            withAnimation(.easeOut(duration: 0.15)) {
                                scrollProxy.scrollTo("tab-\(lastID)", anchor: .trailing)
                            }
                        }
                    }
                }
            }

            // Right-side Pane Controls (`▾` Open documents menu + Split controls)
            HStack(spacing: 2) {
                Menu {
                    ForEach(tabs, id: \.id) { doc in
                        Button {
                            workbench.activateDocument(doc)
                        } label: {
                            HStack {
                                Text(tabDisplayTitle(for: doc) + doc.modifiedMark)
                                if group.selected == doc.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button(localization.tr("Split Pane Right")) {
                        if let doc = selectedDocument {
                            workbench.activateDocument(doc)
                        }
                        workbench.splitActivePane(axis: .x)
                    }
                    Button(localization.tr("Split Pane Down")) {
                        if let doc = selectedDocument {
                            workbench.activateDocument(doc)
                        }
                        workbench.splitActivePane(axis: .y)
                    }
                    if multiplePanes {
                        Button(localization.tr("Close Split Pane")) {
                            if let doc = selectedDocument {
                                workbench.activateDocument(doc)
                            }
                            workbench.closeActiveSplitPane()
                        }
                    }
                } label: {
                    Text("▾")
                        .font(.system(size: 13))
                        .foregroundStyle(WorkbenchPalette.text)
                        .frame(width: 20, height: 22)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(localization.tr("Open documents"))
                .help(localization.tr("Open documents"))
            }
            .padding(.trailing, 6)
        }
        .frame(minHeight: 30)
        .background(WorkbenchPalette.subtle)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(localization.tr("Open documents"))
        .onTapGesture {
            if let doc = selectedDocument, workbench.activeDocument?.id != doc.id {
                workbench.activateDocument(doc)
            }
        }
    }

    private func tabDisplayTitle(for doc: SheetDocument) -> String {
        let base = (doc.name as NSString).lastPathComponent
        let stripped = base.lowercased().hasSuffix(".cts") ? String(base.dropLast(4)) : base
        return stripped.isEmpty ? localization.tr("<unnamed>") : stripped
    }
}

private struct TabNavButton: View {
    let label: String
    let tooltip: String
    let action: () -> Void
    @State private var hovered: Bool = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WorkbenchPalette.secondary)
                .frame(width: 20, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(hovered ? WorkbenchPalette.hover : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tooltip)
        .onHover { hovered = $0 }
        .help(tooltip)
    }
}

// MARK: - TabChipView (`Notebook.tsx` lines 47–88 & `style.css` lines 349–388)

private final class TabChipWidthBox {
    var width: CGFloat = 100
}

private struct TabChipView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    let group: TabGroup
    let groupAnchorID: String
    let doc: SheetDocument
    let isSelectedInGroup: Bool
    let isFocusedPane: Bool
    let insertIndicator: TabDropPosition?

    @State private var chipWidthBox = TabChipWidthBox()
    @State private var closeHovered: Bool = false
    @State private var chipHovered: Bool = false

    private var baseTitle: String {
        let base = (doc.name as NSString).lastPathComponent
        let stripped = base.lowercased().hasSuffix(".cts") ? String(base.dropLast(4)) : base
        return stripped.isEmpty ? localization.tr("<unnamed>") : stripped
    }

    private var titleText: String {
        baseTitle + doc.modifiedMark
    }

    var body: some View {
        HStack(spacing: 2) {
            if doc.protection != nil {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(WorkbenchPalette.secondary)
                    .padding(.leading, 4)
            }

            Button {
                workbench.activateDocument(doc, focusCanvas: true)
            } label: {
                Text(titleText)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(isSelectedInGroup ? WorkbenchPalette.text : WorkbenchPalette.secondary)
                    .lineLimit(1)
                    .padding(.leading, doc.protection != nil ? 3 : 9)
                    .padding(.trailing, 5)
                    .padding(.vertical, 3)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .accessibilityLabel(titleText)
            .accessibilityAddTraits(isSelectedInGroup ? .isSelected : [])

            Button {
                workbench.closeTabFromTabBar(doc)
            } label: {
                Text("×")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(WorkbenchPalette.secondary)
                    .frame(width: 16, height: 18)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(closeHovered ? WorkbenchPalette.hover : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 3)
            .accessibilityLabel("\(localization.label("&Close")) \(baseTitle)")
            .onHover { closeHovered = $0 }
            .help("\(localization.label("&Close")) \(baseTitle)")
        }
        .background(
            ZStack {
                GeometryReader { geo in
                    RoundedRectangle(cornerRadius: 5)
                        .fill(
                            isSelectedInGroup
                                ? WorkbenchPalette.surface
                                : (chipHovered ? WorkbenchPalette.hover.opacity(0.6) : Color.clear)
                        )
                        .shadow(
                            color: isSelectedInGroup ? Color.black.opacity(isFocusedPane ? 0.12 : 0.06) : .clear,
                            radius: 1.5,
                            x: 0,
                            y: 1
                        )
                        .onAppear { chipWidthBox.width = max(24, geo.size.width) }
                        .onChange(of: geo.size.width) { _, w in chipWidthBox.width = max(24, w) }
                }
                TabMiddleClickHandler {
                    workbench.closeTabFromTabBar(doc)
                }
            }
        )
        .overlay(alignment: insertIndicator == .after ? .trailing : .leading) {
            if insertIndicator == .before || insertIndicator == .after {
                RoundedRectangle(cornerRadius: 1)
                    .fill(WorkbenchPalette.dropBorder)
                    .frame(width: 2.5)
                    .padding(.vertical, 2)
            }
        }
        .onHover { chipHovered = $0 }
        .help(doc.fileURL?.path ?? doc.name)
        .onDrag {
            workbench.draggingTabID = doc.id
            return TabDragPayload.makeItemProvider(tabID: doc.id)
        }
        .onDrop(
            of: [TabDragPayload.utType],
            delegate: TabChipDropDelegate(
                workbench: workbench,
                groupAnchorID: groupAnchorID,
                targetTabID: doc.id,
                chipWidthBox: chipWidthBox
            )
        )
        .contextMenu {
            Button(localization.tr("Split Pane Right")) {
                if group.tabs.count >= 2 {
                    let other = group.tabs.first(where: { $0 != doc.id }) ?? doc.id
                    workbench.moveTab(doc.id, to: other, position: .right)
                } else {
                    workbench.activateDocument(doc)
                    workbench.splitActivePane(axis: .x)
                }
            }
            Button(localization.tr("Split Pane Down")) {
                if group.tabs.count >= 2 {
                    let other = group.tabs.first(where: { $0 != doc.id }) ?? doc.id
                    workbench.moveTab(doc.id, to: other, position: .bottom)
                } else {
                    workbench.activateDocument(doc)
                    workbench.splitActivePane(axis: .y)
                }
            }
            Button(localization.tr("Duplicate View in Split Right")) {
                workbench.cloneDocumentInSplitPane(doc, axis: .x)
            }
            Divider()
            Button(localization.tr("Save")) {
                _ = workbench.saveDocument(doc)
            }
            Button(localization.tr("Close Tab")) {
                workbench.closeTabFromTabBar(doc)
            }
        }
    }
}

// MARK: - DropDelegates (`TabChipDropDelegate`, `TabStripEndDropDelegate`, `CanvasEdgeDropDelegate`)

@MainActor
private struct TabChipDropDelegate: DropDelegate {
    let workbench: WorkbenchState
    let groupAnchorID: String
    let targetTabID: String
    let chipWidthBox: TabChipWidthBox

    private func position(for info: DropInfo) -> TabDropPosition {
        info.location.x < (chipWidthBox.width * 0.5) ? .before : .after
    }

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [TabDragPayload.utType]) || workbench.draggingTabID != nil
    }

    func dropEntered(info: DropInfo) {
        updatePreview(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        updatePreview(info: info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if workbench.activeTabDropPreview?.targetTabID == targetTabID {
            workbench.activeTabDropPreview = nil
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        let pos = position(for: info)
        let fallback = workbench.draggingTabID
        workbench.activeTabDropPreview = nil
        workbench.draggingTabID = nil
        TabDragPayload.extractTabID(from: info.itemProviders(for: [TabDragPayload.utType]), fallbackTabID: fallback) { draggedID in
            guard let draggedID, !draggedID.isEmpty else { return }
            workbench.moveTab(draggedID, to: targetTabID, position: pos)
        }
        return true
    }

    private func updatePreview(info: DropInfo) {
        if let dragging = workbench.draggingTabID, dragging == targetTabID {
            if workbench.activeTabDropPreview != nil {
                workbench.activeTabDropPreview = nil
            }
            return
        }
        let next = TabDropPreview(
            groupAnchorID: groupAnchorID,
            targetTabID: targetTabID,
            position: position(for: info)
        )
        if workbench.activeTabDropPreview != next {
            workbench.activeTabDropPreview = next
        }
    }
}

@MainActor
private struct TabStripEndDropDelegate: DropDelegate {
    let workbench: WorkbenchState
    let group: TabGroup
    let groupAnchorID: String

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [TabDragPayload.utType]) || workbench.draggingTabID != nil
    }

    func dropEntered(info: DropInfo) {
        let next = TabDropPreview(groupAnchorID: groupAnchorID, targetTabID: group.selected, position: .end)
        if workbench.activeTabDropPreview != next {
            workbench.activeTabDropPreview = next
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let next = TabDropPreview(groupAnchorID: groupAnchorID, targetTabID: group.selected, position: .end)
        if workbench.activeTabDropPreview != next {
            workbench.activeTabDropPreview = next
        }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if workbench.activeTabDropPreview?.groupAnchorID == groupAnchorID,
           workbench.activeTabDropPreview?.position == .end {
            workbench.activeTabDropPreview = nil
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        let fallback = workbench.draggingTabID
        let targetID = group.selected
        workbench.activeTabDropPreview = nil
        workbench.draggingTabID = nil
        TabDragPayload.extractTabID(from: info.itemProviders(for: [TabDragPayload.utType]), fallbackTabID: fallback) { draggedID in
            guard let draggedID, !draggedID.isEmpty else { return }
            workbench.moveTab(draggedID, to: targetID, position: .end)
        }
        return true
    }
}

@MainActor
private struct CanvasEdgeDropDelegate: DropDelegate {
    let workbench: WorkbenchState
    let group: TabGroup
    let groupAnchorID: String
    let paneSize: CGSize

    /// Matches `Notebook.tsx` lines 210–220 (`~22%–24%` edge zones -> `left`, `right`, `top`, `bottom`; interior -> `end`).
    private func edgePosition(for location: CGPoint) -> TabDropPosition {
        let w = max(1.0, paneSize.width)
        let h = max(1.0, paneSize.height)
        let nx = max(0.0, min(1.0, location.x / w))
        let ny = max(0.0, min(1.0, location.y / h))
        let candidates: [(TabDropPosition, CGFloat)] = [
            (.left, nx),
            (.right, 1.0 - nx),
            (.top, ny),
            (.bottom, 1.0 - ny)
        ]
        guard let nearest = candidates.min(by: { $0.1 < $1.1 }) else {
            return .end
        }
        return nearest.1 < 0.24 ? nearest.0 : .end
    }

    private func canApply(position: TabDropPosition) -> Bool {
        if let dragging = workbench.draggingTabID,
           group.tabs.contains(dragging),
           group.tabs.count == 1 {
            return false
        }
        return true
    }

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [TabDragPayload.utType]) || workbench.draggingTabID != nil
    }

    func dropEntered(info: DropInfo) {
        updatePreview(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        updatePreview(info: info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if workbench.activeTabDropPreview?.groupAnchorID == groupAnchorID {
            workbench.activeTabDropPreview = nil
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        let pos = edgePosition(for: info.location)
        let fallback = workbench.draggingTabID
        let targetID = group.selected
        workbench.activeTabDropPreview = nil
        workbench.draggingTabID = nil
        TabDragPayload.extractTabID(from: info.itemProviders(for: [TabDragPayload.utType]), fallbackTabID: fallback) { draggedID in
            guard let draggedID, !draggedID.isEmpty else { return }
            let resolvedTarget: String
            if draggedID == targetID, let other = group.tabs.first(where: { $0 != draggedID }) {
                resolvedTarget = other
            } else {
                resolvedTarget = targetID
            }
            workbench.moveTab(draggedID, to: resolvedTarget, position: pos)
        }
        return true
    }

    private func updatePreview(info: DropInfo) {
        let pos = edgePosition(for: info.location)
        guard canApply(position: pos) else {
            if workbench.activeTabDropPreview != nil {
                workbench.activeTabDropPreview = nil
            }
            return
        }
        let next = TabDropPreview(
            groupAnchorID: groupAnchorID,
            targetTabID: group.selected,
            position: pos
        )
        if workbench.activeTabDropPreview != next {
            workbench.activeTabDropPreview = next
        }
    }
}

// MARK: - Native macOS Middle-Click Tab Close (`EVT_AUINOTEBOOK_TAB_MIDDLE_DOWN`)

/// Non-intrusive AppKit middle-click (`otherMouseDown` / `otherMouseUp`, button 2) observer for tab chips.
/// Placed in `.background(...)` with `hitTest` returning `nil` so left-click, context menu, hover, and drag-and-drop
/// pass through completely untouched.
final class TabMiddleClickMonitorView: NSView {
    var onMiddleClick: () -> Void
    private var localMonitor: Any?
    private var pressedMiddleInside: Bool = false
    private var pressedMiddleOutside: Bool = false

    init(onMiddleClick: @escaping () -> Void) {
        self.onMiddleClick = onMiddleClick
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            installMonitorIfNeeded()
        } else {
            removeMonitor()
        }
    }

    func installMonitorIfNeeded() {
        guard localMonitor == nil else { return }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .otherMouseUp]) { [weak self] event in
            guard let self else { return event }
            return self.handleOtherMouseEvent(event)
        }
    }

    func removeMonitor() {
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        pressedMiddleInside = false
        pressedMiddleOutside = false
    }

    @discardableResult
    func handleOtherMouseEvent(_ event: NSEvent) -> NSEvent? {
        let consumed = handleOtherMouse(
            type: event.type,
            buttonNumber: event.buttonNumber,
            locationInWindow: event.locationInWindow,
            eventWindow: event.window
        )
        return consumed ? nil : event
    }

    @discardableResult
    func handleOtherMouse(
        type: NSEvent.EventType,
        buttonNumber: Int,
        locationInWindow: NSPoint,
        eventWindow: NSWindow?
    ) -> Bool {
        guard buttonNumber == 2,
              let win = window,
              eventWindow === win,
              !isHiddenOrHasHiddenAncestor else {
            return false
        }
        let localPoint = convert(locationInWindow, from: nil)
        // On macOS 14+, `NSView.clipsToBounds` defaults to `false`, so `visibleRect` can extend beyond `bounds`;
        // intersect with `bounds` so only hits inside this tab chip (and within its scroll-clipped visible region) match.
        let inside = bounds.contains(localPoint) && visibleRect.contains(localPoint)
        switch type {
        case .otherMouseDown:
            pressedMiddleInside = inside
            pressedMiddleOutside = !inside
            return inside
        case .otherMouseUp:
            let shouldClose = inside && (pressedMiddleInside || !pressedMiddleOutside)
            pressedMiddleInside = false
            pressedMiddleOutside = false
            if shouldClose {
                onMiddleClick()
                return true
            }
            return false
        default:
            return false
        }
    }
}

private struct TabMiddleClickHandler: NSViewRepresentable {
    let onMiddleClick: () -> Void

    func makeNSView(context: Context) -> TabMiddleClickMonitorView {
        TabMiddleClickMonitorView(onMiddleClick: onMiddleClick)
    }

    func updateNSView(_ nsView: TabMiddleClickMonitorView, context: Context) {
        nsView.onMiddleClick = onMiddleClick
    }

    static func dismantleNSView(_ nsView: TabMiddleClickMonitorView, coordinator: ()) {
        nsView.removeMonitor()
    }
}
