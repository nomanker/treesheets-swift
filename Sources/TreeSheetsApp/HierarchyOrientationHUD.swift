import SwiftUI
import TreeSheetsCore
import TreeSheetsMetal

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
        let crumbs = buildCrumbs(for: currentViewPath)

        ZStack(alignment: .top) {
            // 1. Persistent unobtrusive top-left depth anchor pill when zoomed into a sub-level (`depth > 0`)
            if depth > 0 {
                HStack {
                    zoomedDepthAnchorPill(depth: depth, crumbs: crumbs)
                    Spacer()
                }
                .padding(.top, 10)
                .padding(.leading, 12)
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            // 2. Transient top-center spatial trail banner on every hierarchy zoom (never blocks clicks/drags)
            if toastVisible {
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
            // Only show transition banner when switching hierarchy levels within the SAME document.
            guard nextDocID == lastDocID, nextPath != lastViewPath else { return }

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
        let levelLabel = localization.tr("Level %d").replacingOccurrences(of: "%d", with: "\(depth)")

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
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(WorkbenchPalette.accent.opacity(0.28), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.10), radius: 6, x: 0, y: 2)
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
}
