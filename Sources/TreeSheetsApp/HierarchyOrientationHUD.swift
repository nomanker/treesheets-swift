import SwiftUI
import TreeSheetsCore
import TreeSheetsMetal

/// Resolved translucent RGB tint for a non-current minimap tile carrying a custom `0xBBGGRR` cell background.
struct SpatialMinimapTileTint: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let opacity: Double
}

/// Resolved header bar state for the Spatial Context Minimap (`↑ <Parent>` normally, `→ <Hovered Tile>` on hover).
struct SpatialMinimapHeaderState: Equatable, Sendable {
    let symbol: String
    let title: String
    let coordText: String
    let isHoverPreview: Bool
}

/// Pure, testable helpers for Spatial Context Minimap cell-fill tinting (`0xBBGGRR`) and hovered-tile header preview.
enum SpatialMinimapHelper {
    /// Returns a subtle RGB tint for non-current cells with a custom background different from `documentBackground`
    /// and pure white (`0xFFFFFF`), or `nil` when the default tile styling should be used.
    static func tileTint(
        cellBackground: UInt32,
        documentBackground: UInt32,
        isCurrent: Bool,
        hasSubgrid: Bool,
        isHovered: Bool
    ) -> SpatialMinimapTileTint? {
        guard !isCurrent else { return nil }
        let cellBG = cellBackground & 0xFFFFFF
        let docBG = documentBackground & 0xFFFFFF
        guard cellBG != docBG && cellBG != 0xFFFFFF else { return nil }
        let (r, g, b) = TreeSheetsColor.normalizedComponents(cellBG)
        let opacity: Double
        if isHovered {
            opacity = 0.78
        } else if hasSubgrid {
            opacity = 0.58
        } else {
            opacity = 0.48
        }
        return SpatialMinimapTileTint(
            red: Double(r),
            green: Double(g),
            blue: Double(b),
            opacity: opacity
        )
    }

    /// Resolves the single-line title (or localized `Cell (%c, %r)` fallback) for cell `cellIndex` inside `parentGrid`.
    static func singleLineTitle(
        forCellIndex cellIndex: Int,
        in parentGrid: TreeSheetsCore.Grid,
        parentPath: CellPath,
        evaluatedFormulas: [CellPath: String],
        cellFallbackTemplate: String
    ) -> String {
        guard parentGrid.cols > 0, cellIndex >= 0, cellIndex < parentGrid.cells.count else {
            return ""
        }
        let col = cellIndex % parentGrid.cols
        let row = cellIndex / parentGrid.cols
        let cell = parentGrid.cells[cellIndex]
        let cellPath = parentPath + [cellIndex]
        let rawText = (evaluatedFormulas[cellPath] ?? cell.text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = rawText.components(separatedBy: CharacterSet.newlines).first ?? ""
        if !firstLine.isEmpty {
            return firstLine
        }
        return cellFallbackTemplate
            .replacingOccurrences(of: "%c", with: "\(col + 1)")
            .replacingOccurrences(of: "%r", with: "\(row + 1)")
    }

    /// Computes the minimap header bar state: shows `→ <Hovered Title>` + `(row,col)` while hovering a sibling tile,
    /// reverting immediately to `↑ <Parent Title>` + `(currentRow,currentCol)` when no tile is hovered.
    static func headerState(
        parentTitle: String,
        currentRow: Int,
        currentCol: Int,
        hoveredCellIndex: Int?,
        parentGrid: TreeSheetsCore.Grid,
        parentPath: CellPath,
        evaluatedFormulas: [CellPath: String],
        cellFallbackTemplate: String
    ) -> SpatialMinimapHeaderState {
        if let hoveredIdx = hoveredCellIndex,
           parentGrid.cols > 0,
           hoveredIdx >= 0,
           hoveredIdx < parentGrid.cells.count {
            let hoveredRow = hoveredIdx / parentGrid.cols
            let hoveredCol = hoveredIdx % parentGrid.cols
            let hoveredTitle = singleLineTitle(
                forCellIndex: hoveredIdx,
                in: parentGrid,
                parentPath: parentPath,
                evaluatedFormulas: evaluatedFormulas,
                cellFallbackTemplate: cellFallbackTemplate
            )
            return SpatialMinimapHeaderState(
                symbol: "→",
                title: hoveredTitle,
                coordText: "\(hoveredRow + 1),\(hoveredCol + 1)",
                isHoverPreview: true
            )
        }
        return SpatialMinimapHeaderState(
            symbol: "↑",
            title: parentTitle,
            coordText: "\(currentRow + 1),\(currentCol + 1)",
            isHoverPreview: false
        )
    }
}

/// Spatial orientation HUD overlaid on each interactive canvas pane so users always feel
/// *where* they are in the TreeSheets hierarchy during and after 120Hz Metal zoom transitions:
/// 1. Persistent, compact frosted-glass depth & quick-back pill at top-left whenever `depth > 0`.
/// 2. Transient, non-blocking top-center level-transition toast showing direction + full trail on every zoom.
struct HierarchyOrientationHUD: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    let document: SheetDocument

