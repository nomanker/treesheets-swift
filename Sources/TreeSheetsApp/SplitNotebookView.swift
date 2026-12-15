import AppKit
import SwiftUI
import TreeSheetsCore
import TreeSheetsMetal
import UniformTypeIdentifiers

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
                Color(nsColor: .windowBackgroundColor)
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
                let firstSpan = CGFloat(TabLayout.clampFraction(fraction)) * totalSpan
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

                        SplitDividerView(isVerticalLine: true)
                            .frame(width: dividerThickness)
                            .gesture(
                                DragGesture(minimumDistance: 1, coordinateSpace: .named("split-\(splitPath)"))
                                    .onChanged { value in
                                        let nextFrac = Double((value.location.x - dividerThickness * 0.5) / totalSpan)
                                        workbench.resizeSplit(at: splitPath, fraction: nextFrac)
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

                        SplitDividerView(isVerticalLine: false)
                            .frame(height: dividerThickness)
                            .gesture(
                                DragGesture(minimumDistance: 1, coordinateSpace: .named("split-\(splitPath)"))
                                    .onChanged { value in
                                        let nextFrac = Double((value.location.y - dividerThickness * 0.5) / totalSpan)
                                        workbench.resizeSplit(at: splitPath, fraction: nextFrac)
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

private struct SplitDividerView: View {
    let isVerticalLine: Bool
    @State private var isHovered: Bool = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(isHovered ? Color.accentColor.opacity(0.35) : Color(nsColor: .separatorColor).opacity(0.45))
        }
        .contentShape(Rectangle())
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

private struct NotebookPaneView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    let group: TabGroup

    private var groupDocuments: [SheetDocument] {
        group.tabs.compactMap { tabID in
            workbench.documents.first(where: { $0.id == tabID })
        }
    }

    private var selectedDocument: SheetDocument? {
        workbench.documents.first(where: { $0.id == group.selected }) ?? groupDocuments.first
    }

    var body: some View {
        let isFocusedPane = (selectedDocument?.id == workbench.activeDocument?.id)
        let bottomTabs = workbench.settings.bottomTabs

        VStack(spacing: 0) {
            if !bottomTabs {
                tabBar(isFocusedPane: isFocusedPane)
                Divider()
            }

            if let doc = selectedDocument {
                TreeSheetsMetalCanvas(
                    document: doc,
                    configuration: workbench.canvasConfiguration(for: doc),
                    onActivate: { activated in
                        if workbench.activeDocument?.id != activated.id {
                            workbench.activateDocument(activated)
                        }
                    },
                    onMutate: { _ in
                        workbench.bumpRevision()
                    },
                    onCommand: { targetDoc, cmdID, recursive in
                        if workbench.activeDocument?.id != targetDoc.id {
                            workbench.activateDocument(targetDoc)
                        }
                        workbench.runCommand(cmdID, recursive: recursive)
                    },
                    onOpenExternalLink: { targetDoc, urlStr in
                        workbench.openLinkTarget(urlStr, internalLink: false, in: targetDoc)
                    },
                    onDropFiles: { targetDoc, urls in
                        workbench.handleDroppedFiles(urls, on: targetDoc)
                    }
                )
                .id(doc.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Color(nsColor: .textBackgroundColor)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if bottomTabs {
                Divider()
                tabBar(isFocusedPane: isFocusedPane)
            }
        }
        .overlay(
            Rectangle()
                .stroke(
                    isFocusedPane && (workbench.tabLayout?.groups.count ?? 1) > 1
                        ? Color.accentColor.opacity(0.45)
                        : Color.clear,
                    lineWidth: 1.5
                )
                .allowsHitTesting(false)
        )
    }

    @ViewBuilder
    private func tabBar(isFocusedPane: Bool) -> some View {
        let tabs = groupDocuments
        let multiplePanes = (workbench.tabLayout?.groups.count ?? 1) > 1

        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(Array(tabs.enumerated()), id: \.element.id) { index, doc in
                        TabChipView(
                            workbench: workbench,
                            localization: localization,
                            doc: doc,
                            isSelectedInGroup: group.selected == doc.id,
                            isFocusedPane: isFocusedPane,
                            onSelectNeighbor: { delta in
                                guard !tabs.isEmpty else { return }
                                let nextIndex: Int
                                if delta == Int.min {
                                    nextIndex = 0
                                } else if delta == Int.max {
                                    nextIndex = tabs.count - 1
                                } else {
                                    nextIndex = (index + tabs.count + delta) % tabs.count
                                }
                                workbench.activateDocument(tabs[nextIndex])
                            }
                        )
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
            }
            .onDrop(of: [UTType.plainText], isTargeted: nil) { providers in
                handleTabDrop(providers: providers, targetID: group.selected, position: .end)
            }

            // Right-side Pane Controls
            HStack(spacing: 4) {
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
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 20)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(localization.tr("Open documents"))

                Button {
                    if let doc = selectedDocument {
                        workbench.activateDocument(doc)
                    }
                    workbench.splitActivePane(axis: .x)
                } label: {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 11))
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.plain)
                .help(localization.tr("Split Pane Right"))

                Button {
                    if let doc = selectedDocument {
                        workbench.activateDocument(doc)
                    }
                    workbench.splitActivePane(axis: .y)
                } label: {
                    Image(systemName: "rectangle.split.1x2")
                        .font(.system(size: 11))
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.plain)
                .help(localization.tr("Split Pane Down"))

                if multiplePanes {
                    Button {
                        if let doc = selectedDocument {
                            workbench.activateDocument(doc)
                        }
                        workbench.closeActiveSplitPane()
                    } label: {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.system(size: 10))
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(localization.tr("Close Split Pane"))
                }
            }
            .padding(.horizontal, 6)
        }
        .frame(height: 29)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func tabDisplayTitle(for doc: SheetDocument) -> String {
        let base = (doc.name as NSString).lastPathComponent
        let stripped = base.lowercased().hasSuffix(".cts") ? String(base.dropLast(4)) : base
        return stripped.isEmpty ? localization.tr("Untitled") : stripped
    }

    private func handleTabDrop(providers: [NSItemProvider], targetID: String, position: TabDropPosition) -> Bool {
        guard let provider = providers.first else { return false }
        provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
            let raw: String?
            if let data = item as? Data {
                raw = String(data: data, encoding: .utf8)
            } else if let str = item as? String {
                raw = str
            } else {
                raw = nil
            }
            guard let raw, raw.hasPrefix("treesheets-tab:") else { return }
            let draggedID = String(raw.dropFirst("treesheets-tab:".count))
            Task { @MainActor in
                workbench.moveTab(draggedID, to: targetID, position: position)
            }
        }
        return true
    }
}

private struct TabChipView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    let doc: SheetDocument
    let isSelectedInGroup: Bool
    let isFocusedPane: Bool
    let onSelectNeighbor: (Int) -> Void

    private var titleText: String {
        let base = (doc.name as NSString).lastPathComponent
        let stripped = base.lowercased().hasSuffix(".cts") ? String(base.dropLast(4)) : base
        return (stripped.isEmpty ? localization.tr("Untitled") : stripped) + doc.modifiedMark
    }

    var body: some View {
        HStack(spacing: 4) {
            if doc.protection != nil {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }

            Button {
                workbench.activateDocument(doc)
            } label: {
                Text(titleText)
                    .font(.system(size: 11.5, weight: isSelectedInGroup ? .semibold : .regular))
                    .foregroundStyle(isSelectedInGroup ? .primary : .secondary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .onKeyPress(.leftArrow) {
                onSelectNeighbor(-1)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                onSelectNeighbor(1)
                return .handled
            }
            .onKeyPress(.home) {
                onSelectNeighbor(Int.min)
                return .handled
            }
            .onKeyPress(.end) {
                onSelectNeighbor(Int.max)
                return .handled
            }

            Button {
                _ = workbench.closeDocument(doc)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(localization.tr("Close")) \(titleText)")
        }
        .padding(.leading, 8)
        .padding(.trailing, 5)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(
                    isSelectedInGroup
                        ? (isFocusedPane ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.09))
                        : Color.clear
                )
        )
        .help(doc.fileURL?.path ?? doc.name)
        .onDrag {
            NSItemProvider(object: "treesheets-tab:\(doc.id)" as NSString)
        }
        .onDrop(of: [UTType.plainText], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                let raw: String?
                if let data = item as? Data {
                    raw = String(data: data, encoding: .utf8)
                } else if let str = item as? String {
                    raw = str
                } else {
                    raw = nil
                }
                guard let raw, raw.hasPrefix("treesheets-tab:") else { return }
                let draggedID = String(raw.dropFirst("treesheets-tab:".count))
                Task { @MainActor in
                    workbench.moveTab(draggedID, to: doc.id, position: .before)
                }
            }
            return true
        }
        .contextMenu {
            Button(localization.tr("Split Pane Right")) {
                workbench.moveTab(doc.id, to: doc.id, position: .right)
                if (workbench.tabLayout?.groups.count ?? 1) == 1 {
                    workbench.activateDocument(doc)
                    workbench.splitActivePane(axis: .x)
                }
            }
            Button(localization.tr("Split Pane Down")) {
                workbench.moveTab(doc.id, to: doc.id, position: .bottom)
                if (workbench.tabLayout?.groups.count ?? 1) == 1 {
                    workbench.activateDocument(doc)
                    workbench.splitActivePane(axis: .y)
                }
            }
            Divider()
            Button(localization.tr("Save")) {
                _ = workbench.saveDocument(doc)
            }
            Button(localization.tr("Close Tab")) {
                _ = workbench.closeDocument(doc)
            }
        }
    }
}