    private struct Crumb: Identifiable, Equatable {
        let id: Int
        let depth: Int
        let title: String
    }

    @State private var lastDocID: String = ""
    @State private var lastViewPath: CellPath = []
    @State private var toastVisible: Bool = false
    @State private var toastDirection: HierarchyTransitionDirection = .zoomIn
    @State private var toastCrumbs: [Crumb] = []
    @State private var toastDepth: Int = 0
    @State private var hideTask: Task<Void, Never>? = nil
    @State private var hoveredMinimapCellIndex: Int? = nil
    @State private var hoveredParentHeader: Bool = false

    private var currentViewPath: CellPath {
        document.doc.view
    }

    private var viewSignature: String {
        "\(document.id):\(currentViewPath.map(String.init).joined(separator: "."))"
    }

    private func buildCrumbs(for view: CellPath) -> [Crumb] {
        var result: [Crumb] = [
            Crumb(id: 0, depth: 0, title: localization.tr("Overview"))
        ]
        guard !view.isEmpty else { return result }
        let evaluated = document.evaluatedFormulas(variables: workbench.variables(for: document))
        var currentCell = document.doc.root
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
            result.append(Crumb(id: i + 1, depth: i + 1, title: firstLine.isEmpty ? fallback : firstLine))
        }
        return result
    }

    private func jumpToDepth(_ targetDepth: Int) {
        let delta = targetDepth - document.doc.view.count
        guard delta != 0 else { return }
        if workbench.activeDocument?.id != document.id {
            workbench.activateDocument(document, focusCanvas: false)
        }
        _ = document.zoom(delta)
        workbench.syncLinkedViews(from: document)
        workbench.bumpRevision(persistSession: true)
        workbench.focusActiveCanvas()
    }

    var body: some View {
        let _ = workbench.revisionToken
        let depth = currentViewPath.count
        let showDepthHUD = !workbench.launchConfig.headless && workbench.settings.showSpatialDepthHUD
        let showMinimap = !workbench.launchConfig.headless && workbench.settings.showSpatialMinimap && depth > 0
        let crumbs = (showDepthHUD || showMinimap) ? buildCrumbs(for: currentViewPath) : []

        ZStack(alignment: .top) {
            // 1. Persistent unobtrusive top-left depth anchor pill when zoomed (`depth > 0`),
            //    or minimal Overview History pill when at `depth == 0` with forward view history available (`⌘]`).
            if showDepthHUD && depth > 0 {
                HStack {
                    zoomedDepthAnchorPill(depth: depth, crumbs: crumbs)
                    Spacer()
                }
                .padding(.top, 10)
                .padding(.leading, 12)
                .transition(.move(edge: .top).combined(with: .opacity))
            } else if showDepthHUD && depth == 0 && document.canNavigateViewForward {
                HStack {
                    overviewHistoryAnchorPill()
                    Spacer()
                }
                .padding(.top, 10)
                .padding(.leading, 12)
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            // 2. Transient top-center spatial trail banner on every hierarchy zoom (never blocks clicks/drags)
            if showDepthHUD && toastVisible {
                spatialTransitionToast
                    .padding(.top, 12)
                    .allowsHitTesting(false)
                    .transition(
                        .asymmetric(
                            insertion: .scale(scale: 0.94, anchor: .top).combined(with: .opacity),
                            removal: .opacity
                        )
                    )
            }

            // 3. Interactive bottom-right Spatial Context Minimap card (`SHOWMINIMAP`, only when zoomed `depth > 0`)
            if showMinimap {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        spatialContextMinimapCard(depth: depth, crumbs: crumbs)
                    }
                }
                .padding(.trailing, 12)
                .padding(.bottom, 12)
                .transition(.scale(scale: 0.94, anchor: .bottomTrailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            lastDocID = document.id
            lastViewPath = currentViewPath
        }
        .onDisappear {
            hideTask?.cancel()
            hideTask = nil
        }
        .onChange(of: viewSignature) { _, _ in
            let nextDocID = document.id
            let nextPath = document.doc.view
            defer {
                lastDocID = nextDocID
                lastViewPath = nextPath
            }
            hoveredMinimapCellIndex = nil
            // Only show transition banner when Spatial Depth HUD is enabled, non-headless, and switching hierarchy levels within the SAME document.
            guard !workbench.launchConfig.headless, workbench.settings.showSpatialDepthHUD, nextDocID == lastDocID, nextPath != lastViewPath else { return }

            let dir: HierarchyTransitionDirection
            if nextPath.count > lastViewPath.count && nextPath.starts(with: lastViewPath) {
                dir = .zoomIn
            } else if lastViewPath.count > nextPath.count && lastViewPath.starts(with: nextPath) {
                dir = .zoomOut
            } else {
                dir = .lateral
            }

            toastDirection = dir
            toastCrumbs = buildCrumbs(for: nextPath)
            toastDepth = nextPath.count

            withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                toastVisible = true
            }
            hideTask?.cancel()
            hideTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_900_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.28)) {
                    toastVisible = false
                }
            }
        }
    }

    @ViewBuilder
    private func zoomedDepthAnchorPill(depth: Int, crumbs: [Crumb]) -> some View {
        let currentTitle = crumbs.last?.title ?? localization.tr("Overview")
        let parentTitle = crumbs.count >= 2 ? crumbs[crumbs.count - 2].title : localization.tr("Overview")
        let levelLabel = localization.tr("Level %d").replacingOccurrences(of: "%d", with: "\(depth)")
        let siblingIndices = workbench.siblingSubgridIndices(in: document)
        let hasMultipleSiblings = siblingIndices.count >= 2
        let currentSiblingPos = currentViewPath.last.flatMap { siblingIndices.firstIndex(of: $0) } ?? 0
        let siblingPositionValue = "\(currentSiblingPos + 1)/\(max(1, siblingIndices.count))"

        HStack(spacing: 4) {
            Button {
                jumpToDepth(max(0, depth - 1))
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(WorkbenchPalette.accent)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(localization.tr("Back"))
            .accessibilityLabel(localization.tr("Back"))
            .accessibilityValue(parentTitle)
            .accessibilityHint(localization.tr("Return to parent level"))

            Rectangle()
                .fill(WorkbenchPalette.line)
                .frame(width: 1, height: 14)

            Menu {
                ForEach(crumbs) { crumb in
                    Button {
                        jumpToDepth(crumb.depth)
                    } label: {
                        let prefix = crumb.depth == 0 ? "L0" : "L\(crumb.depth)"
                        if crumb.depth == depth {
                            Text("\(prefix) · \(crumb.title) ✓")
                        } else {
                            Text("\(prefix) · \(crumb.title)")
                        }
                    }
                }
                if depth > 1 {
                    Divider()
                    Button(localization.tr("Back to Overview")) {
                        jumpToDepth(0)
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    // Compact visual depth dots (capped at 5 dots + badge)
                    HStack(spacing: 2.5) {
                        ForEach(0..<min(depth, 5), id: \.self) { idx in
                            Circle()
                                .fill(idx == min(depth, 5) - 1 ? WorkbenchPalette.accent : WorkbenchPalette.secondary.opacity(0.55))
                                .frame(width: 4.5, height: 4.5)
                        }
                    }
                    Text("L\(depth)")
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .foregroundStyle(WorkbenchPalette.accent)
                    Text("·")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(WorkbenchPalette.secondary)
                    Text(currentTitle)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(WorkbenchPalette.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 160, alignment: .leading)
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("\(levelLabel) · \(crumbs.map(\.title).joined(separator: " › "))")
            .accessibilityLabel("\(levelLabel) · \(currentTitle)")
            .accessibilityValue(crumbs.map(\.title).joined(separator: " › "))
            .accessibilityHint(localization.tr("Choose a hierarchy level to jump to"))

            if hasMultipleSiblings {
                Rectangle()
                    .fill(WorkbenchPalette.line)
                    .frame(width: 1, height: 14)

                HStack(spacing: 1) {
                    Button {
                        _ = workbench.stepSiblingSubgrid(delta: -1, in: document)
                    } label: {
                        Text("‹")
                            .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(WorkbenchPalette.secondary)
                            .frame(width: 18, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(localization.tr("Previous Sibling Subgrid"))
                    .accessibilityLabel(localization.tr("Previous Sibling Subgrid"))
                    .accessibilityValue(siblingPositionValue)
                    .accessibilityHint(localization.tr("Switch to the previous sibling subgrid"))

                    Button {
                        _ = workbench.stepSiblingSubgrid(delta: 1, in: document)
                    } label: {
                        Text("›")
                            .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(WorkbenchPalette.secondary)
                            .frame(width: 18, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(localization.tr("Next Sibling Subgrid"))
                    .accessibilityLabel(localization.tr("Next Sibling Subgrid"))
                    .accessibilityValue(siblingPositionValue)
                    .accessibilityHint(localization.tr("Switch to the next sibling subgrid"))
                }
            }

            if document.canNavigateViewBack || document.canNavigateViewForward {
                Rectangle()
                    .fill(WorkbenchPalette.line)
                    .frame(width: 1, height: 14)

                viewHistoryButtons(
                    canBack: document.canNavigateViewBack,
                    canForward: document.canNavigateViewForward,
                    showBackWhenUnavailable: true
                )
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(WorkbenchPalette.accent.opacity(0.28), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.10), radius: 6, x: 0, y: 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(localization.tr("Show Spatial Depth HUD"))
    }

    @ViewBuilder
    private func overviewHistoryAnchorPill() -> some View {
        let canBack = document.canNavigateViewBack
        let canForward = document.canNavigateViewForward

        HStack(spacing: 4) {
            HStack(spacing: 4) {
                Text("L0")
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    .foregroundStyle(WorkbenchPalette.accent)
                Text("·")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(WorkbenchPalette.secondary)
                Text(localization.tr("Overview"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(WorkbenchPalette.text)
                    .lineLimit(1)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)

            Rectangle()
                .fill(WorkbenchPalette.line)
                .frame(width: 1, height: 14)

            viewHistoryButtons(
                canBack: canBack,
                canForward: canForward,
                showBackWhenUnavailable: false
            )
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(WorkbenchPalette.accent.opacity(0.28), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.10), radius: 6, x: 0, y: 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(localization.tr("View History"))
    }

    @ViewBuilder
    private func viewHistoryButtons(
        canBack: Bool,
        canForward: Bool,
        showBackWhenUnavailable: Bool
    ) -> some View {
        HStack(spacing: 1) {
            if showBackWhenUnavailable || canBack {
                Button {
                    _ = workbench.navigateViewBack(in: document)
                    workbench.focusActiveCanvas()
                } label: {
                    Image(systemName: "arrow.backward")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(canBack ? WorkbenchPalette.accent : WorkbenchPalette.secondary.opacity(0.35))
                        .frame(width: 20, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canBack)
                .help("\(localization.tr("Back in View History")) (⌘[)")
                .accessibilityLabel(localization.tr("Back in View History"))
                .accessibilityValue(canBack ? "\(document.viewHistoryBack.count)" : localization.tr("Unavailable"))
                .accessibilityHint(localization.tr("Return to the previous view in navigation history"))
            }

            Button {
                _ = workbench.navigateViewForward(in: document)
                workbench.focusActiveCanvas()
            } label: {
                Image(systemName: "arrow.forward")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(canForward ? WorkbenchPalette.accent : WorkbenchPalette.secondary.opacity(0.35))
                    .frame(width: 20, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canForward)
            .help("\(localization.tr("Forward in View History")) (⌘])")
            .accessibilityLabel(localization.tr("Forward in View History"))
            .accessibilityValue(canForward ? "\(document.viewHistoryForward.count)" : localization.tr("Unavailable"))
            .accessibilityHint(localization.tr("Advance to the next view in navigation history"))
        }
    }

    @ViewBuilder
    private var spatialTransitionToast: some View {
        let iconName: String = {
            switch toastDirection {
            case .zoomIn: return "arrow.down.forward.circle.fill"
            case .zoomOut: return "arrow.up.backward.circle.fill"
            case .lateral: return "arrow.left.arrow.right.circle.fill"
            }
        }()
        let badgeText = toastDepth == 0
            ? localization.tr("Overview")
            : localization.tr("Level %d").replacingOccurrences(of: "%d", with: "\(toastDepth)")
        let visibleCrumbs = toastCrumbs.count > 4 ? Array(toastCrumbs.suffix(4)) : toastCrumbs
        let truncatedLeading = toastCrumbs.count > 4

        HStack(spacing: 6) {
            Image(systemName: iconName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.accent)

            Text(badgeText)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(WorkbenchPalette.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(WorkbenchPalette.accent.opacity(0.12), in: Capsule())

            HStack(spacing: 4) {
                if truncatedLeading {
                    Text("…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(WorkbenchPalette.secondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(WorkbenchPalette.secondary.opacity(0.7))
                }
                ForEach(Array(visibleCrumbs.enumerated()), id: \.element.id) { idx, crumb in
                    if idx > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(WorkbenchPalette.secondary.opacity(0.7))
                    }
                    let isCurrent = (crumb.depth == toastDepth)
                    Text(crumb.title)
                        .font(.system(size: 11.5, weight: isCurrent ? .semibold : .regular))
                        .foregroundStyle(isCurrent ? WorkbenchPalette.text : WorkbenchPalette.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: isCurrent ? 160 : 96, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(WorkbenchPalette.accent.opacity(0.24), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 3)
    }

    // MARK: - Interactive Spatial Context Minimap (`SHOWMINIMAP`, ~148×104pt bottom-right card)

    @ViewBuilder
    private func spatialContextMinimapCard(depth: Int, crumbs: [Crumb]) -> some View {
        let parentPath = Array(currentViewPath.dropLast())
        if let currentChildIdx = currentViewPath.last,
           let parentGrid = document.doc.cell(at: parentPath)?.grid,
           parentGrid.cols > 0,
           parentGrid.rows > 0,
           !parentGrid.cells.isEmpty {
            let totalCols = parentGrid.cols
            let totalRows = parentGrid.rows
            let maxBlocks = 12
            let visibleCols = min(totalCols, maxBlocks)
            let visibleRows = min(totalRows, maxBlocks)
            let curCol = currentChildIdx % totalCols
            let curRow = currentChildIdx / totalCols
            let colStart = max(0, min(totalCols - visibleCols, curCol - visibleCols / 2))
            let rowStart = max(0, min(totalRows - visibleRows, curRow - visibleRows / 2))
            let parentTitle = (crumbs.count >= 2 ? crumbs[crumbs.count - 2].title : localization.tr("Overview"))
            let evaluated = document.evaluatedFormulas(variables: workbench.variables(for: document))
            let cellFallbackTemplate = localization.tr("Cell (%c, %r)")
            let header = SpatialMinimapHelper.headerState(
                parentTitle: parentTitle,
                currentRow: curRow,
                currentCol: curCol,
                hoveredCellIndex: hoveredMinimapCellIndex,
                parentGrid: parentGrid,
                parentPath: parentPath,
                evaluatedFormulas: evaluated,
                cellFallbackTemplate: cellFallbackTemplate
            )
            let docBG = document.doc.root.background

            VStack(spacing: 5) {
                // Clickable parent header bar (`↑ <Parent Title>` normally; live `→ <Hovered Title>` when hovering a tile)
                Button {
                    jumpToDepth(max(0, depth - 1))
                } label: {
                    HStack(spacing: 4) {
                        Text(header.symbol)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(WorkbenchPalette.accent)
                        Text(header.title)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(header.isHoverPreview ? WorkbenchPalette.accent : WorkbenchPalette.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 2)
                        Text(header.coordText)
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(WorkbenchPalette.secondary)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(hoveredParentHeader ? WorkbenchPalette.accent.opacity(0.14) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    hoveredParentHeader = hovering
                }
                .help("\(localization.tr("Zoom Out")): \(parentTitle)")
                .accessibilityLabel("\(localization.tr("Zoom Out")): \(parentTitle)")
                .accessibilityValue(header.coordText)
                .accessibilityHint(localization.tr("Return to parent level"))

                // Miniature enclosing parent grid (`visibleCols × visibleRows`, capped at 12×12)
                VStack(spacing: 2) {
                    ForEach(0..<visibleRows, id: \.self) { rOffset in
                        let r = rowStart + rOffset
                        HStack(spacing: 2) {
                            ForEach(0..<visibleCols, id: \.self) { cOffset in
                                let c = colStart + cOffset
                                let idx = r * totalCols + c
                                if idx >= 0 && idx < parentGrid.cells.count {
                                    let cell = parentGrid.cells[idx]
                                    let isCurrent = (idx == currentChildIdx)
                                    let hasSubgrid = (cell.grid != nil && !(cell.grid?.cells.isEmpty ?? true))
                                    let isHovered = (hoveredMinimapCellIndex == idx)
                                    let customTint = SpatialMinimapHelper.tileTint(
                                        cellBackground: cell.background,
                                        documentBackground: docBG,
                                        isCurrent: isCurrent,
                                        hasSubgrid: hasSubgrid,
                                        isHovered: isHovered
                                    )
                                    let tooltipText = SpatialMinimapHelper.singleLineTitle(
                                        forCellIndex: idx,
                                        in: parentGrid,
                                        parentPath: parentPath,
                                        evaluatedFormulas: evaluated,
                                        cellFallbackTemplate: cellFallbackTemplate
                                    )
                                    let tileFill: Color = {
                                        if isCurrent {
                                            return WorkbenchPalette.accent
                                        }
                                        if let tint = customTint {
                                            return Color(.sRGB, red: tint.red, green: tint.green, blue: tint.blue, opacity: tint.opacity)
                                        }
                                        return hasSubgrid
                                            ? WorkbenchPalette.accent.opacity(isHovered ? 0.36 : 0.20)
                                            : WorkbenchPalette.secondary.opacity(isHovered ? 0.26 : 0.12)
                                    }()
                                    let tileStroke: Color = {
                                        if isCurrent {
                                            return Color.white.opacity(0.65)
                                        }
                                        if isHovered {
                                            return WorkbenchPalette.accent.opacity(0.85)
                                        }
                                        if let tint = customTint {
                                            return Color(.sRGB, red: tint.red, green: tint.green, blue: tint.blue, opacity: 0.45)
                                        }
                                        return Color.clear
                                    }()

                                    Button {
                                        workbench.jumpToSiblingCellInParentGrid(childIndex: idx, in: document)
                                    } label: {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 2.5)
                                                .fill(tileFill)
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 2.5)
                                                        .strokeBorder(
                                                            tileStroke,
                                                            lineWidth: isCurrent ? 1 : 0.75
                                                        )
                                                )

                                            if hasSubgrid && !isCurrent {
                                                Circle()
                                                    .fill(WorkbenchPalette.accent.opacity(0.90))
                                                    .frame(width: 3.5, height: 3.5)
                                                    .overlay(
                                                        Circle()
                                                            .stroke(
                                                                customTint != nil ? Color.white.opacity(0.75) : Color.clear,
                                                                lineWidth: 0.6
                                                            )
                                                    )
                                            }
                                        }
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .onHover { hovering in
                                        if hovering {
                                            hoveredMinimapCellIndex = idx
                                        } else if hoveredMinimapCellIndex == idx {
                                            hoveredMinimapCellIndex = nil
                                        }
                                    }
                                    .help(tooltipText)
                                    .accessibilityLabel(tooltipText)
                                    .accessibilityValue(
                                        isCurrent
                                            ? localization.tr("Current subgrid")
                                            : (hasSubgrid ? localization.tr("Subgrid") : localization.tr("Cell"))
                                    )
                                    .accessibilityHint(
                                        hasSubgrid
                                            ? localization.tr("Jump to this sibling subgrid")
                                            : localization.tr("Zoom out and select this cell")
                                    )
                                    .accessibilityAddTraits(isCurrent ? .isSelected : [])
                                }
                            }
                        }
                    }
                }
                .frame(width: 132, height: 68)
            }
            .padding(8)
            .frame(width: 148, height: 104)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(WorkbenchPalette.accent.opacity(0.24), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.11), radius: 8, x: 0, y: 2)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(localization.tr("Show Spatial Minimap"))
            .accessibilityValue("\(parentTitle) (\(curRow + 1),\(curCol + 1))")
        }
    }
}
