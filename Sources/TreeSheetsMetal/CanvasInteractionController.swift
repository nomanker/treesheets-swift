import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import simd
import TreeSheetsCore

private typealias Picture = TreeSheetsCore.Picture

// MARK: - Wheel & IME Supporting Value Types

public enum CanvasWheelOutcome: Equatable {
    case none
    case panned
    case zoomed
    case resizedWidth
    case resizedText
    case adjustedFontSize(Int)
}

public struct IMECompositionState: Equatable, Sendable {
    public var cellPath: CellPath
    /// UTF-16 range in the committed `Cell.text` that this active IME session replaces.
    public var baseReplacementRange: NSRange
    /// Cleaned marked preview string supplied by macOS IME.
    public var markedText: String
    /// Selected UTF-16 subrange relative to `markedText`.
    public var markedSelectedRange: NSRange

    public init(
        cellPath: CellPath,
        baseReplacementRange: NSRange,
        markedText: String,
        markedSelectedRange: NSRange
    ) {
        self.cellPath = cellPath
        self.baseReplacementRange = baseReplacementRange
        self.markedText = markedText
        self.markedSelectedRange = markedSelectedRange
    }
}

public enum CanvasPointerDownOutcome: Equatable {
    case none
    case changedSelection
    case startedPan
    case startedPhotoResize
    case startedColumnDividerOrClick
    case startedFoldPeek
    case toggledCheckbox
    case requestedCommand(String)
    case openedInternalLink
    case openedExternalLink(String)
    case updatedInlineCaret
}

public enum CanvasPointerUpOutcome: Equatable {
    case none
    case committedPhotoResize
    case committedColumnResize
    case finishedFoldPeek(mutated: Bool)
    case committedCellDrag(mutated: Bool)
    case toggledMultiSelection
    case beganInlineEdit
    case openedInternalLink
    case openedExternalLink(String)
    case finishedSelection
}

// MARK: - CanvasInteractionController

@MainActor
public final class CanvasInteractionController {

    // MARK: - Internal State Structs

    private struct LayoutCacheKey: Equatable {
        var documentID: String
        var revision: Int
        var syncGeneration: UInt64
        var viewPath: CellPath
        var viewOptions: ViewOptions
        var filtered: Set<CellPath>?
        var activeEditPath: CellPath?
        var composingCellPath: CellPath?
        var composingPreviewText: String?
    }

    private struct ViewportStateKey: Hashable {
        let documentID: String
        let viewPath: CellPath
    }

    private struct SavedViewportState: Equatable {
        var scrollX: Double
        var scrollY: Double
        var overscrollX: Double
        var overscrollY: Double
    }

    private struct CameraTransition {
        var from: CanvasCamera
        var to: CanvasCamera
        var startTime: CFTimeInterval
        var duration: CFTimeInterval
    }

    private struct PhotoResizeSession {
        var cellPath: CellPath
        var picture: Picture
        var handle: PictureResizeHandle
        var initialRect: CGRect
        var startDocPoint: CGPoint
        var startViewPoint: CGPoint
        var displayScale: Double
        var maxScale: Double
        var axisX: Double
        var axisY: Double
        var fixedX: Double
        var fixedY: Double
        var currentNextScale: Double
        var moved: Bool
    }

    private struct ColumnDividerDragSession {
        var gridPath: CellPath
        var col: Int
        var startViewPoint: CGPoint
        var startDocX: Double
        var initialWidth: Int
        var currentWidth: Int
        var didDrag: Bool
        var didMutate: Bool
        var downModifiers: NSEvent.ModifierFlags
    }

    private struct FoldPeekSession {
        var rootPath: CellPath
        var unfoldedPaths: [CellPath]
        var startTime: CFTimeInterval
    }

    private enum CellDragKind: Equatable {
        case range
        case knob
        case move
        case copy
        case none
    }

    private struct CellDragSession {
        var start: GridSelection
        var startViewPoint: CGPoint
        var kind: CellDragKind
        var moved: Bool
        var before: [GridSelection]
        var clickCaretUTF16: Int?
        var pendingLink: (target: String, internalLink: Bool)?
    }

    private enum ActiveDrag {
        case none
        case panning(lastViewPoint: CGPoint)
        case photoResize(PhotoResizeSession)
        case columnDivider(ColumnDividerDragSession)
        case foldPeek(FoldPeekSession)
        case textSelection(cellPath: CellPath, anchorStartUTF16: Int, anchorEndUTF16: Int, wordSnap: Bool)
        case cellDrag(CellDragSession)
    }

    // MARK: - Constants

    public static let zoomAnimationDuration: CFTimeInterval = 0.13
    public static let maxSavedViewportCount: Int = 256
    private static let logZoomStep: Double = log(1.4)
    private static let edgeStripInset: Double = 8.0

    // MARK: - Public Observable Properties

    public private(set) var document: SheetDocument
    public private(set) var configuration: CanvasHostConfiguration
    public private(set) var viewportSize: CGSize
    public var contentsScale: CGFloat

    public private(set) var targetCamera: CanvasCamera = CanvasCamera()
    public private(set) var hoveredPath: CellPath? = nil
    public private(set) var hoveredSelection: GridSelection? = nil
    public private(set) var hoverFoldIconRect: CGRect? = nil
    public private(set) var hoverCheckRect: CGRect? = nil
    public private(set) var hoverNoteRect: CGRect? = nil
    public private(set) var imeState: IMECompositionState? = nil
    public private(set) var picturePreview: PictureResizePreview? = nil
    public private(set) var dragIndicator: DragDropIndicator? = nil
    public var externalDragIndicator: DragDropIndicator? = nil

    public var hasBadgeHover: Bool {
        hoverFoldIconRect != nil || hoverCheckRect != nil || hoverNoteRect != nil
    }

    public private(set) var layoutComputationCount: Int = 0

    // MARK: - Private Camera & Gesture Fields

    private var cachedLayoutKey: LayoutCacheKey? = nil
    private var cachedLayoutRoot: LayoutBox? = nil
    private var cachedDisplaySheet: Sheet? = nil
    private var cachedFormulaResults: [CellPath: String] = [:]

    private var scrollX: Double = 0.0
    private var scrollY: Double = 0.0
    private var overscrollX: Double = 0.0
    private var overscrollY: Double = 0.0
    private var savedViewports: [ViewportStateKey: SavedViewportState] = [:]
    private var savedViewportOrder: [ViewportStateKey] = []
    private var currentViewportKey: ViewportStateKey

    public var savedViewportCount: Int {
        savedViewports.count
    }

    private var lastObservedSelection: GridSelection?
    private var lastReconciledSelection: GridSelection?
    private var lastObservedDocumentID: String
    private var lastObservedViewPath: CellPath
    private var lastObservedCentered: Bool
    private var lastObservedScaled: Bool
    private var lastObservedHoverShadow: Bool

    public struct ActiveHierarchyTransition {
        public let token: UUID
        public let pluginID: String
        public let direction: HierarchyTransitionDirection
        public let lateralDirection: SIMD2<Float>
        public let fromView: CellPath
        public let toView: CellPath
        public let outgoingScene: CanvasRenderScene
        public let sourceRect: CGRect
        public let targetRect: CGRect
        public let startTime: CFTimeInterval
        public let duration: TimeInterval
        public var currentFrame: HierarchyTransitionFrame
    }

    public struct LandingCellPulse {
        public let cellPath: CellPath
        public let startTime: CFTimeInterval
        public let duration: TimeInterval
        public var opacity: Float
    }

    private var cameraTransition: CameraTransition? = nil
    private var lastTransitionCamera: CanvasCamera? = nil

    public private(set) var activeHierarchyTransition: ActiveHierarchyTransition? = nil
    public private(set) var landingPulse: LandingCellPulse? = nil
    private var lastStableSceneSnapshot: (docID: String, viewPath: CellPath, scene: CanvasRenderScene)? = nil
    /// Tracks the latest incoming view scene on every frame (including mid-transition) so rapid
    /// multi-step dives (`L0 -> L1 -> L2`) and back-outs (`L2 -> L1 -> L0`) chain cleanly without double-triggering.
    private var lastPresentedSceneForChaining: (docID: String, viewPath: CellPath, scene: CanvasRenderScene)? = nil

    private var pinchTicks: Double = 0.0
    private var wheelTicks: Double = 0.0
    /// Status message produced by the most recent wheel/pinch gesture (`upstream/src/document.h:1376-1436`, `tscanvas.h:338-339, 369-370`).
    public private(set) var lastWheelStatusMessage: String? = nil
    private var activeDrag: ActiveDrag = .none
    private var edgeAutoScrollPoint: CGPoint? = nil
    private var lastEdgeScrollTimestamp: CFTimeInterval = 0.0
    private var foldSelectionHistory: [GridSelection?] = []
    private var lastClick1ExpandedRangeWithCmdShift: Bool = false

    // MARK: - Initialization

    public init(
        document: SheetDocument,
        configuration: CanvasHostConfiguration = CanvasHostConfiguration(),
        viewportSize: CGSize = CGSize(width: 800, height: 600),
        contentsScale: CGFloat = 2.0
    ) {
        self.document = document
        self.configuration = configuration
        self.viewportSize = CGSize(
            width: max(1.0, viewportSize.width),
            height: max(1.0, viewportSize.height)
        )
        self.contentsScale = max(1.0, contentsScale)
        self.currentViewportKey = ViewportStateKey(documentID: document.id, viewPath: document.doc.view)
        self.lastObservedSelection = document.doc.selection
        self.lastReconciledSelection = document.doc.selection
        self.lastObservedDocumentID = document.id
        self.lastObservedViewPath = document.doc.view
        self.lastObservedCentered = configuration.viewOptions.centered
        self.lastObservedScaled = configuration.viewOptions.scaled
        self.lastObservedHoverShadow = configuration.viewOptions.hoverShadow
        recomputeTargetCamera()
    }

    // MARK: - Camera & Animation Queries

    public var overscrollOffset: CGPoint {
        CGPoint(x: overscrollX, y: overscrollY)
    }

    public var lastKnownViewPath: CellPath {
        lastObservedViewPath
    }

    public var isAnimatingCamera: Bool {
        cameraTransition != nil
    }

    public var isAnimatingHierarchyTransition: Bool {
        activeHierarchyTransition != nil
    }

    public var isAnimatingLandingPulse: Bool {
        landingPulse != nil
    }

    public var isEdgeAutoScrolling: Bool {
        edgeAutoScrollPoint != nil
    }

    /// `true` whenever any active 120Hz animation (camera, hierarchy transition, landing pulse, or edge auto-scroll)
    /// requires DisplayLink ticks; returns `false` once settled so DisplayLink drops cleanly to 0% idle.
    public var needsDisplayLink: Bool {
        isAnimatingCamera
            || isAnimatingHierarchyTransition
            || isAnimatingLandingPulse
            || isEdgeAutoScrolling
    }

    public var isResizingPhoto: Bool {
        if case .photoResize = activeDrag { return true }
        return false
    }

    public var isPanning: Bool {
        if case .panning = activeDrag { return true }
        return false
    }

    public var presentedCamera: CanvasCamera {
        lastTransitionCamera ?? targetCamera
    }

    // MARK: - Document, Configuration & Viewport Synchronization

    public func updateViewportSize(_ newSize: CGSize) {
        let clamped = CGSize(width: max(1.0, newSize.width), height: max(1.0, newSize.height))
        guard clamped != viewportSize else { return }
        viewportSize = clamped
        recomputeTargetCamera(clampScroll: true)
    }

    public func syncDocumentAndConfiguration(
        document nextDocument: SheetDocument,
        configuration nextConfiguration: CanvasHostConfiguration
    ) {
        let docChanged = (nextDocument.id != lastObservedDocumentID) || (nextDocument !== document)
        if docChanged {
            persistCurrentViewportState()
            cancelActiveDrag(restoreSelection: false)
            stopCameraAnimationImmediately()
            imeState = nil
            _ = clearHover()
            activeHierarchyTransition = nil
            landingPulse = nil
            lastStableSceneSnapshot = nil
            lastPresentedSceneForChaining = nil
            wheelTicks = 0.0
            pinchTicks = 0.0
            lastWheelStatusMessage = nil
            foldSelectionHistory.removeAll(keepingCapacity: false)
            lastClick1ExpandedRangeWithCmdShift = false
        }

        let previousViewPath = lastObservedViewPath
        let previousSnapshot: (docID: String, viewPath: CellPath, scene: CanvasRenderScene)?
        if !docChanged,
           let stable = lastStableSceneSnapshot,
           stable.docID == nextDocument.id,
           stable.viewPath == previousViewPath {
            previousSnapshot = stable
        } else if !docChanged,
                  let chained = lastPresentedSceneForChaining,
                  chained.docID == nextDocument.id,
                  chained.viewPath == previousViewPath {
            previousSnapshot = chained
        } else {
            previousSnapshot = nil
        }

        let hoverShadowDisabled = lastObservedHoverShadow && !nextConfiguration.viewOptions.hoverShadow
        if hoverShadowDisabled {
            _ = clearHover()
        }

        self.document = nextDocument
        self.configuration = nextConfiguration
        if docChanged {
            lastReconciledSelection = nextDocument.doc.selection
        }
        reconcileExternalSelectionIfNeeded()

        if let ime = imeState, (nextDocument.editing == nil || nextDocument.onePath != ime.cellPath) {
            imeState = nil
        }

        let nextKey = ViewportStateKey(documentID: nextDocument.id, viewPath: nextDocument.doc.view)
        let viewChanged = (nextKey != currentViewportKey)
        let centeredChanged = (nextConfiguration.viewOptions.centered != lastObservedCentered)
        let optionsChanged = centeredChanged
            || (nextConfiguration.viewOptions.scaled != lastObservedScaled)

        if centeredChanged {
            // `upstream/src/tsframe.h:1848-1856` (`A_CENTERED` -> `doc->ResetAnchor()`): clear stale overscroll anchors.
            overscrollX = 0.0
            overscrollY = 0.0
            for key in Array(savedViewports.keys) {
                savedViewports[key]?.overscrollX = 0.0
                savedViewports[key]?.overscrollY = 0.0
            }
        }

        if viewChanged {
            if !docChanged {
                persistViewportState(for: currentViewportKey)
            }
            stopCameraAnimationImmediately()
            currentViewportKey = nextKey
            restoreViewportState(for: nextKey)
        } else if optionsChanged {
            overscrollX = 0.0
            overscrollY = 0.0
            recomputeTargetCamera(clampScroll: true, animateFrom: presentedCamera)
        } else {
            recomputeTargetCamera(clampScroll: true)
        }

        let selectionChanged = (nextDocument.doc.selection != lastObservedSelection)
        lastObservedDocumentID = nextDocument.id
        lastObservedViewPath = nextDocument.doc.view
        lastObservedCentered = nextConfiguration.viewOptions.centered
        lastObservedScaled = nextConfiguration.viewOptions.scaled
        lastObservedHoverShadow = nextConfiguration.viewOptions.hoverShadow
        lastObservedSelection = nextDocument.doc.selection
        lastReconciledSelection = nextDocument.doc.selection

        if viewChanged && !docChanged {
            if !isDraggingSelectionOrPhoto {
                revealSelection(animated: false)
            }
            if let prev = previousSnapshot {
                startHierarchyTransition(
                    fromView: previousViewPath,
                    outgoingScene: prev.scene,
                    toView: nextDocument.doc.view
                )
            }
        } else if selectionChanged && !docChanged && !isDraggingSelectionOrPhoto {
            revealSelection(animated: true)
        }
    }

    private func reconcileExternalSelectionIfNeeded() {
        guard !isDraggingSelectionOrPhoto else { return }
        guard document.doc.selection != lastReconciledSelection else { return }
        document.reconcileSelectionVisibility(through: false, options: configuration.viewOptions)
        lastReconciledSelection = document.doc.selection
    }

    private var isDraggingSelectionOrPhoto: Bool {
        switch activeDrag {
        case .none:
            return false
        default:
            return true
        }
    }

    // MARK: - Layout Caching & IME Composed Sheet Preview

    public func currentEffectiveEditingText() -> String? {
        guard let baseText = document.one?.text else { return nil }
        guard let ime = imeState, ime.cellPath == document.onePath else {
            return baseText
        }
        return Self.applyingIMEComposition(ime, to: baseText)
    }

    private static func applyingIMEComposition(_ ime: IMECompositionState, to baseText: String) -> String {
        let units = Array(baseText.utf16)
        let start = max(0, min(units.count, ime.baseReplacementRange.location))
        let end = max(start, min(units.count, ime.baseReplacementRange.location + max(0, ime.baseReplacementRange.length)))
        let prefix = String(utf16CodeUnits: Array(units[0..<start]), count: start)
        let suffix = String(utf16CodeUnits: Array(units[end..<units.count]), count: units.count - end)
        return prefix + ime.markedText + suffix
    }

    private func makeLayoutCacheKey() -> LayoutCacheKey {
        let activeEditPath: CellPath? = (document.editing != nil) ? document.onePath : nil
        let composingPath: CellPath?
        let composingPreview: String?
        if let ime = imeState, ime.cellPath == activeEditPath, let base = document.one?.text {
            composingPath = ime.cellPath
            composingPreview = Self.applyingIMEComposition(ime, to: base)
        } else {
            composingPath = nil
            composingPreview = nil
        }
        return LayoutCacheKey(
            documentID: document.id,
            revision: document.revision,
            syncGeneration: document.syncGeneration,
            viewPath: document.doc.view,
            viewOptions: configuration.viewOptions,
            filtered: document.filtered,
            activeEditPath: activeEditPath,
            composingCellPath: composingPath,
            composingPreviewText: composingPreview
        )
    }

    public func currentDisplaySheet() -> Sheet {
        _ = currentLayout()
        if imeState != nil, var composed = cachedDisplaySheet {
            composed.selection = document.doc.selection
            composed.view = document.doc.view
            return composed
        }
        return document.doc
    }

    @discardableResult
    public func currentLayout() -> LayoutBox {
        reconcileExternalSelectionIfNeeded()
        let key = makeLayoutCacheKey()
        if let existingKey = cachedLayoutKey,
           let existingLayout = cachedLayoutRoot,
           existingKey == key {
            return existingLayout
        }

        var displaySheet = document.doc
        if let ime = imeState,
           let composingPath = key.composingCellPath,
           let baseCell = displaySheet.cell(at: composingPath) {
            let startScalar = TreeSheetsTextNavigation.scalarOffset(
                in: baseCell.text,
                fromUTF16: ime.baseReplacementRange.location
            )
            let endScalar = TreeSheetsTextNavigation.scalarOffset(
                in: baseCell.text,
                fromUTF16: ime.baseReplacementRange.location + max(0, ime.baseReplacementRange.length)
            )
            displaySheet.root.modifyCell(at: composingPath) { cell in
                TreeSheetsRichText.replaceText(
                    &cell,
                    start: startScalar,
                    length: max(0, endScalar - startScalar),
                    inserted: ime.markedText,
                    typing: true
                )
            }
        }

        let formulas = document.evaluatedFormulas()
        let computed = TreeSheetsLayout.layout(
            sheet: displaySheet,
            options: configuration.viewOptions,
            filter: document.filtered,
            formulaResults: formulas
        )

        layoutComputationCount += 1
        cachedLayoutKey = key
        cachedLayoutRoot = computed
        cachedDisplaySheet = (imeState != nil) ? displaySheet : nil
        cachedFormulaResults = formulas
        return computed
    }

    // MARK: - Scene Construction

    public func inlineEditRenderState(caretVisible: Bool) -> InlineEditRenderState? {
        guard let edit = document.editing,
              let editPath = document.onePath else {
            return nil
        }
        if let ime = imeState, ime.cellPath == editPath, let composed = currentEffectiveEditingText() {
            let markedStartUTF16 = max(0, min(composed.utf16.count, ime.baseReplacementRange.location))
            let markedEndUTF16 = max(markedStartUTF16, min(composed.utf16.count, markedStartUTF16 + ime.markedText.utf16.count))
            let selStartUTF16 = max(
                markedStartUTF16,
                min(markedEndUTF16, markedStartUTF16 + max(0, ime.markedSelectedRange.location))
            )
            let selEndUTF16 = max(
                selStartUTF16,
                min(markedEndUTF16, selStartUTF16 + max(0, ime.markedSelectedRange.length))
            )
            let markedStartScalar = TreeSheetsTextNavigation.scalarOffset(in: composed, fromUTF16: markedStartUTF16)
            let markedEndScalar = TreeSheetsTextNavigation.scalarOffset(in: composed, fromUTF16: markedEndUTF16)
            let caretStartScalar = TreeSheetsTextNavigation.scalarOffset(in: composed, fromUTF16: selStartUTF16)
            let caretEndScalar = TreeSheetsTextNavigation.scalarOffset(in: composed, fromUTF16: selEndUTF16)
            return InlineEditRenderState(
                cellPath: editPath,
                scalarStart: caretStartScalar,
                scalarEnd: caretEndScalar,
                markedScalarRange: markedStartScalar..<markedEndScalar,
                caretVisible: caretVisible
            )
        }

        guard let baseText = document.one?.text else { return nil }
        let sStart = TreeSheetsTextNavigation.scalarOffset(in: baseText, fromUTF16: edit.caret.start)
        let sEnd = TreeSheetsTextNavigation.scalarOffset(in: baseText, fromUTF16: edit.caret.end)
        return InlineEditRenderState(
            cellPath: editPath,
            scalarStart: sStart,
            scalarEnd: sEnd,
            markedScalarRange: nil,
            caretVisible: caretVisible
        )
    }

    public func buildRenderScene(caretVisible: Bool) -> CanvasRenderScene {
        // Detect direct `document.doc.view` changes (e.g. standalone canvas key commands) before building scene,
        // supporting both settled views, just-settled transitions, and rapid mid-transition chaining/reversals.
        if activeHierarchyTransition == nil,
           let snap = lastStableSceneSnapshot ?? lastPresentedSceneForChaining,
           snap.docID == document.id,
           snap.viewPath != document.doc.view {
            let oldView = snap.viewPath
            currentViewportKey = ViewportStateKey(documentID: document.id, viewPath: document.doc.view)
            lastObservedViewPath = document.doc.view
            recomputeTargetCamera(clampScroll: true)
            startHierarchyTransition(fromView: oldView, outgoingScene: snap.scene, toView: document.doc.view)
        } else if let active = activeHierarchyTransition,
                  active.toView != document.doc.view,
                  let chained = lastPresentedSceneForChaining,
                  chained.docID == document.id,
                  chained.viewPath == active.toView {
            let oldView = active.toView
            currentViewportKey = ViewportStateKey(documentID: document.id, viewPath: document.doc.view)
            lastObservedViewPath = document.doc.view
            recomputeTargetCamera(clampScroll: true)
            startHierarchyTransition(fromView: oldView, outgoingScene: chained.scene, toView: document.doc.view)
        }

        let layoutRoot = currentLayout()
        let displaySheet = currentDisplaySheet()

        let effectiveExtras: [GridSelection]
        if case .cellDrag(let drag) = activeDrag, drag.kind == .move, !drag.moved {
            effectiveExtras = drag.before.filter { $0 != displaySheet.selection }
        } else {
            effectiveExtras = document.extraSelections
        }

        var pulseRect: CGRect? = nil
        var pulseOpacity: Float = 0.0
        if let pulse = landingPulse,
           pulse.opacity > 0.005,
           let pulseBox = TreeSheetsLayout.box(for: pulse.cellPath, in: layoutRoot) {
            pulseRect = pulseBox.frame
            pulseOpacity = pulse.opacity
        }

        let scene = CanvasRenderScene(
            sheet: displaySheet,
            layoutRoot: layoutRoot,
            options: configuration.viewOptions,
            viewportSize: viewportSize,
            contentsScale: contentsScale,
            camera: presentedCamera,
            extraSelections: effectiveExtras,
            hoveredPath: hoveredPath,
            hoveredSelection: hoveredSelection,
            hoverFoldIconRect: hoverFoldIconRect,
            hoverCheckRect: hoverCheckRect,
            hoverNoteRect: hoverNoteRect,
            formulaResults: cachedFormulaResults,
            inlineEdit: inlineEditRenderState(caretVisible: caretVisible),
            picturePreview: picturePreview,
            dragIndicator: dragIndicator ?? externalDragIndicator,
            canvasBackground: displaySheet.root.background,
            inverted: configuration.inverted,
            landingPulseRect: pulseRect,
            landingPulseOpacity: pulseOpacity
        )

        lastPresentedSceneForChaining = (document.id, document.doc.view, scene)
        if activeHierarchyTransition == nil {
            lastStableSceneSnapshot = (document.id, document.doc.view, scene)
        }
        return scene
    }

    // MARK: - 120Hz Hierarchy Transition Lifecycle

    private func visibleContentRectInViewport(for scene: CanvasRenderScene) -> CGRect {
        let vpRect = CGRect(origin: .zero, size: scene.viewportSize)
        let docRect = scene.camera.documentToScreen(scene.layoutRoot.frame)
        let clipped = docRect.intersection(vpRect)
        if !clipped.isNull && clipped.width >= 16.0 && clipped.height >= 16.0 {
            return clipped
        }
        return vpRect
    }

    /// Computes the normalized 2D sibling direction vector `(dx, dy)` between `fromView` and `toView`
    /// inside their deepest common ancestor grid (e.g. moving right -> `(+1, 0)`, down -> `(0, +1)`).
    /// Returns `.zero` when either path is empty, identical, or no common grid slot can be resolved.
    public func computeLateralDirection(from fromView: CellPath, to toView: CellPath) -> SIMD2<Float> {
        var commonLen = 0
        while commonLen < fromView.count && commonLen < toView.count && fromView[commonLen] == toView[commonLen] {
            commonLen += 1
        }
        guard commonLen < fromView.count, commonLen < toView.count else {
            return .zero
        }
        let commonAncestorPath = Array(fromView.prefix(commonLen))
        guard let commonGrid = document.doc.cell(at: commonAncestorPath)?.grid,
              commonGrid.cols > 0 else {
            return .zero
        }
        let oldIndex = fromView[commonLen]
        let newIndex = toView[commonLen]
        guard oldIndex >= 0, oldIndex < commonGrid.cells.count,
              newIndex >= 0, newIndex < commonGrid.cells.count,
              oldIndex != newIndex else {
            return .zero
        }
        let oldCol = oldIndex % commonGrid.cols
        let oldRow = oldIndex / commonGrid.cols
        let newCol = newIndex % commonGrid.cols
        let newRow = newIndex / commonGrid.cols
        let raw = SIMD2<Float>(Float(newCol - oldCol), Float(newRow - oldRow))
        let len = simd_length(raw)
        return len > 1e-4 ? (raw / len) : .zero
    }

    /// Starts a GPU-composited hierarchy transition using the active `HierarchyTransitionPlugin`.
    public func startHierarchyTransition(
        fromView: CellPath,
        outgoingScene: CanvasRenderScene,
        toView: CellPath,
        now: CFTimeInterval = CACurrentMediaTime()
    ) {
        guard fromView != toView else { return }
        // Clear stale snapshot immediately so post-transition `buildRenderScene` records the new view
        // cleanly instead of thinking `doc.view` changed a second time!
        lastStableSceneSnapshot = nil
        guard configuration.animationsEnabled else {
            activeHierarchyTransition = nil
            landingPulse = nil
            return
        }

        let plugin = HierarchyTransitionRegistry.shared.resolvedPlugin(
            for: configuration.hierarchyTransitionPluginID
        )
        let direction: HierarchyTransitionDirection
        let lateralDirection: SIMD2<Float>
        if toView.count > fromView.count && toView.starts(with: fromView) {
            direction = .zoomIn
            lateralDirection = .zero
        } else if fromView.count > toView.count && fromView.starts(with: toView) {
            direction = .zoomOut
            lateralDirection = .zero
        } else {
            direction = .lateral
            lateralDirection = computeLateralDirection(from: fromView, to: toView)
        }

        let incomingLayout = currentLayout()
        let incomingScenePreview = CanvasRenderScene(
            sheet: currentDisplaySheet(),
            layoutRoot: incomingLayout,
            options: configuration.viewOptions,
            viewportSize: viewportSize,
            contentsScale: contentsScale,
            camera: targetCamera,
            canvasBackground: document.doc.root.background,
            inverted: configuration.inverted
        )
        // Prime chaining snapshot immediately so back-to-back rapid steps before the next DisplayLink
        // frame still have a valid outgoing scene for `toView`.
        lastPresentedSceneForChaining = (document.id, toView, incomingScenePreview)

        let sourceRect: CGRect
        let targetRect: CGRect
        var landingPath: CellPath? = nil

        switch direction {
        case .zoomIn:
            if let heroBox = TreeSheetsLayout.box(for: toView, in: outgoingScene.layoutRoot) {
                sourceRect = outgoingScene.camera.documentToScreen(heroBox.frame)
            } else {
                sourceRect = visibleContentRectInViewport(for: outgoingScene)
            }
            targetRect = visibleContentRectInViewport(for: incomingScenePreview)

        case .zoomOut:
            sourceRect = visibleContentRectInViewport(for: outgoingScene)
            if let exitedBox = TreeSheetsLayout.box(for: fromView, in: incomingLayout) {
                targetRect = targetCamera.documentToScreen(exitedBox.frame)
                landingPath = fromView
            } else {
                targetRect = visibleContentRectInViewport(for: incomingScenePreview)
            }

        case .lateral:
            sourceRect = visibleContentRectInViewport(for: outgoingScene)
            targetRect = visibleContentRectInViewport(for: incomingScenePreview)
            if let onePath = document.onePath {
                landingPath = onePath
            }
        }

        let durationScale = HierarchyTransitionSpeedPreset.clampDurationScale(
            configuration.hierarchyTransitionDurationScale
        )
        let effectiveDuration = plugin.defaultDuration * durationScale

        guard effectiveDuration > 0.001 else {
            activeHierarchyTransition = nil
            if let lp = landingPath {
                landingPulse = LandingCellPulse(cellPath: lp, startTime: now, duration: 0.36, opacity: 1.0)
            } else {
                landingPulse = nil
            }
            return
        }

        stopCameraAnimationImmediately()
        let initialFrame = plugin.evaluate(
            progress: 0.0,
            direction: direction,
            sourceRect: sourceRect,
            targetRect: targetRect,
            viewportSize: viewportSize,
            lateralDirection: lateralDirection
        )
        activeHierarchyTransition = ActiveHierarchyTransition(
            token: UUID(),
            pluginID: plugin.id,
            direction: direction,
            lateralDirection: lateralDirection,
            fromView: fromView,
            toView: toView,
            outgoingScene: outgoingScene,
            sourceRect: sourceRect,
            targetRect: targetRect,
            startTime: now,
            duration: effectiveDuration,
            currentFrame: initialFrame
        )
        if let lp = landingPath {
            landingPulse = LandingCellPulse(
                cellPath: lp,
                startTime: now + effectiveDuration * 0.72,
                duration: 0.42,
                opacity: 0.0
            )
        } else {
            landingPulse = nil
        }
    }

    /// Picks a representative hero cell rectangle strictly inside `contentRect` for non-destructive
    /// live transition previews (preferring the currently selected cell, then a visible child cell,
    /// and falling back to a centered hero card inside `contentRect`).
    private func representativePreviewHeroRect(
        in scene: CanvasRenderScene,
        contentRect: CGRect
    ) -> CGRect {
        let vpRect = CGRect(origin: .zero, size: scene.viewportSize)

        func usableHeroRect(for docRect: CGRect) -> CGRect? {
            let screenRect = scene.camera.documentToScreen(docRect).intersection(vpRect)
            guard !screenRect.isNull,
                  screenRect.width >= 20.0,
                  screenRect.height >= 16.0 else {
                return nil
            }
            // Ensure the hero cell is visibly distinct from the full content frame so the preview motion reads clearly.
            if screenRect.width < contentRect.width * 0.85 || screenRect.height < contentRect.height * 0.85 {
                return screenRect
            }
            return nil
        }

        if let onePath = document.onePath,
           let box = TreeSheetsLayout.box(for: onePath, in: scene.layoutRoot),
           let rect = usableHeroRect(for: box.frame) {
            return rect
        }

        if let sel = document.doc.selection,
           let grid = document.doc.cell(at: sel.grid)?.grid {
            let clampedX = max(0, min(grid.cols - 1, sel.x))
            let clampedY = max(0, min(grid.rows - 1, sel.y))
            let selPath = sel.grid + [clampedY * grid.cols + clampedX]
            if let box = TreeSheetsLayout.box(for: selPath, in: scene.layoutRoot),
               let rect = usableHeroRect(for: box.frame) {
                return rect
            }
        }

        for child in scene.layoutRoot.children {
            if let rect = usableHeroRect(for: child.frame) {
                return rect
            }
        }

        let w = max(48.0, min(contentRect.width * 0.44, 240.0))
        let h = max(36.0, min(contentRect.height * 0.36, 150.0))
        return CGRect(
            x: contentRect.midX - w * 0.5,
            y: contentRect.midY - h * 0.5,
            width: w,
            height: h
        )
    }

    /// Replays a non-destructive 120Hz GPU transition preview right on the active canvas using
    /// the current scene and a representative hero cell rect, WITHOUT mutating `document.doc.view`,
    /// `document.doc.selection`, dirty state, or undo history.
    @discardableResult
    public func triggerTransitionPreview(
        pluginID: String,
        now: CFTimeInterval = CACurrentMediaTime()
    ) -> Bool {
        let trimmed = pluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              HierarchyTransitionRegistry.shared.contains(id: trimmed) else {
            return false
        }
        let plugin = HierarchyTransitionRegistry.shared.plugin(for: trimmed)
        let durationScale = HierarchyTransitionSpeedPreset.clampDurationScale(
            configuration.hierarchyTransitionDurationScale
        )
        let effectiveDuration = plugin.defaultDuration * durationScale
        guard effectiveDuration > 0.001 else {
            activeHierarchyTransition = nil
            landingPulse = nil
            return false
        }

        stopCameraAnimationImmediately()
        let currentScene = buildRenderScene(caretVisible: false)
        let targetRect = visibleContentRectInViewport(for: currentScene)
        let sourceRect = representativePreviewHeroRect(in: currentScene, contentRect: targetRect)
        let direction: HierarchyTransitionDirection = .zoomIn

        let initialFrame = plugin.evaluate(
            progress: 0.0,
            direction: direction,
            sourceRect: sourceRect,
            targetRect: targetRect,
            viewportSize: viewportSize,
            lateralDirection: .zero
        )
        activeHierarchyTransition = ActiveHierarchyTransition(
            token: UUID(),
            pluginID: plugin.id,
            direction: direction,
            lateralDirection: .zero,
            fromView: document.doc.view,
            toView: document.doc.view,
            outgoingScene: currentScene,
            sourceRect: sourceRect,
            targetRect: targetRect,
            startTime: now,
            duration: effectiveDuration,
            currentFrame: initialFrame
        )
        landingPulse = nil
        return true
    }

    public func cancelHierarchyTransition() {
        activeHierarchyTransition = nil
        landingPulse = nil
    }

    // MARK: - Camera Geometry, Centering, Fit-Scaling & Transitions

    private func cameraMetrics(for layoutRoot: LayoutBox) -> (
        zoom: Double,
        baseOriginX: Double,
        baseOriginY: Double,
        maxScrollX: Double,
        maxScrollY: Double
    ) {
        let docSize = TreeSheetsLayout.documentSize(for: layoutRoot)
        let docW = max(1.0, Double(docSize.width))
        let docH = max(1.0, Double(docSize.height))
        let vpW = max(1.0, Double(viewportSize.width))
        let vpH = max(1.0, Double(viewportSize.height))

        let opts = configuration.viewOptions
        let zoom: Double
        if opts.scaled {
            zoom = max(0.05, min(64.0, min(vpW / docW, vpH / docH)))
        } else {
            zoom = 1.0
        }

        let scaledW = docW * zoom
        let scaledH = docH * zoom
        let baseOriginX = opts.centered ? max(0.0, floor((vpW - scaledW) * 0.5)) : 0.0
        let baseOriginY = opts.centered ? max(0.0, floor((vpH - scaledH) * 0.5)) : 0.0
        let maxScrollX = max(0.0, ceil(scaledW) - vpW)
        let maxScrollY = max(0.0, ceil(scaledH) - vpH)
        return (zoom, baseOriginX, baseOriginY, maxScrollX, maxScrollY)
    }

    private func recomputeTargetCamera(clampScroll: Bool = true, animateFrom: CanvasCamera? = nil) {
        let layoutRoot = currentLayout()
        let metrics = cameraMetrics(for: layoutRoot)
        if clampScroll {
            scrollX = min(metrics.maxScrollX, max(0.0, scrollX))
            scrollY = min(metrics.maxScrollY, max(0.0, scrollY))
        }
        let nextTarget = CanvasCamera(
            panX: metrics.baseOriginX - scrollX + overscrollX,
            panY: metrics.baseOriginY - scrollY + overscrollY,
            zoom: metrics.zoom
        )
        targetCamera = nextTarget
        persistCurrentViewportState()

        if let startCam = animateFrom, !Self.camerasNearlyEqual(startCam, nextTarget) {
            beginCameraTransition(from: startCam, to: nextTarget)
        } else if cameraTransition == nil {
            lastTransitionCamera = nil
        } else {
            cameraTransition?.to = nextTarget
        }
    }

    private static func camerasNearlyEqual(_ a: CanvasCamera, _ b: CanvasCamera) -> Bool {
        abs(a.panX - b.panX) < 0.25 && abs(a.panY - b.panY) < 0.25 && abs(a.zoom - b.zoom) < 1e-4
    }

    private func beginCameraTransition(
        from start: CanvasCamera,
        to end: CanvasCamera,
        now: CFTimeInterval = CACurrentMediaTime()
    ) {
        if Self.camerasNearlyEqual(start, end) {
            cameraTransition = nil
            lastTransitionCamera = nil
            return
        }
        cameraTransition = CameraTransition(
            from: start,
            to: end,
            startTime: now,
            duration: Self.zoomAnimationDuration
        )
        lastTransitionCamera = start
    }

    public func stopCameraAnimationImmediately() {
        cameraTransition = nil
        lastTransitionCamera = nil
    }

    /// Synchronizes layout & camera metrics (`zoom`, centering, scroll clamping) for synchronous
    /// queries such as Lobster `ScreenRect()` (`upstream/src/treesheets_impl.h:666-678`) without
    /// discarding active scroll/pan offsets or triggering animated camera transitions.
    public func refreshViewportForScriptQuery(viewOptions: ViewOptions) {
        let nextKey = ViewportStateKey(documentID: document.id, viewPath: document.doc.view)
        if configuration.viewOptions != viewOptions {
            let hoverShadowDisabled = lastObservedHoverShadow && !viewOptions.hoverShadow
            if hoverShadowDisabled {
                _ = clearHover()
            }
            configuration.viewOptions = viewOptions
            lastObservedCentered = viewOptions.centered
            lastObservedScaled = viewOptions.scaled
            lastObservedHoverShadow = viewOptions.hoverShadow
        }
        if nextKey != currentViewportKey {
            persistViewportState(for: currentViewportKey)
            currentViewportKey = nextKey
            stopCameraAnimationImmediately()
            restoreViewportState(for: nextKey)
        } else {
            stopCameraAnimationImmediately()
            recomputeTargetCamera(clampScroll: true)
        }
    }

    private func persistCurrentViewportState() {
        let key = ViewportStateKey(documentID: document.id, viewPath: document.doc.view)
        currentViewportKey = key
        persistViewportState(for: key)
    }

    private func persistViewportState(for key: ViewportStateKey) {
        let isNew = (savedViewports[key] == nil)
        savedViewports[key] = SavedViewportState(
            scrollX: scrollX,
            scrollY: scrollY,
            overscrollX: overscrollX,
            overscrollY: overscrollY
        )
        if isNew {
            savedViewportOrder.append(key)
        } else if let idx = savedViewportOrder.firstIndex(of: key), idx != savedViewportOrder.count - 1 {
            savedViewportOrder.remove(at: idx)
            savedViewportOrder.append(key)
        }
        while savedViewports.count > Self.maxSavedViewportCount, !savedViewportOrder.isEmpty {
            let evictedKey = savedViewportOrder.removeFirst()
            if evictedKey != key {
                savedViewports.removeValue(forKey: evictedKey)
            }
        }
    }

    private func restoreViewportState(for key: ViewportStateKey) {
        if let saved = savedViewports[key] {
            scrollX = saved.scrollX
            scrollY = saved.scrollY
            overscrollX = saved.overscrollX
            overscrollY = saved.overscrollY
            if let idx = savedViewportOrder.firstIndex(of: key), idx != savedViewportOrder.count - 1 {
                savedViewportOrder.remove(at: idx)
                savedViewportOrder.append(key)
            }
        } else {
            scrollX = 0.0
            scrollY = 0.0
            overscrollX = 0.0
            overscrollY = 0.0
        }
        recomputeTargetCamera(clampScroll: true)
    }

    private static func scrollAxis(
        position: Double,
        offset: Double,
        delta: Double,
        limit: Double
    ) -> (position: Double, offset: Double) {
        let clamp: (Double, Double, Double) -> Double = { v, lo, hi in min(hi, max(lo, v)) }
        let desired = position - offset + delta
        let overflow = clamp(desired, 0.0, limit) - desired
        let nextOffset = clamp(overflow, min(0.0, offset), max(0.0, offset))
        let nextPos = clamp(desired + nextOffset, 0.0, limit)
        return (nextPos, nextOffset)
    }

    /// Scrolls the viewport in document-scroll direction (`dx > 0` scrolls right, `dy > 0` scrolls down),
    /// consuming any pointer-anchored overscroll offset first (`viewport.ts` parity).
    public func scrollBy(dx: Double, dy: Double, animated: Bool = false) {
        guard dx != 0.0 || dy != 0.0 else { return }
        let previousPresented = presentedCamera
        let layoutRoot = currentLayout()
        let metrics = cameraMetrics(for: layoutRoot)

        if overscrollX == 0.0 && overscrollY == 0.0 {
            scrollX = min(metrics.maxScrollX, max(0.0, scrollX + dx))
            scrollY = min(metrics.maxScrollY, max(0.0, scrollY + dy))
        } else {
            let (nx, ox) = Self.scrollAxis(position: scrollX, offset: overscrollX, delta: dx, limit: metrics.maxScrollX)
            let (ny, oy) = Self.scrollAxis(position: scrollY, offset: overscrollY, delta: dy, limit: metrics.maxScrollY)
            scrollX = nx
            overscrollX = ox
            scrollY = ny
            overscrollY = oy
        }

        if !animated {
            stopCameraAnimationImmediately()
        }
        recomputeTargetCamera(clampScroll: true, animateFrom: animated ? previousPresented : nil)
    }

    /// Pans the camera directly by screen-space translation (`screenDeltaX > 0` shifts sheet right).
    public func panBy(screenDeltaX: Double, screenDeltaY: Double) {
        scrollBy(dx: -screenDeltaX, dy: -screenDeltaY, animated: false)
    }

    /// Smoothly pans the camera whenever keyboard navigation moves `doc.selection` (or active inline caret)
    /// outside the visible viewport (`Canvas.tsx` `revealSelection` parity).
    public func revealSelection(animated: Bool = true) {
        guard !isResizingPhoto else { return }
        let layoutRoot = currentLayout()
        recomputeTargetCamera(clampScroll: true)

        let vpW = max(1.0, Double(viewportSize.width))
        let vpH = max(1.0, Double(viewportSize.height))
        let z = targetCamera.zoom

        // If inline editing, prioritize revealing the active caret beam inside the edited cell.
        let docRectToReveal: CGRect?
        if let edit = inlineEditRenderState(caretVisible: true),
           let editBox = TreeSheetsLayout.box(for: edit.cellPath, in: layoutRoot) {
            let focusScalar = (document.editing?.caret.backward == true) ? edit.scalarStart : edit.scalarEnd
            let caret = TreeSheetsLayout.caretRect(
                in: editBox,
                scalarIndex: focusScalar,
                options: configuration.viewOptions
            )
            docRectToReveal = caret.insetBy(dx: -8.0, dy: -6.0)
        } else if let sel = document.doc.selection,
                  let fullRect = TreeSheetsLayout.selectionRect(for: sel, in: layoutRoot, sheet: document.doc) {
            var hRect = fullRect
            var vRect = fullRect
            if sel.w > 0 && sel.h > 0 && (Double(fullRect.width) * z > vpW || Double(fullRect.height) * z > vpH) {
                let cornerSel = GridSelection(
                    grid: sel.grid,
                    x: document.selectionDirection.0 > 0 ? (sel.x + sel.w - 1) : sel.x,
                    y: document.selectionDirection.1 > 0 ? (sel.y + sel.h - 1) : sel.y,
                    w: 1,
                    h: 1
                )
                if let cornerRect = TreeSheetsLayout.selectionRect(for: cornerSel, in: layoutRoot, sheet: document.doc) {
                    if Double(fullRect.width) * z > vpW { hRect = cornerRect }
                    if Double(fullRect.height) * z > vpH { vRect = cornerRect }
                }
            }
            docRectToReveal = CGRect(
                x: hRect.minX,
                y: vRect.minY,
                width: max(2.0, hRect.width),
                height: max(2.0, vRect.height)
            ).insetBy(dx: -6.0, dy: -6.0)
        } else {
            docRectToReveal = nil
        }

        guard let targetDocRect = docRectToReveal else {
            lastObservedSelection = document.doc.selection
            lastReconciledSelection = document.doc.selection
            return
        }

        let screenRect = targetCamera.documentToScreen(targetDocRect)
        let revealAxis: (Double, Double, Double) -> Double = { pos, size, viewport in
            if size > viewport || pos < 0.0 {
                return pos
            }
            return max(0.0, pos + size - viewport)
        }

        let dx = revealAxis(Double(screenRect.minX), Double(screenRect.width), vpW)
        let dy = revealAxis(Double(screenRect.minY), Double(screenRect.height), vpH)
        lastObservedSelection = document.doc.selection
        lastReconciledSelection = document.doc.selection

        if abs(dx) > 0.5 || abs(dy) > 0.5 {
            scrollBy(dx: dx, dy: dy, animated: animated)
        }
    }

    // MARK: - Pointer-Anchored Hierarchy Zoom & Smooth 130ms Transition

    @discardableResult
    public func zoomSteps(at viewPoint: CGPoint, steps: Int, animated: Bool = true) -> Bool {
        guard steps != 0, !isResizingPhoto else { return false }
        if imeState != nil {
            cancelMarkedText()
        }
        document.finish()

        let dir = steps > 0 ? 1 : -1
        let initialView = document.doc.view
        let initialOutgoingScene = buildRenderScene(caretVisible: false)
        var anyZoomed = false
        var lastStepAnchored = false

        for _ in 0..<abs(steps) {
            let oldLayout = currentLayout()
            recomputeTargetCamera(clampScroll: true)
            // Use `targetCamera` so each notch in a multi-step zoom hits the newly laid-out sheet at the exact cursor coordinates (`Canvas.tsx:567`).
            let docPoint = targetCamera.screenToDocument(viewPoint)
            let oldView = document.doc.view
            persistViewportState(for: ViewportStateKey(documentID: document.id, viewPath: oldView))

            var anchorFraction: (path: CellPath, fx: Double, fy: Double)? = nil
            if configuration.hoverZoom {
                let pos: GridSelection?
                if let hitBox = TreeSheetsLayout.hitTestCell(in: oldLayout, at: docPoint),
                   hitBox.path != oldLayout.path,
                   (TreeSheetsLayout.pictureFrame(in: hitBox)?.contains(docPoint) == true
                    || hitFoldBadge(in: hitBox, at: docPoint)
                    || hitCheckbox(in: hitBox, at: docPoint)
                    || hitNoteTriangle(in: hitBox, isRoot: false, at: docPoint)) {
                    pos = document.doc.selectionFor(path: hitBox.path)
                } else {
                    pos = TreeSheetsLayout.hitTestSelection(
                        in: oldLayout,
                        sheet: document.doc,
                        at: docPoint,
                        thinEnabled: configuration.viewOptions.thin
                    )
                }

                if let pos {
                    let key: CellPath
                    if let deepestCell = TreeSheetsLayout.hitTestCell(in: oldLayout, at: docPoint),
                       deepestCell.path != oldLayout.path {
                        key = deepestCell.path
                    } else if pos.w > 0 && pos.h > 0, let g = document.doc.cell(at: pos.grid)?.grid {
                        key = pos.grid + [pos.y * g.cols + pos.x]
                    } else {
                        key = pos.grid
                    }
                    if let anchorBox = TreeSheetsLayout.box(for: key, in: oldLayout) {
                        let fx = anchorBox.w > 0.0 ? (Double(docPoint.x) - anchorBox.x) / anchorBox.w : 0.0
                        let fy = anchorBox.h > 0.0 ? (Double(docPoint.y) - anchorBox.y) / anchorBox.h : 0.0
                        anchorFraction = (key, fx, fy)
                    }
                    if document.doc.selection != pos {
                        document.choose(pos)
                        lastObservedSelection = document.doc.selection
                        lastReconciledSelection = document.doc.selection
                    }
                }
            }

            guard document.zoom(dir) else {
                break
            }
            anyZoomed = true

            lastReconciledSelection = document.doc.selection
            let newLayout = currentLayout()
            let metrics = cameraMetrics(for: newLayout)
            currentViewportKey = ViewportStateKey(documentID: document.id, viewPath: document.doc.view)
            lastObservedViewPath = document.doc.view
            lastObservedSelection = document.doc.selection

            if configuration.hoverZoom {
                var resolvedAnchorDocPoint: CGPoint? = nil
                if let af = anchorFraction,
                   let newBox = TreeSheetsLayout.box(for: af.path, in: newLayout) {
                    resolvedAnchorDocPoint = CGPoint(
                        x: newBox.x + af.fx * newBox.w,
                        y: newBox.y + af.fy * newBox.h
                    )
                } else if dir < 0, !oldView.isEmpty,
                          let oldViewBox = TreeSheetsLayout.box(for: oldView, in: newLayout) {
                    resolvedAnchorDocPoint = CGPoint(x: oldViewBox.frame.midX, y: oldViewBox.frame.midY)
                }

                if let anchorDoc = resolvedAnchorDocPoint {
                    let desiredPanX = Double(viewPoint.x) - Double(anchorDoc.x) * metrics.zoom
                    let desiredPanY = Double(viewPoint.y) - Double(anchorDoc.y) * metrics.zoom
                    let desiredScrollX = metrics.baseOriginX - desiredPanX
                    let desiredScrollY = metrics.baseOriginY - desiredPanY
                    scrollX = min(metrics.maxScrollX, max(0.0, desiredScrollX))
                    scrollY = min(metrics.maxScrollY, max(0.0, desiredScrollY))
                    overscrollX = scrollX - desiredScrollX
                    overscrollY = scrollY - desiredScrollY
                    lastStepAnchored = true
                } else {
                    overscrollX = 0.0
                    overscrollY = 0.0
                    lastStepAnchored = false
                }
            } else {
                overscrollX = 0.0
                overscrollY = 0.0
                lastStepAnchored = false
            }

            recomputeTargetCamera(clampScroll: true)
        }

        guard anyZoomed else { return false }

        if !lastStepAnchored {
            revealSelection(animated: false)
        }

        let resolvedPlugin = HierarchyTransitionRegistry.shared.resolvedPlugin(
            for: configuration.hierarchyTransitionPluginID
        )
        let scaledDuration = resolvedPlugin.defaultDuration * HierarchyTransitionSpeedPreset.clampDurationScale(
            configuration.hierarchyTransitionDurationScale
        )
        if animated && configuration.animationsEnabled && scaledDuration > 0.001 {
            startHierarchyTransition(
                fromView: initialView,
                outgoingScene: initialOutgoingScene,
                toView: document.doc.view
            )
        } else if animated && configuration.animationsEnabled && configuration.hierarchyTransitionPluginID != InstantTransitionPlugin.pluginID {
            let scaleFactor = dir > 0 ? 0.78 : 1.28
            let startZoom = max(0.05, min(64.0, targetCamera.zoom * scaleFactor))
            let ratio = startZoom / max(1e-6, targetCamera.zoom)
            let cx = Double(viewPoint.x)
            let cy = Double(viewPoint.y)
            let startCam = CanvasCamera(
                panX: cx - (cx - targetCamera.panX) * ratio,
                panY: cy - (cy - targetCamera.panY) * ratio,
                zoom: startZoom
            )
            beginCameraTransition(from: startCam, to: targetCamera)
        } else {
            stopCameraAnimationImmediately()
            activeHierarchyTransition = nil
        }

        return true
    }

    // MARK: - Trackpad Pinch & Scroll Wheel Gestures

    @discardableResult
    public func handleMagnify(
        magnification: Double,
        at viewPoint: CGPoint,
        phase: NSEvent.Phase,
        animated: Bool = true
    ) -> Bool {
        lastWheelStatusMessage = nil
        guard !isResizingPhoto else { return false }
        if phase.contains(.began) {
            pinchTicks = 0.0
        }
        defer {
            if phase.contains(.ended) || phase.contains(.cancelled) {
                pinchTicks = 0.0
            }
        }
        guard magnification.isFinite else { return false }
        let ratio = max(0.05, 1.0 + magnification)
        let logRatio = log(ratio)
        pinchTicks += logRatio / Self.logZoomStep
        let eps = pinchTicks >= 0 ? 1e-9 : -1e-9
        let steps = Int((pinchTicks + eps).rounded(.towardZero))
        guard steps != 0 else { return false }
        pinchTicks -= Double(steps)
        let didZoom = zoomSteps(at: viewPoint, steps: steps, animated: animated)
        lastWheelStatusMessage = steps > 0 ? "Zoomed in." : "Zoomed out."
        return didZoom
    }

    public func handleScrollWheel(
        deltaX: Double,
        deltaY: Double,
        hasPreciseDeltas: Bool,
        modifiers: NSEvent.ModifierFlags,
        at viewPoint: CGPoint,
        deltaMode: Int? = nil,
        animated: Bool = true
    ) -> CanvasWheelOutcome {
        lastWheelStatusMessage = nil
        guard !isResizingPhoto else { return .none }
        let cmd = modifiers.contains(.command) || modifiers.contains(.control)
        let opt = modifiers.contains(.option)
        let shift = modifiers.contains(.shift)
        // macOS HID swaps vertical mouse-wheel deltas into horizontal deltaX when Shift is held.
        let effectiveActionDeltaY = (shift && deltaY == 0.0) ? deltaX : deltaY
        let resolvedMode = deltaMode ?? (hasPreciseDeltas ? 0 : 1)

        // Plain two-finger trackpad scroll / wheel pan when modifiers match pan mode (`canvas-gestures.ts:68-78`)
        if effectiveActionDeltaY == 0.0 || (!opt && !shift && cmd == configuration.zoomWheel) {
            let factorX: Double
            let factorY: Double
            switch resolvedMode {
            case 1:
                factorX = 16.0
                factorY = 16.0
            case 2:
                factorX = max(1.0, Double(viewportSize.width))
                factorY = max(1.0, Double(viewportSize.height))
            default:
                factorX = 1.0
                factorY = 1.0
            }
            let panDX = deltaX * factorX
            let panDY = deltaY * factorY
            guard panDX != 0.0 || panDY != 0.0 else { return .none }
            panBy(screenDeltaX: panDX, screenDeltaY: panDY)
            updateHover(at: viewPoint)
            return .panned
        }

        let unit: Double
        switch resolvedMode {
        case 1:
            unit = 3.0
        case 2:
            unit = 1.0
        default:
            unit = (effectiveActionDeltaY != 0.0 && effectiveActionDeltaY.truncatingRemainder(dividingBy: 120.0) == 0.0) ? 120.0 : 100.0
        }
        wheelTicks += effectiveActionDeltaY / unit
        let eps = wheelTicks >= 0 ? 1e-9 : -1e-9
        let steps = Int((wheelTicks + eps).rounded(.towardZero))
        guard steps != 0 else { return .none }
        wheelTicks -= Double(steps)

        if cmd && opt && shift {
            let nextBaseSize = max(10.0, min(20.0, configuration.viewOptions.baseSize + Double(steps)))
            configuration.viewOptions.baseSize = nextBaseSize
            recomputeTargetCamera(clampScroll: true)
            return .adjustedFontSize(steps)
        }
        if opt {
            guard let s = document.doc.selection else {
                lastWheelStatusMessage = "This operation requires a selection."
                return .none
            }
            // `upstream/src/document.h:1381-1399`: vertical thin selection (`xs == 0`) emits `"nothing to resize"` with zero mutation/undo.
            guard s.w > 0 else {
                lastWheelStatusMessage = "nothing to resize"
                return .none
            }
            document.resize(.width, steps: steps, recursive: !cmd, wheel: true)
            lastWheelStatusMessage = steps > 0 ? "Column width increased." : "Column width decreased."
            recomputeTargetCamera(clampScroll: true)
            return .resizedWidth
        }
        if shift {
            guard document.doc.selection != nil else {
                lastWheelStatusMessage = "This operation requires a selection."
                return .none
            }
            document.resize(.text, steps: steps, recursive: !cmd, wheel: true)
            lastWheelStatusMessage = steps > 0 ? "Text size increased." : "Text size decreased."
            recomputeTargetCamera(clampScroll: true)
            return .resizedText
        }
        let didZoom = zoomSteps(at: viewPoint, steps: steps, animated: animated)
        lastWheelStatusMessage = steps > 0 ? "Zoomed in." : "Zoomed out."
        return didZoom ? .zoomed : .none
    }

    /// Convenience adapter for DOM/Web-convention wheel deltas (`deltaY < 0` zooms in, `deltaX > 0` scrolls right, `canvas-gestures.ts` parity).
    public func handleDOMWheel(
        deltaX: Double = 0.0,
        deltaY: Double,
        deltaMode: Int = 0,
        modifiers: NSEvent.ModifierFlags = [],
        at viewPoint: CGPoint,
        animated: Bool = false
    ) -> CanvasWheelOutcome {
        let effectiveDeltaX = (modifiers.contains(.shift) && deltaY != 0.0 && deltaX == 0.0) ? 0.0 : -deltaX
        return handleScrollWheel(
            deltaX: effectiveDeltaX,
            deltaY: -deltaY,
            hasPreciseDeltas: deltaMode == 0,
            modifiers: modifiers,
            at: viewPoint,
            deltaMode: deltaMode,
            animated: animated
        )
    }

    public func handleModifierFlagsChanged(_ flags: NSEvent.ModifierFlags) -> Bool {
        if !flags.contains(.option) && !flags.contains(.shift) {
            if document.endResize() {
                revealSelection(animated: true)
                return true
            }
        }
        return false
    }

    // MARK: - Animation & Edge Auto-Scroll DisplayLink Tick

    /// Advances smooth camera transitions and edge auto-scrolling at `timestamp`.
    /// Returns `true` when visual state changed and a Metal frame should be rendered.
    @discardableResult
    public func tickAnimation(at timestamp: CFTimeInterval) -> Bool {
        var didChange = false

        if let trans = cameraTransition {
            let elapsed = max(0.0, timestamp - trans.startTime)
            let u = min(1.0, elapsed / max(0.001, trans.duration))
            if u >= 1.0 {
                cameraTransition = nil
                lastTransitionCamera = nil
                didChange = true
            } else {
                // Fast critically-damped ease-out curve with immediate frame-1 responsiveness and zero overshoot
                let t = 1.0 - pow(1.0 - u, 3.5)
                let panX = trans.from.panX + (trans.to.panX - trans.from.panX) * t
                let panY = trans.from.panY + (trans.to.panY - trans.from.panY) * t
                let zoom = trans.from.zoom + (trans.to.zoom - trans.from.zoom) * t
                lastTransitionCamera = CanvasCamera(panX: panX, panY: panY, zoom: zoom)
                didChange = true
            }
        }

        if var hTrans = activeHierarchyTransition {
            let elapsed = max(0.0, timestamp - hTrans.startTime)
            let u = min(1.0, elapsed / max(0.001, hTrans.duration))
            if u >= 1.0 {
                activeHierarchyTransition = nil
                didChange = true
            } else {
                let plugin = HierarchyTransitionRegistry.shared.plugin(for: hTrans.pluginID)
                hTrans.currentFrame = plugin.evaluate(
                    progress: u,
                    direction: hTrans.direction,
                    sourceRect: hTrans.sourceRect,
                    targetRect: hTrans.targetRect,
                    viewportSize: viewportSize,
                    lateralDirection: hTrans.lateralDirection
                )
                activeHierarchyTransition = hTrans
                didChange = true
            }
        }

        if var pulse = landingPulse {
            let elapsed = timestamp - pulse.startTime
            if elapsed >= pulse.duration {
                landingPulse = nil
                didChange = true
            } else if elapsed >= 0.0 {
                let u = elapsed / max(0.001, pulse.duration)
                // Smooth rise + gentle exponential settle so the exited cell unmistakably catches your eye.
                let env = sin(min(1.0, u / 0.28) * Double.pi * 0.5) * pow(1.0 - u, 1.8)
                pulse.opacity = Float(max(0.0, min(1.0, env)))
                landingPulse = pulse
                didChange = true
            } else {
                pulse.opacity = 0.0
                landingPulse = pulse
            }
        }

        if let edgePt = edgeAutoScrollPoint {
            let dt: Double
            if lastEdgeScrollTimestamp > 0 {
                dt = min(0.05, max(0.004, timestamp - lastEdgeScrollTimestamp))
            } else {
                dt = 1.0 / 60.0
            }
            lastEdgeScrollTimestamp = timestamp
            if performEdgeAutoScrollStep(cursorViewPoint: edgePt, dt: dt) {
                didChange = true
            }
        }

        return didChange
    }

    // MARK: - IME Composition Operations

    public func setMarkedText(
        _ rawString: String,
        selectedRange: NSRange,
        replacementRange: NSRange
    ) {
        let cleaned = cleanTreeSheetsText(rawString)

        if document.editing == nil {
            guard document.doc.selection != nil else { return }
            if cleaned.isEmpty { return }
            document.begin(.all)
        }

        guard let editPath = document.onePath,
              let editState = document.editing,
              let baseText = document.one?.text else {
            imeState = nil
            return
        }

        let baseCount = baseText.utf16.count
        let baseRange: NSRange

        if let prior = imeState, prior.cellPath == editPath {
            if replacementRange.location != NSNotFound {
                baseRange = Self.mapRangeToBase(replacementRange, priorIME: prior, baseUTF16Count: baseCount)
            } else {
                baseRange = prior.baseReplacementRange
            }
        } else if replacementRange.location != NSNotFound {
            let loc = max(0, min(baseCount, replacementRange.location))
            let len = max(0, min(baseCount - loc, replacementRange.length))
            baseRange = NSRange(location: loc, length: len)
        } else {
            let loc = max(0, min(baseCount, editState.caret.start))
            let end = max(loc, min(baseCount, editState.caret.end))
            baseRange = NSRange(location: loc, length: end - loc)
        }

        if cleaned.isEmpty {
            imeState = nil
            return
        }

        let markedCount = cleaned.utf16.count
        let selLoc: Int
        let selLen: Int
        if selectedRange.location == NSNotFound {
            selLoc = markedCount
            selLen = 0
        } else {
            selLoc = max(0, min(markedCount, selectedRange.location))
            selLen = max(0, min(markedCount - selLoc, selectedRange.length))
        }

        imeState = IMECompositionState(
            cellPath: editPath,
            baseReplacementRange: baseRange,
            markedText: cleaned,
            markedSelectedRange: NSRange(location: selLoc, length: selLen)
        )
    }

    /// Commits any pending marked text as normal text (`NSTextInputClient.unmarkText` contract).
    @discardableResult
    public func unmarkText() -> Bool {
        guard let prior = imeState else { return false }
        return commitInsertedText(prior.markedText, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    /// Discards active marked text WITHOUT mutating `document` (used on Escape during composition).
    public func cancelMarkedText() {
        imeState = nil
    }

    /// Commits inserted text from `NSTextInputClient.insertText(_:replacementRange:)`.
    @discardableResult
    public func commitInsertedText(_ rawString: String, replacementRange: NSRange) -> Bool {
        let cleaned = cleanTreeSheetsText(rawString)
        let prior = imeState
        imeState = nil

        if document.editing == nil {
            guard document.doc.selection != nil else { return false }
            document.begin(.all, insert: cleaned)
            recomputeTargetCamera(clampScroll: true)
            revealSelection(animated: true)
            return true
        }

        guard let editPath = document.onePath,
              let baseText = document.one?.text else {
            return false
        }

        let baseCount = baseText.utf16.count
        let targetBaseRange: NSRange
        if replacementRange.location != NSNotFound {
            if let prior, prior.cellPath == editPath {
                targetBaseRange = Self.mapRangeToBase(replacementRange, priorIME: prior, baseUTF16Count: baseCount)
            } else {
                let loc = max(0, min(baseCount, replacementRange.location))
                let len = max(0, min(baseCount - loc, replacementRange.length))
                targetBaseRange = NSRange(location: loc, length: len)
            }
        } else if let prior, prior.cellPath == editPath {
            targetBaseRange = prior.baseReplacementRange
        } else if let caret = document.editing?.caret {
            let loc = max(0, min(baseCount, caret.start))
            let end = max(loc, min(baseCount, caret.end))
            targetBaseRange = NSRange(location: loc, length: end - loc)
        } else {
            targetBaseRange = NSRange(location: baseCount, length: 0)
        }

        document.editing?.caret = Caret(
            start: targetBaseRange.location,
            end: targetBaseRange.location + targetBaseRange.length,
            backward: false
        )
        document.typeText(cleaned)
        recomputeTargetCamera(clampScroll: true)
        revealSelection(animated: true)
        return true
    }

    private static func mapRangeToBase(
        _ range: NSRange,
        priorIME: IMECompositionState,
        baseUTF16Count: Int
    ) -> NSRange {
        let mStart = priorIME.baseReplacementRange.location
        let mEndInComposed = mStart + priorIME.markedText.utf16.count
        let baseRepEnd = priorIME.baseReplacementRange.location + priorIME.baseReplacementRange.length

        let rStart = max(0, range.location)
        let rEnd = max(rStart, range.location + max(0, range.length))

        let mappedStart: Int
        if rStart <= mStart {
            mappedStart = rStart
        } else if rStart >= mEndInComposed {
            mappedStart = rStart - priorIME.markedText.utf16.count + priorIME.baseReplacementRange.length
        } else {
            mappedStart = mStart
        }

        let mappedEnd: Int
        if rEnd < mStart {
            mappedEnd = rEnd
        } else if rEnd >= mEndInComposed {
            mappedEnd = rEnd - priorIME.markedText.utf16.count + priorIME.baseReplacementRange.length
        } else if rEnd > mStart {
            mappedEnd = baseRepEnd
        } else {
            mappedEnd = mStart
        }

        let clampedStart = max(0, min(baseUTF16Count, mappedStart))
        let clampedEnd = max(clampedStart, min(baseUTF16Count, mappedEnd))
        return NSRange(location: clampedStart, length: clampedEnd - clampedStart)
    }

    // MARK: - Hover & Cursor Resolution

    public func clearHover() -> Bool {
        let hadAny = (hoveredPath != nil)
            || (hoveredSelection != nil)
            || (hoverFoldIconRect != nil)
            || (hoverCheckRect != nil)
            || (hoverNoteRect != nil)
        guard hadAny else { return false }
        hoveredPath = nil
        hoveredSelection = nil
        hoverFoldIconRect = nil
        hoverCheckRect = nil
        hoverNoteRect = nil
        return true
    }

    @discardableResult
    public func updateHover(at viewPoint: CGPoint) -> Bool {
        let layoutRoot = currentLayout()
        let docPoint = presentedCamera.screenToDocument(viewPoint)
        let hitBox = TreeSheetsLayout.hitTestCell(in: layoutRoot, at: docPoint)
        let nextHoverPath: CellPath?
        if let hitBox, hitBox.path != layoutRoot.path {
            nextHoverPath = hitBox.path
        } else {
            nextHoverPath = nil
        }

        // `upstream/src/document.h:515-525, 1741-1752`: track both cell & thin-border hover selections and interactive badge rects.
        let nextHoverSel: GridSelection?
        if let hitBox,
           hitBox.path != layoutRoot.path,
           TreeSheetsLayout.pictureFrame(in: hitBox)?.contains(docPoint) == true {
            nextHoverSel = document.doc.selectionFor(path: hitBox.path)
        } else {
            nextHoverSel = TreeSheetsLayout.hitTestSelection(
                in: layoutRoot,
                sheet: document.doc,
                at: docPoint,
                thinEnabled: configuration.viewOptions.thin
            )
        }

        var nextFoldRect: CGRect? = nil
        var nextCheckRect: CGRect? = nil
        var nextNoteRect: CGRect? = nil
        if let hitBox, hitBox.path != layoutRoot.path {
            if hitFoldBadge(in: hitBox, at: docPoint) {
                nextFoldRect = TreeSheetsLayout.imageOrBadgeFrame(in: hitBox)
            } else if hitCheckbox(in: hitBox, at: docPoint) {
                nextCheckRect = checkboxCircleRect(in: hitBox)
            } else if hitNoteTriangle(in: hitBox, isRoot: false, at: docPoint) {
                nextNoteRect = CGRect(x: hitBox.x + hitBox.w - 6.0, y: hitBox.y - 1.0, width: 7.0, height: 7.0)
            }
        }

        let changed = (nextHoverPath != hoveredPath)
            || (nextHoverSel != hoveredSelection)
            || (nextFoldRect != hoverFoldIconRect)
            || (nextCheckRect != hoverCheckRect)
            || (nextNoteRect != hoverNoteRect)
        guard changed else { return false }
        hoveredPath = nextHoverPath
        hoveredSelection = nextHoverSel
        hoverFoldIconRect = nextFoldRect
        hoverCheckRect = nextCheckRect
        hoverNoteRect = nextNoteRect
        return true
    }

    /// Returns the hovered cell's note text for native AppKit tooltip display (`upstream/src/document.h:559-567`).
    public func tooltip(at viewPoint: CGPoint) -> String? {
        let layoutRoot = currentLayout()
        let docPoint = presentedCamera.screenToDocument(viewPoint)
        guard let hitBox = TreeSheetsLayout.hitTestCell(in: layoutRoot, at: docPoint),
              hitBox.path != layoutRoot.path,
              !hitBox.tiny,
              !hitBox.cell.note.isEmpty else {
            return nil
        }
        return hitBox.cell.note
    }

    public func cursor(
        at viewPoint: CGPoint,
        modifiers: NSEvent.ModifierFlags = NSEvent.modifierFlags,
        isSpacePressed: Bool
    ) -> NSCursor {
        if case .panning = activeDrag {
            return .closedHand
        }
        if isSpacePressed && document.editing == nil {
            return .openHand
        }
        if case .photoResize(let session) = activeDrag {
            return Self.cursor(for: session.handle)
        }
        if case .columnDivider = activeDrag {
            return .resizeLeftRight
        }

        let layoutRoot = currentLayout()
        let cam = presentedCamera
        let docPoint = cam.screenToDocument(viewPoint)

        if let (_, _, handle) = hitActivePictureHandle(in: layoutRoot, at: docPoint) {
            return Self.cursor(for: handle)
        }
        if hitSelectionKnob(in: layoutRoot, at: docPoint) {
            return .crosshair
        }
        if let div = TreeSheetsLayout.hitTestColumnDivider(
            in: layoutRoot,
            sheet: document.doc,
            at: docPoint,
            tolerance: max(2.5, 3.0 / cam.zoom)
        ),
           let divGrid = document.doc.cell(at: div.gridPath)?.grid,
           divGrid.cols >= 2,
           div.col + 1 < divGrid.cols {
            return .resizeLeftRight
        }
        if let hitBox = TreeSheetsLayout.hitTestCell(in: layoutRoot, at: docPoint),
           hitBox.path != layoutRoot.path {
            let cmdHeld = modifiers.contains(.command) || modifiers.contains(.control)
            // `upstream/src/document.h:501-505` & `tscanvas.h:268, 283`: hand cursor over hyperlink only when Cmd/Ctrl is held.
            if hitFoldBadge(in: hitBox, at: docPoint)
                || hitCheckbox(in: hitBox, at: docPoint)
                || hitNoteTriangle(in: hitBox, isRoot: false, at: docPoint)
                || (cmdHeld && TreeSheetsLayout.hitTestLink(in: hitBox, at: docPoint, options: configuration.viewOptions) != nil) {
                return .pointingHand
            }
            if document.editing != nil, document.onePath == hitBox.path {
                return .iBeam
            }
        }
        return .arrow
    }

    private static func cursor(for handle: PictureResizeHandle) -> NSCursor {
        switch handle {
        case .left, .right:
            return .resizeLeftRight
        case .top, .bottom:
            return .resizeUpDown
        case .topLeft, .bottomRight, .topRight, .bottomLeft:
            return .crosshair
        }
    }

    // MARK: - Specific Overlay Hit-Tests

    private func hitActivePictureHandle(
        in layoutRoot: LayoutBox,
        at docPoint: CGPoint
    ) -> (cellPath: CellPath, picRect: CGRect, handle: PictureResizeHandle)? {
        guard document.editing == nil,
              document.extraSelections.isEmpty,
              let sel = document.doc.selection,
              sel.w == 1 && sel.h == 1,
              let selPath = document.onePath,
              let cell = document.one,
              cell.image >= 0,
              cell.image < document.doc.images.count,
              let selBox = TreeSheetsLayout.box(for: selPath, in: layoutRoot),
              let picRect = TreeSheetsLayout.pictureFrame(in: selBox) else {
            return nil
        }
        // Never steal clicks inside a child cell or sibling cell outside `picRect` (`PictureResizer.tsx` & `style.css:206-224` parity).
        let outerTolerance: Double
        if picRect.contains(docPoint) {
            outerTolerance = 0.0
        } else if let hitBox = TreeSheetsLayout.hitTestCell(in: layoutRoot, at: docPoint),
                  hitBox.path != selPath {
            return nil
        } else {
            outerTolerance = 2.0
        }
        guard let handle = TreeSheetsLayout.hitTestPictureHandle(
            inPictureRect: picRect,
            at: docPoint,
            zoom: presentedCamera.zoom,
            outerTolerance: outerTolerance
        ) else {
            return nil
        }
        return (selPath, picRect, handle)
    }

    private func hitSelectionKnob(in layoutRoot: LayoutBox, at docPoint: CGPoint) -> Bool {
        guard picturePreview == nil,
              let sel = document.doc.selection,
              sel.w > 0 && sel.h > 0,
              let rect = TreeSheetsLayout.selectionRect(for: sel, in: layoutRoot, sheet: document.doc) else {
            return false
        }
        let pad = max(0.0, 2.0 / max(0.1, presentedCamera.zoom))
        let knobRect = CGRect(
            x: rect.maxX - 4.0 - pad,
            y: rect.maxY - 4.0 - pad,
            width: 9.0 + 2.0 * pad,
            height: 9.0 + 2.0 * pad
        )
        return knobRect.contains(docPoint)
    }

    private func hitFoldBadge(in box: LayoutBox, at docPoint: CGPoint) -> Bool {
        guard box.image?.imageIndex == TreeSheetsLayout.foldedGridImageIndex,
              let frame = TreeSheetsLayout.imageOrBadgeFrame(in: box) else {
            return false
        }
        return frame.insetBy(dx: -2.0, dy: -2.0).contains(docPoint)
    }

    private func hitCheckbox(in box: LayoutBox, at docPoint: CGPoint) -> Bool {
        guard document.onePath == nil || document.editing == nil || document.onePath != box.path else {
            return false
        }
        guard !box.tiny,
              let firstLine = box.lines.first,
              let firstScalar = box.cell.text.unicodeScalars.first,
              (firstScalar.value == 0x2610 || firstScalar.value == 0x2611) else {
            return false
        }
        let glyphW = TreeSheetsLayout.checkGlyphWidth(in: box, options: configuration.viewOptions)
        let x = box.x + TreeSheetsLayout.textOffset(in: box, line: firstLine)
        let y = box.y + box.vshift + 2.0
        let rect = CGRect(x: x - 1.0, y: y - 1.0, width: max(6.0, glyphW) + 2.0, height: box.lineH + 2.0)
        return rect.contains(docPoint)
    }

    private func checkboxCircleRect(in box: LayoutBox) -> CGRect? {
        guard !box.tiny,
              let firstLine = box.lines.first,
              let firstScalar = box.cell.text.unicodeScalars.first,
              (firstScalar.value == 0x2610 || firstScalar.value == 0x2611) else {
            return nil
        }
        let glyphW = TreeSheetsLayout.checkGlyphWidth(in: box, options: configuration.viewOptions)
        let size = max(5.0, floor((box.lineH * 3.0) / 5.0))
        let x = box.x + TreeSheetsLayout.textOffset(in: box, line: firstLine)
        let y = box.y + box.vshift + 2.0
        let left = x + max(0.0, floor((glyphW - size) / 2.0))
        let top = y + floor((box.lineH - size) / 2.0)
        return CGRect(x: left, y: top, width: size, height: size)
    }

    private func hitNoteTriangle(in box: LayoutBox, isRoot: Bool, at docPoint: CGPoint) -> Bool {
        guard !isRoot, !box.tiny, !box.cell.note.isEmpty else { return false }
        let noteRect = CGRect(x: box.x + box.w - 7.0, y: box.y - 2.0, width: 9.0, height: 9.0)
        return noteRect.contains(docPoint)
    }

    /// Resolves the hit selection at `viewPoint` for context-menu invocation (`Canvas.tsx:686` & `236-248` parity).
    public func locateSelectionForContextMenu(at viewPoint: CGPoint) -> GridSelection? {
        if isResizingPhoto {
            return document.doc.selection
        }
        let layoutRoot = currentLayout()
        let docPoint = presentedCamera.screenToDocument(viewPoint)
        if hitActivePictureHandle(in: layoutRoot, at: docPoint) != nil {
            return document.doc.selection
        }
        if let hitBox = TreeSheetsLayout.hitTestCell(in: layoutRoot, at: docPoint),
           hitBox.path != layoutRoot.path,
           (TreeSheetsLayout.pictureFrame(in: hitBox)?.contains(docPoint) == true
            || hitFoldBadge(in: hitBox, at: docPoint)
            || hitCheckbox(in: hitBox, at: docPoint)
            || hitNoteTriangle(in: hitBox, isRoot: false, at: docPoint)) {
            return document.doc.selectionFor(path: hitBox.path)
        }
        return TreeSheetsLayout.hitTestSelection(
            in: layoutRoot,
            sheet: document.doc,
            at: docPoint,
            thinEnabled: configuration.viewOptions.thin
        )
    }

    private static func wordUTF16Range(in text: String, atScalar scalarIdx: Int) -> (start: Int, end: Int) {
        let scalars = Array(text.unicodeScalars)
        let index = max(0, min(scalars.count, scalarIdx))
        var left = index
        var right = min(index + 1, scalars.count)
        let isAlnum: (Unicode.Scalar) -> Bool = { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                return true
            default:
                return false
            }
        }
        if index < scalars.count && isAlnum(scalars[index]) {
            while left > 0 && isAlnum(scalars[left - 1]) { left -= 1 }
            while right < scalars.count && isAlnum(scalars[right]) { right += 1 }
        }
        let startUTF16 = TreeSheetsTextNavigation.utf16Offset(in: scalars, fromScalar: left)
        let endUTF16 = TreeSheetsTextNavigation.utf16Offset(in: scalars, fromScalar: right)
        return (startUTF16, endUTF16)
    }

    // MARK: - Pointer Down / Drag / Up / Double-Click / Cancel

    public func beginMiddlePan(at viewPoint: CGPoint) {
        activeDrag = .panning(lastViewPoint: viewPoint)
    }

    public func handlePointerDown(
        at viewPoint: CGPoint,
        modifiers: NSEvent.ModifierFlags,
        clickCount: Int,
        isSpacePressed: Bool = false,
        timestamp: CFTimeInterval = CACurrentMediaTime()
    ) -> CanvasPointerDownOutcome {
        stopEdgeAutoScroll()
        // Defensively clear any dangling drag/preview state (e.g. if a previous `mouseUp` was lost on window deactivation).
        if case .none = activeDrag {
            picturePreview = nil
            dragIndicator = nil
        } else {
            _ = cancelActiveDrag(restoreSelection: false)
        }
        if imeState != nil {
            _ = unmarkText()
        }

        // Note: Original TreeSheets (`Canvas.tsx` & `main.tsx`) does NOT hijack left-click into pan when Space is pressed;
        // panning uses middle-mouse drag (`beginMiddlePan`) or trackpad two-finger scroll.
        _ = isSpacePressed

        let cmd = modifiers.contains(.command) || modifiers.contains(.control)
        let opt = modifiers.contains(.option)
        let shift = modifiers.contains(.shift)

        let layoutRoot = currentLayout()
        let cam = presentedCamera
        let docPoint = cam.screenToDocument(viewPoint)

        // Triple-click (full-cell text selection) & Double-click (word selection / fold toggle) handling
        if clickCount >= 3 {
            return handleTripleClick(at: viewPoint, docPoint: docPoint, layoutRoot: layoutRoot, cmd: cmd, opt: opt)
        }
        if clickCount == 2 {
            return handleDoubleClick(at: viewPoint, docPoint: docPoint, layoutRoot: layoutRoot, cmd: cmd, opt: opt, shift: shift)
        }

        // 1. 8-Point Stationary Photo Resize Handle
        if !cmd && !opt && !shift,
           let (cellPath, picRect, handle) = hitActivePictureHandle(in: layoutRoot, at: docPoint),
           let cell = document.doc.cell(at: cellPath),
           cell.image >= 0, cell.image < document.doc.images.count {
            let pic = document.doc.images[cell.image]
            let displayScale = TreeSheetsPictures.pictureViewScale(
                pic,
                pathDepth: cellPath.count,
                viewDepth: document.doc.view.count
            )
            let maxScale = TreeSheetsPictures.maximumPictureScale(
                pic,
                pathDepth: cellPath.count,
                viewDepth: document.doc.view.count
            )
            let (dx, dy) = handle.axis
            let (fx, fy) = handle.fixedAnchor
            let session = PhotoResizeSession(
                cellPath: cellPath,
                picture: pic,
                handle: handle,
                initialRect: picRect,
                startDocPoint: docPoint,
                startViewPoint: viewPoint,
                displayScale: displayScale,
                maxScale: maxScale,
                axisX: Double(dx) * Double(picRect.width),
                axisY: Double(dy) * Double(picRect.height),
                fixedX: fx,
                fixedY: fy,
                currentNextScale: displayScale,
                moved: false
            )
            activeDrag = .photoResize(session)
            picturePreview = PictureResizePreview(cellPath: cellPath, previewRect: picRect)
            return .startedPhotoResize
        }

        // 2. Clicking inside an already-inline-editing cell's text header positions/drags text caret.
        //    Match `Canvas.tsx:770-790`: clicks on child subgrid cells or the cell's picture must exit inline editing
        //    and select the clicked child cell/picture instead of being trapped inside the parent's frame!
        if !cmd && !opt,
           document.editing != nil,
           let editPath = document.onePath,
           let editBox = TreeSheetsLayout.box(for: editPath, in: layoutRoot),
           TreeSheetsLayout.hitTestCell(in: layoutRoot, at: docPoint)?.path == editPath,
           TreeSheetsLayout.pictureFrame(in: editBox)?.contains(docPoint) != true,
           !hitFoldBadge(in: editBox, at: docPoint),
           !hitCheckbox(in: editBox, at: docPoint),
           !hitNoteTriangle(in: editBox, isRoot: false, at: docPoint),
           let cell = document.one {
            let scalarIdx = TreeSheetsLayout.characterScalarIndex(
                in: editBox,
                at: docPoint,
                options: configuration.viewOptions
            )
            let clickedUTF16 = TreeSheetsTextNavigation.utf16Offset(in: cell.text, fromScalar: scalarIdx)
            if shift, let existing = document.editing?.caret {
                let anchor = existing.backward ? existing.end : existing.start
                document.editing?.caret = Caret(
                    start: min(anchor, clickedUTF16),
                    end: max(anchor, clickedUTF16),
                    backward: clickedUTF16 < anchor
                )
                activeDrag = .textSelection(cellPath: editPath, anchorStartUTF16: anchor, anchorEndUTF16: anchor, wordSnap: false)
            } else {
                document.editing?.caret = Caret(start: clickedUTF16, end: clickedUTF16, backward: false)
                activeDrag = .textSelection(cellPath: editPath, anchorStartUTF16: clickedUTF16, anchorEndUTF16: clickedUTF16, wordSnap: false)
            }
            return .updatedInlineCaret
        }

        // 3. Selection bottom-right fill knob
        let before = document.doc.selection.map { document.extraSelections + [$0] } ?? []
        if !cmd && !opt, hitSelectionKnob(in: layoutRoot, at: docPoint), let s = document.doc.selection {
            document.finish()
            document.extraSelections = []
            activeDrag = .cellDrag(
                CellDragSession(
                    start: GridSelection(grid: s.grid, x: s.x, y: s.y, w: 1, h: 1),
                    startViewPoint: viewPoint,
                    kind: .knob,
                    moved: false,
                    before: before,
                    clickCaretUTF16: nil,
                    pendingLink: nil
                )
            )
            return .changedSelection
        }

        // 4. Interior Column Width Divider Drag on multi-column grids (`cols >= 2 && col + 1 < cols`):
        //    Never steals clicks on single-column / 1×1 nested grids, and defers mutation until horizontal drag >= 4pt
        //    so plain clicks on thin vertical borders always select the thin line!
        if !cmd && !opt && !shift,
           let div = TreeSheetsLayout.hitTestColumnDivider(
               in: layoutRoot,
               sheet: document.doc,
               at: docPoint,
               tolerance: max(2.5, 3.0 / cam.zoom)
           ),
           let divGrid = document.doc.cell(at: div.gridPath)?.grid,
           divGrid.cols >= 2,
           div.col + 1 < divGrid.cols {
            activeDrag = .columnDivider(
                ColumnDividerDragSession(
                    gridPath: div.gridPath,
                    col: div.col,
                    startViewPoint: viewPoint,
                    startDocX: Double(docPoint.x),
                    initialWidth: div.currentWidth,
                    currentWidth: div.currentWidth,
                    didDrag: false,
                    didMutate: false,
                    downModifiers: modifiers
                )
            )
            return .startedColumnDividerOrClick
        }

        return performCellOrOverlayDown(
            at: viewPoint,
            docPoint: docPoint,
            layoutRoot: layoutRoot,
            before: before,
            cmd: cmd,
            opt: opt,
            shift: shift,
            timestamp: timestamp
        )
    }

    private func performCellOrOverlayDown(
        at viewPoint: CGPoint,
        docPoint: CGPoint,
        layoutRoot: LayoutBox,
        before: [GridSelection],
        cmd: Bool,
        opt: Bool,
        shift: Bool,
        timestamp: CFTimeInterval
    ) -> CanvasPointerDownOutcome {
        let hitBox = TreeSheetsLayout.hitTestCell(in: layoutRoot, at: docPoint)

        // Direct overlay badges inside hit cell take priority over thin border hit-testing (`Canvas.tsx` `locate` parity)
        if let box = hitBox, box.path != layoutRoot.path {
            let cellSel = document.doc.selectionFor(path: box.path)

            if !cmd && !opt && hitFoldBadge(in: box, at: docPoint) {
                document.choose(cellSel)
                lastObservedSelection = document.doc.selection
                lastReconciledSelection = document.doc.selection
                var unfoldedPaths: [CellPath] = []
                if shift {
                    document.doc.cell(at: box.path)?.walk(prefix: box.path) { c, p in
                        if c.grid?.folded == true { unfoldedPaths.append(p) }
                    }
                } else if document.doc.cell(at: box.path)?.grid?.folded == true {
                    unfoldedPaths = [box.path]
                }
                for p in unfoldedPaths {
                    document.doc.root.modifyCell(at: p) { $0.grid?.folded = false }
                }
                if !unfoldedPaths.isEmpty {
                    cachedLayoutKey = nil
                }
                activeDrag = .foldPeek(
                    FoldPeekSession(rootPath: box.path, unfoldedPaths: unfoldedPaths, startTime: timestamp)
                )
                return .startedFoldPeek
            }

            if !cmd && !opt && !shift && hitCheckbox(in: box, at: docPoint) {
                // `upstream/src/document.h:1536-1541`: keep editing the cell if it is the one being edited.
                if document.editing == nil || document.doc.selection != cellSel {
                    document.choose(cellSel)
                }
                lastObservedSelection = document.doc.selection
                lastReconciledSelection = document.doc.selection
                var opts = makeEditCommandOptions(recursive: false)
                _ = try? TreeSheetsEditCommands.execute("CHECKCLICK", on: document, options: &opts)
                lastObservedSelection = document.doc.selection
                lastReconciledSelection = document.doc.selection
                return .toggledCheckbox
            }

            if !cmd && !opt && !shift && hitNoteTriangle(in: box, isRoot: false, at: docPoint) {
                document.choose(cellSel)
                lastObservedSelection = document.doc.selection
                lastReconciledSelection = document.doc.selection
                return .requestedCommand("EDITNOTE")
            }

            // `upstream/src/document.h:1510-1520`: ONLY Cmd/Ctrl+Click (`isctrlshiftdrag == 1`) opens hyperlinks;
            // plain click selects the cell (and clicking again enters inline text edit) without firing the URL.
            if cmd && !opt && !shift,
               let link = TreeSheetsLayout.hitTestLink(in: box, at: docPoint, options: configuration.viewOptions) {
                document.choose(cellSel)
                lastObservedSelection = document.doc.selection
                lastReconciledSelection = document.doc.selection
                return openHyperlink(link)
            }
        }

        // `upstream/src/tscanvas.h:88-90, 207-218`: Alt+Shift+Drag (`A_DRAGANDDROP`) drags the current selection
        // to external apps without altering the active selection.
        if opt && shift && !cmd {
            return .none
        }

        let pos: GridSelection?
        if let box = hitBox,
           box.path != layoutRoot.path,
           TreeSheetsLayout.pictureFrame(in: box)?.contains(docPoint) == true {
            pos = document.doc.selectionFor(path: box.path)
        } else {
            pos = TreeSheetsLayout.hitTestSelection(
                in: layoutRoot,
                sheet: document.doc,
                at: docPoint,
                thinEnabled: configuration.viewOptions.thin
            )
        }

        guard let pos else {
            document.choose(nil)
            lastObservedSelection = nil
            lastReconciledSelection = nil
            return .changedSelection
        }

        let prevPrimary = before.last
        let wasAlreadySelected = (prevPrimary == pos)
        foldSelectionHistory = [
            foldSelectionHistory.last ?? nil,
            (cmd && prevPrimary != nil && prevPrimary!.w * prevPrimary!.h > 1 && document.doc.insideSelection(inner: pos, outer: prevPrimary))
                ? prevPrimary
                : nil
        ]
        lastClick1ExpandedRangeWithCmdShift = (cmd && shift && (prevPrimary == nil || prevPrimary!.w * prevPrimary!.h <= 1))

        let kind: CellDragKind
        if shift {
            kind = .range
        } else if cmd && opt {
            kind = .none
        } else if opt {
            kind = .copy
        } else if cmd {
            kind = .move
        } else {
            kind = .range
        }

        if shift, let prevPrimary {
            document.finish()
            document.extraSelections = []
            // `upstream/src/tscanvas.h:114-128`: ignore thin hover targets on Shift+Click, and replace a thin
            // anchor with the clicked cell rather than merging out-of-bounds thin coordinates.
            if !pos.isThin {
                if prevPrimary.isThin || (document.anchor?.isThin == true) {
                    document.choose(pos)
                    document.anchor = pos
                } else {
                    if document.anchor == nil {
                        document.anchor = prevPrimary
                    }
                    if let anchor = document.anchor {
                        document.merge(anchor, pos)
                    }
                }
            }
        } else {
            document.choose(pos)
        }
        lastObservedSelection = document.doc.selection
        lastReconciledSelection = document.doc.selection

        var clickCaretUTF16: Int? = nil
        if wasAlreadySelected,
           !shift,
           (kind == .range || (kind == .move && before.count == 1)),
           let one = document.one,
           let onePath = document.onePath,
           let oneBox = TreeSheetsLayout.box(for: onePath, in: layoutRoot),
           TreeSheetsLayout.pictureFrame(in: oneBox)?.contains(docPoint) != true {
            let scalarIdx = TreeSheetsLayout.characterScalarIndex(
                in: oneBox,
                at: docPoint,
                options: configuration.viewOptions
            )
            clickCaretUTF16 = TreeSheetsTextNavigation.utf16Offset(in: one.text, fromScalar: scalarIdx)
        }

        let dragStart = (shift && document.anchor != nil) ? document.anchor! : pos
        activeDrag = .cellDrag(
            CellDragSession(
                start: dragStart,
                startViewPoint: viewPoint,
                kind: kind,
                moved: false,
                before: before,
                clickCaretUTF16: clickCaretUTF16,
                pendingLink: nil
            )
        )
        return .changedSelection
    }

    private func handleDoubleClick(
        at viewPoint: CGPoint,
        docPoint: CGPoint,
        layoutRoot: LayoutBox,
        cmd: Bool,
        opt: Bool,
        shift: Bool
    ) -> CanvasPointerDownOutcome {
        guard !opt else { return .none }
        if hitSelectionKnob(in: layoutRoot, at: docPoint) {
            return .none
        }
        let hitBox = TreeSheetsLayout.hitTestCell(in: layoutRoot, at: docPoint)
        if !cmd, let box = hitBox, box.path != layoutRoot.path {
            if hitFoldBadge(in: box, at: docPoint)
                || hitCheckbox(in: box, at: docPoint)
                || hitNoteTriangle(in: box, isRoot: false, at: docPoint) {
                return .none
            }
            if TreeSheetsLayout.pictureFrame(in: box)?.contains(docPoint) == true {
                activeDrag = .none
                stopEdgeAutoScroll()
                return .none
            }
        }

        activeDrag = .none
        stopEdgeAutoScroll()

        let pos: GridSelection?
        if let box = hitBox,
           box.path != layoutRoot.path,
           (TreeSheetsLayout.pictureFrame(in: box)?.contains(docPoint) == true
            || hitFoldBadge(in: box, at: docPoint)) {
            pos = document.doc.selectionFor(path: box.path)
        } else {
            pos = TreeSheetsLayout.hitTestSelection(
                in: layoutRoot,
                sheet: document.doc,
                at: docPoint,
                thinEnabled: configuration.viewOptions.thin
            )
        }

        guard let pos,
              let g = document.doc.cell(at: pos.grid)?.grid else {
            lastClick1ExpandedRangeWithCmdShift = false
            if document.doc.selection != nil || document.editing != nil || !document.extraSelections.isEmpty {
                document.choose(nil)
                lastObservedSelection = nil
                lastReconciledSelection = nil
                return .changedSelection
            }
            return .none
        }

        if cmd {
            let expandedByClick1CmdShift = lastClick1ExpandedRangeWithCmdShift
            lastClick1ExpandedRangeWithCmdShift = false
            var group = foldSelectionHistory.compactMap { $0 }.first {
                document.doc.insideSelection(inner: pos, outer: $0)
            }
            if group == nil,
               !expandedByClick1CmdShift,
               let currentSel = document.doc.selection,
               currentSel.w * currentSel.h > 1,
               document.doc.insideSelection(inner: pos, outer: currentSel) {
                group = currentSel
            }
            let targetPath: CellPath
            if pos.w > 0 && pos.h > 0 && g.cells[pos.y * g.cols + pos.x].grid != nil {
                targetPath = pos.grid + [pos.y * g.cols + pos.x]
            } else {
                targetPath = pos.grid
            }
            if group != nil || (!targetPath.isEmpty && targetPath != document.doc.view) {
                document.choose(group ?? document.doc.selectionFor(path: targetPath))
                lastObservedSelection = document.doc.selection
                lastReconciledSelection = document.doc.selection
                let cmdID: String
                if !shift {
                    cmdID = "FOLD"
                } else {
                    let anyUnfolded = document.doc.selectedCells().contains { $0.grid != nil && $0.grid!.folded == false }
                    cmdID = anyUnfolded ? "FOLDALL" : "UNFOLDALL"
                }
                var opts = makeEditCommandOptions(recursive: shift)
                _ = try? TreeSheetsEditCommands.execute(cmdID, on: document, options: &opts)
                lastObservedSelection = document.doc.selection
                lastReconciledSelection = document.doc.selection
                return .changedSelection
            }
        }

        if pos.w == 0 || pos.h == 0 {
            document.choose(GridSelection(grid: pos.grid, x: 0, y: 0, w: g.cols, h: g.rows))
            lastObservedSelection = document.doc.selection
            lastReconciledSelection = document.doc.selection
            return .changedSelection
        }

        let alreadyEditingTargetCell = (document.editing != nil && document.doc.selection == pos && document.extraSelections.isEmpty)
        if !alreadyEditingTargetCell {
            document.choose(pos)
        }

        if let one = document.one,
           let onePath = document.onePath,
           let box = TreeSheetsLayout.box(for: onePath, in: layoutRoot) {
            let scalarIdx = TreeSheetsLayout.characterScalarIndex(
                in: box,
                at: docPoint,
                options: configuration.viewOptions
            )
            let (startUTF16, endUTF16) = Self.wordUTF16Range(in: one.text, atScalar: scalarIdx)
            if alreadyEditingTargetCell {
                document.editing?.caret = Caret(start: startUTF16, end: endUTF16, backward: false)
            } else {
                document.begin(.offset(startUTF16))
                document.editing?.caret.end = endUTF16
            }
            activeDrag = .textSelection(
                cellPath: onePath,
                anchorStartUTF16: startUTF16,
                anchorEndUTF16: endUTF16,
                wordSnap: true
            )
            lastObservedSelection = document.doc.selection
            lastReconciledSelection = document.doc.selection
            return .updatedInlineCaret
        }

        lastObservedSelection = document.doc.selection
        lastReconciledSelection = document.doc.selection
        return .changedSelection
    }

    private func handleTripleClick(
        at viewPoint: CGPoint,
        docPoint: CGPoint,
        layoutRoot: LayoutBox,
        cmd: Bool,
        opt: Bool
    ) -> CanvasPointerDownOutcome {
        guard !cmd, !opt else { return .none }
        if hitSelectionKnob(in: layoutRoot, at: docPoint) {
            return .none
        }
        let hitBox = TreeSheetsLayout.hitTestCell(in: layoutRoot, at: docPoint)
        if let box = hitBox, box.path != layoutRoot.path {
            if hitFoldBadge(in: box, at: docPoint)
                || hitCheckbox(in: box, at: docPoint)
                || hitNoteTriangle(in: box, isRoot: false, at: docPoint)
                || TreeSheetsLayout.hitTestLink(in: box, at: docPoint, options: configuration.viewOptions) != nil
                || TreeSheetsLayout.pictureFrame(in: box)?.contains(docPoint) == true {
                activeDrag = .none
                stopEdgeAutoScroll()
                return .none
            }
        }

        activeDrag = .none
        stopEdgeAutoScroll()

        let pos = TreeSheetsLayout.hitTestSelection(
            in: layoutRoot,
            sheet: document.doc,
            at: docPoint,
            thinEnabled: configuration.viewOptions.thin
        )

        guard let pos,
              let g = document.doc.cell(at: pos.grid)?.grid else {
            if document.doc.selection != nil || document.editing != nil || !document.extraSelections.isEmpty {
                document.choose(nil)
                lastObservedSelection = nil
                lastReconciledSelection = nil
                return .changedSelection
            }
            return .none
        }

        if pos.w == 0 || pos.h == 0 {
            document.choose(GridSelection(grid: pos.grid, x: 0, y: 0, w: g.cols, h: g.rows))
            lastObservedSelection = document.doc.selection
            lastReconciledSelection = document.doc.selection
            return .changedSelection
        }

        let alreadyEditingTargetCell = (document.editing != nil && document.doc.selection == pos && document.extraSelections.isEmpty)
        if !alreadyEditingTargetCell {
            document.choose(pos)
        }

        if let one = document.one,
           let onePath = document.onePath {
            let totalUTF16 = one.text.utf16.count
            if alreadyEditingTargetCell {
                document.editing?.caret = Caret(start: 0, end: totalUTF16, backward: false)
            } else {
                document.begin(.all)
            }
            activeDrag = .textSelection(
                cellPath: onePath,
                anchorStartUTF16: 0,
                anchorEndUTF16: totalUTF16,
                wordSnap: false
            )
            lastObservedSelection = document.doc.selection
            lastReconciledSelection = document.doc.selection
            return .updatedInlineCaret
        }

        lastObservedSelection = document.doc.selection
        lastReconciledSelection = document.doc.selection
        return .changedSelection
    }

    @discardableResult
    public func handlePointerDragged(at viewPoint: CGPoint) -> Bool {
        switch activeDrag {
        case .none:
            return updateHover(at: viewPoint)

        case .panning(let lastViewPoint):
            let dx = Double(viewPoint.x - lastViewPoint.x)
            let dy = Double(viewPoint.y - lastViewPoint.y)
            activeDrag = .panning(lastViewPoint: viewPoint)
            guard dx != 0.0 || dy != 0.0 else { return false }
            panBy(screenDeltaX: dx, screenDeltaY: dy)
            updateHover(at: viewPoint)
            return true

        case .photoResize(var session):
            let docPoint = presentedCamera.screenToDocument(viewPoint)
            let dx = Double(docPoint.x - session.startDocPoint.x)
            let dy = Double(docPoint.y - session.startDocPoint.y)
            let denom = max(1e-9, session.axisX * session.axisX + session.axisY * session.axisY)
            let factor = 1.0 + (dx * session.axisX + dy * session.axisY) / denom
            let scaleBy: (Double) -> Double = { f in
                if f <= 0.0 { return session.maxScale }
                return min(session.maxScale, max(1.0 / 16.0, session.displayScale / f))
            }
            let viewHypot = hypot(
                Double(viewPoint.x - session.startViewPoint.x),
                Double(viewPoint.y - session.startViewPoint.y)
            )
            let nextScale = (!session.moved && viewHypot < 2.0) ? session.displayScale : scaleBy(factor)
            session.moved = session.moved || (nextScale != session.displayScale)
            session.currentNextScale = nextScale
            activeDrag = .photoResize(session)

            let previewFactor = session.displayScale / nextScale
            let initW = Double(session.initialRect.width)
            let initH = Double(session.initialRect.height)
            let previewW = initW * previewFactor
            let previewH = initH * previewFactor
            let previewX = Double(session.initialRect.minX) + (initW - previewW) * session.fixedX
            let previewY = Double(session.initialRect.minY) + (initH - previewH) * session.fixedY
            picturePreview = PictureResizePreview(
                cellPath: session.cellPath,
                previewRect: CGRect(x: previewX, y: previewY, width: previewW, height: previewH)
            )
            return true

        case .columnDivider(var session):
            let viewDeltaX = Double(viewPoint.x - session.startViewPoint.x)
            if !session.didDrag && abs(viewDeltaX) < 4.0 {
                return false
            }
            session.didDrag = true
            let docPoint = presentedCamera.screenToDocument(viewPoint)
            let docDeltaX = Double(docPoint.x) - session.startDocX
            let ptsPerCharUnit = max(3.0, configuration.viewOptions.baseSize * 0.5)
            let nextWidth = max(10, min(1000, session.initialWidth + Int((docDeltaX / ptsPerCharUnit).rounded())))
            if nextWidth != session.currentWidth {
                let extend = session.didMutate
                let gridPath = session.gridPath
                let col = session.col
                document.change({
                    document.doc.root.modifyCell(at: gridPath) { owner in
                        guard owner.grid != nil, col >= 0, col < owner.grid!.widths.count else { return }
                        owner.grid!.widths[col] = nextWidth
                    }
                }, extendUndo: extend)
                session.currentWidth = nextWidth
                session.didMutate = true
                recomputeTargetCamera(clampScroll: true)
            }
            activeDrag = .columnDivider(session)
            return true

        case .foldPeek:
            return false

        case .textSelection(let cellPath, let anchorStartUTF16, let anchorEndUTF16, let wordSnap):
            let layoutRoot = currentLayout()
            guard document.editing != nil,
                  document.onePath == cellPath,
                  let cell = document.one,
                  let box = TreeSheetsLayout.box(for: cellPath, in: layoutRoot) else {
                return false
            }
            let docPoint = presentedCamera.screenToDocument(viewPoint)
            let scalarIdx = TreeSheetsLayout.characterScalarIndex(
                in: box,
                at: docPoint,
                options: configuration.viewOptions
            )
            if wordSnap {
                // Drag-after-double-click word-snapping (`upstream/src/selection.h:91-101`):
                // expand the dragged end to its full word boundaries while keeping the anchor word intact.
                let (hoverStart, hoverEnd) = Self.wordUTF16Range(in: cell.text, atScalar: scalarIdx)
                let nextStart = min(anchorStartUTF16, hoverStart)
                let nextEnd = max(anchorEndUTF16, hoverEnd)
                document.editing?.caret = Caret(
                    start: nextStart,
                    end: nextEnd,
                    backward: hoverStart < anchorStartUTF16
                )
            } else {
                let focusUTF16 = TreeSheetsTextNavigation.utf16Offset(in: cell.text, fromScalar: scalarIdx)
                document.editing?.caret = Caret(
                    start: min(anchorStartUTF16, focusUTF16),
                    end: max(anchorEndUTF16, focusUTF16),
                    backward: focusUTF16 < anchorStartUTF16
                )
            }
            return true

        case .cellDrag(var session):
            let manhattan = abs(Double(viewPoint.x - session.startViewPoint.x))
                + abs(Double(viewPoint.y - session.startViewPoint.y))
            if !session.moved && manhattan < 4.0 {
                return false
            }
            session.moved = true
            session.pendingLink = nil
            activeDrag = .cellDrag(session)

            if isNearViewportEdge(viewPoint) {
                if edgeAutoScrollPoint == nil {
                    lastEdgeScrollTimestamp = 0.0
                }
                edgeAutoScrollPoint = viewPoint
                let clampedPt = clampedEdgeViewPoint(viewPoint)
                updateCellDragTarget(session: &session, at: clampedPt)
            } else {
                stopEdgeAutoScroll()
                updateCellDragTarget(session: &session, at: viewPoint)
            }

            activeDrag = .cellDrag(session)
            return true
        }
    }

    public func handlePointerUp(
        at viewPoint: CGPoint,
        timestamp: CFTimeInterval = CACurrentMediaTime()
    ) -> CanvasPointerUpOutcome {
        stopEdgeAutoScroll()
        let finished = activeDrag
        activeDrag = .none

        switch finished {
        case .none, .panning, .textSelection:
            return .none

        case .photoResize(let session):
            picturePreview = nil
            guard session.moved,
                  session.currentNextScale != session.displayScale,
                  commitPhotoResizeInView(at: session.cellPath, nextScale: session.currentNextScale) else {
                return .none
            }
            return .committedPhotoResize

        case .columnDivider(let session):
            if session.didDrag {
                return session.didMutate ? .committedColumnResize : .none
            }
            // Released without dragging: treat as normal click at `startViewPoint` (e.g. thin vertical grid-line selection!)
            let layoutRoot = currentLayout()
            let docPoint = presentedCamera.screenToDocument(session.startViewPoint)
            let before = document.doc.selection.map { document.extraSelections + [$0] } ?? []
            let cmd = session.downModifiers.contains(.command) || session.downModifiers.contains(.control)
            let opt = session.downModifiers.contains(.option)
            let shift = session.downModifiers.contains(.shift)
            _ = performCellOrOverlayDown(
                at: session.startViewPoint,
                docPoint: docPoint,
                layoutRoot: layoutRoot,
                before: before,
                cmd: cmd,
                opt: opt,
                shift: shift,
                timestamp: timestamp
            )
            // Immediately finalize click without leaving a dangling drag
            if case .cellDrag = activeDrag {
                return handlePointerUp(at: viewPoint, timestamp: timestamp)
            }
            return .finishedSelection

        case .foldPeek(let peek):
            for p in peek.unfoldedPaths {
                document.doc.root.modifyCell(at: p) { $0.grid?.folded = true }
            }
            if !peek.unfoldedPaths.isEmpty {
                cachedLayoutKey = nil
            }
            if timestamp - peek.startTime < 0.5 && !peek.unfoldedPaths.isEmpty {
                document.change {
                    for p in peek.unfoldedPaths {
                        document.doc.root.modifyCell(at: p) { $0.grid?.folded = false }
                    }
                }
                return .finishedFoldPeek(mutated: true)
            }
            if let sel = document.doc.selection, document.doc.within(sel.grid, ancestor: peek.rootPath) {
                document.choose(document.doc.selectionFor(path: peek.rootPath))
                lastObservedSelection = document.doc.selection
                lastReconciledSelection = document.doc.selection
            }
            return .finishedFoldPeek(mutated: false)

        case .cellDrag(let session):
            dragIndicator = nil
            let effectivePt = (session.moved && isNearViewportEdge(viewPoint)) ? clampedEdgeViewPoint(viewPoint) : viewPoint
            let layoutRoot = currentLayout()
            let docPoint = presentedCamera.screenToDocument(effectivePt)
            let pos = TreeSheetsLayout.hitTestSelection(
                in: layoutRoot,
                sheet: document.doc,
                at: docPoint,
                thinEnabled: configuration.viewOptions.thin
            )

            if !session.moved, let link = session.pendingLink {
                switch openHyperlink(link) {
                case .openedInternalLink:
                    return .openedInternalLink
                case .openedExternalLink(let url):
                    return .openedExternalLink(url)
                default:
                    break
                }
            }

            if session.kind == .move && (!session.moved || pos == session.start) {
                document.toggleSelection(session.start, previous: session.before)
                lastObservedSelection = document.doc.selection
                lastReconciledSelection = document.doc.selection
                if let caret = session.clickCaretUTF16,
                   session.before.count == 1,
                   session.before[0] == session.start {
                    document.begin(.offset(caret))
                    return .beganInlineEdit
                }
                return .toggledMultiSelection
            }

            if !session.moved, let caret = session.clickCaretUTF16, session.kind == .range {
                document.begin(.offset(caret))
                return .beganInlineEdit
            }

            if session.moved, let pos, (session.kind == .move || session.kind == .copy) {
                let mutated = (try? TreeSheetsGrids.dragCell(
                    in: document,
                    from: session.start,
                    to: pos,
                    copy: session.kind == .copy
                )) ?? false
                _ = clearHover()
                lastObservedSelection = document.doc.selection
                lastReconciledSelection = document.doc.selection
                recomputeTargetCamera(clampScroll: true)
                return .committedCellDrag(mutated: mutated)
            }

            return .finishedSelection
        }
    }

    /// Cancels any active photo resize, fold peek, or cell drag cleanly on `Escape` or focus loss.
    /// Returns `true` if an active drag was cancelled.
    @discardableResult
    public func cancelActiveDrag(restoreSelection: Bool = true) -> Bool {
        stopEdgeAutoScroll()
        picturePreview = nil
        dragIndicator = nil

        switch activeDrag {
        case .none:
            return false

        case .panning, .textSelection:
            activeDrag = .none
            return true

        case .photoResize:
            // Zero document mutation!
            activeDrag = .none
            return true

        case .columnDivider(let session):
            activeDrag = .none
            if restoreSelection && session.didMutate {
                document.undo()
                recomputeTargetCamera(clampScroll: true)
            }
            return true

        case .foldPeek(let peek):
            activeDrag = .none
            for p in peek.unfoldedPaths {
                document.doc.root.modifyCell(at: p) { $0.grid?.folded = true }
            }
            if !peek.unfoldedPaths.isEmpty {
                cachedLayoutKey = nil
            }
            if let sel = document.doc.selection, document.doc.within(sel.grid, ancestor: peek.rootPath) {
                document.choose(document.doc.selectionFor(path: peek.rootPath))
                lastObservedSelection = document.doc.selection
                lastReconciledSelection = document.doc.selection
            }
            return true

        case .cellDrag(let session):
            activeDrag = .none
            _ = clearHover()
            if restoreSelection {
                document.choose(session.before.last)
                document.extraSelections = session.before.isEmpty ? [] : Array(session.before.dropLast())
                lastObservedSelection = document.doc.selection
                lastReconciledSelection = document.doc.selection
            }
            return true
        }
    }

    // MARK: - Drag Target & Edge Auto-Scroll Helpers

    private func updateCellDragTarget(session: inout CellDragSession, at viewPoint: CGPoint) {
        let layoutRoot = currentLayout()
        let docPoint = presentedCamera.screenToDocument(viewPoint)
        let pos = TreeSheetsLayout.hitTestSelection(
            in: layoutRoot,
            sheet: document.doc,
            at: docPoint,
            thinEnabled: (session.kind == .move || session.kind == .copy) ? configuration.viewOptions.thin : false
        )

        switch session.kind {
        case .range, .knob:
            dragIndicator = nil
            if let pos, pos.w > 0, pos.h > 0 {
                if session.start.w == 0 || session.start.h == 0 {
                    session.start = pos
                }
                document.merge(session.start, pos)
                lastObservedSelection = document.doc.selection
                lastReconciledSelection = document.doc.selection
            }

        case .move, .copy:
            if let pos,
               session.start.w == 1 && session.start.h == 1,
               pos != session.start,
               let rawRect = TreeSheetsLayout.selectionRect(for: pos, in: layoutRoot, sheet: document.doc) {
                let indicatorRect = Self.expandedDropIndicatorRect(rawRect)
                dragIndicator = DragDropIndicator(rect: indicatorRect, isCopy: session.kind == .copy)
            } else {
                dragIndicator = nil
            }
            hoveredSelection = pos
            if let pos, pos.w > 0, pos.h > 0, let g = document.doc.cell(at: pos.grid)?.grid,
               pos.x >= 0, pos.y >= 0, pos.x < g.cols, pos.y < g.rows {
                hoveredPath = pos.grid + [pos.y * g.cols + pos.x]
            } else {
                hoveredPath = nil
            }
            hoverFoldIconRect = nil
            hoverCheckRect = nil
            hoverNoteRect = nil

        case .none:
            dragIndicator = nil
        }
    }

    public static func expandedDropIndicatorRect(_ rect: CGRect) -> CGRect {
        if rect.width <= 0.5 {
            return CGRect(x: rect.minX - 1.5, y: rect.minY, width: 3.0, height: max(4.0, rect.height))
        }
        if rect.height <= 0.5 {
            return CGRect(x: rect.minX, y: rect.minY - 1.5, width: max(4.0, rect.width), height: 3.0)
        }
        return rect
    }

    private func isNearViewportEdge(_ viewPoint: CGPoint) -> Bool {
        let vpW = Double(viewportSize.width)
        let vpH = Double(viewportSize.height)
        let inset = Self.edgeStripInset
        let px = Double(viewPoint.x)
        let py = Double(viewPoint.y)
        return px < inset || px > vpW - (inset + 1.0) || py < inset || py > vpH - (inset + 1.0)
    }

    private func clampedEdgeViewPoint(_ viewPoint: CGPoint) -> CGPoint {
        let vpW = Double(viewportSize.width)
        let vpH = Double(viewportSize.height)
        let inset = Self.edgeStripInset
        var x = max(inset, min(vpW - (inset + 1.0), Double(viewPoint.x)))
        var y = max(inset, min(vpH - (inset + 1.0), Double(viewPoint.y)))

        // When unscaled (`zoom == 1`), clamp inside the visible sheet cells (`Canvas.tsx:397-406` parity)
        // so dragging into outer viewport whitespace on a narrow centered sheet still hits valid cells.
        let cam = presentedCamera
        if abs(cam.zoom - 1.0) < 1e-4 {
            let layoutRoot = currentLayout()
            if let firstChild = layoutRoot.children.first, let lastChild = layoutRoot.children.last {
                let p1 = cam.documentToScreen(CGPoint(x: firstChild.x + 3.0, y: firstChild.y + 3.0))
                let p2 = cam.documentToScreen(CGPoint(x: lastChild.x + lastChild.w - 3.0, y: lastChild.y + lastChild.h - 3.0))
                let x1 = Double(p1.x)
                let x2 = Double(p2.x)
                let y1 = Double(p1.y)
                let y2 = Double(p2.y)
                if x1 <= x2 { x = max(x1, min(x2, x)) }
                if y1 <= y2 { y = max(y1, min(y2, y)) }
            }
        }
        return CGPoint(x: x, y: y)
    }

    private func performEdgeAutoScrollStep(cursorViewPoint: CGPoint, dt: Double) -> Bool {
        guard case .cellDrag(var session) = activeDrag else {
            stopEdgeAutoScroll()
            return false
        }
        let vpW = Double(viewportSize.width)
        let vpH = Double(viewportSize.height)
        let inset = Self.edgeStripInset
        let px = Double(cursorViewPoint.x)
        let py = Double(cursorViewPoint.y)

        let rawDX: Double = (px < inset) ? (px - inset) : max(0.0, px - (vpW - (inset + 1.0)))
        let rawDY: Double = (py < inset) ? (py - inset) : max(0.0, py - (vpH - (inset + 1.0)))
        guard rawDX != 0.0 || rawDY != 0.0 else {
            stopEdgeAutoScroll()
            return false
        }

        let speedScale = dt * 32.0
        let stepX = (rawDX + (rawDX == 0 ? 0 : (rawDX > 0 ? 8.0 : -8.0))) * speedScale
        let stepY = (rawDY + (rawDY == 0 ? 0 : (rawDY > 0 ? 8.0 : -8.0))) * speedScale
        let beforeCam = targetCamera
        scrollBy(dx: stepX, dy: stepY, animated: false)
        let clamped = clampedEdgeViewPoint(cursorViewPoint)
        updateCellDragTarget(session: &session, at: clamped)
        activeDrag = .cellDrag(session)
        return !Self.camerasNearlyEqual(beforeCam, targetCamera)
    }

    private func stopEdgeAutoScroll() {
        edgeAutoScrollPoint = nil
        lastEdgeScrollTimestamp = 0.0
    }

    private func openHyperlink(_ link: (target: String, internalLink: Bool)) -> CanvasPointerDownOutcome {
        if link.internalLink {
            _ = document.openInternalLink(target: link.target, viewOptions: configuration.viewOptions)
            recomputeTargetCamera(clampScroll: true)
            revealSelection(animated: true)
            return .openedInternalLink
        }
        return .openedExternalLink(link.target)
    }

    // MARK: - Picture Resize Commit & Keyboard Nudge (`PictureResizer.tsx:46-47, 131-139` parity)

    @discardableResult
    private func commitPhotoResizeInView(at cellPath: CellPath, nextScale: Double) -> Bool {
        guard let cell = document.doc.cell(at: cellPath),
              cell.image >= 0, cell.image < document.doc.images.count else {
            return false
        }
        // Preserve leading sheet camera position across layout reflow (`Canvas.tsx` `setSheetPosition` parity)
        let savedCamera = presentedCamera
        let pathDepth = cellPath.count
        let viewDepth = document.doc.view.count
        document.change {
            let currentPic = document.doc.images[cell.image]
            let resized = TreeSheetsPictures.resizePictureInView(
                currentPic,
                pathDepth: pathDepth,
                viewDepth: viewDepth,
                next: nextScale
            )
            let newIdx = TreeSheetsPictures.pictureIndex(in: &document.doc, picture: resized)
            document.doc.root.modifyCell(at: cellPath) { $0.image = newIdx }
        }
        let newLayout = currentLayout()
        let metrics = cameraMetrics(for: newLayout)
        let desiredScrollX = metrics.baseOriginX - savedCamera.panX
        let desiredScrollY = metrics.baseOriginY - savedCamera.panY
        scrollX = min(metrics.maxScrollX, max(0.0, desiredScrollX))
        scrollY = min(metrics.maxScrollY, max(0.0, desiredScrollY))
        overscrollX = scrollX - desiredScrollX
        overscrollY = scrollY - desiredScrollY
        recomputeTargetCamera(clampScroll: true)
        return true
    }

    /// Keyboard / assistive picture resize step matching `PictureResizer.tsx` lines 131–139:
    /// `sign = -1` shrinks and `sign = +1` grows by 1px (or 10px when `largeStep == true`) in the current view.
    @discardableResult
    public func nudgeSelectedPicture(sign: Int, largeStep: Bool = false) -> Bool {
        guard sign != 0,
              !isDraggingSelectionOrPhoto,
              document.editing == nil,
              document.extraSelections.isEmpty,
              let sel = document.doc.selection,
              sel.w == 1 && sel.h == 1,
              let cellPath = document.onePath,
              let cell = document.one,
              cell.image >= 0,
              cell.image < document.doc.images.count,
              cell.grid?.folded != true else {
            return false
        }
        let pic = document.doc.images[cell.image]
        let (sourceWidth, sourceHeight) = TreeSheetsPictures.pixels(pic)
        guard sourceWidth > 0 && sourceHeight > 0 else { return false }

        let pathDepth = cellPath.count
        let viewDepth = document.doc.view.count
        let displayScale = TreeSheetsPictures.pictureViewScale(pic, pathDepth: pathDepth, viewDepth: viewDepth)
        let maxScale = TreeSheetsPictures.maximumPictureScale(pic, pathDepth: pathDepth, viewDepth: viewDepth)
        let stepPixels = largeStep ? 10.0 : 1.0
        let factor = 1.0 + Double(sign > 0 ? 1 : -1) * stepPixels * displayScale / Double(sourceWidth)
        let nextScale: Double = (factor <= 0.0)
            ? maxScale
            : min(maxScale, max(1.0 / 16.0, displayScale / factor))
        guard nextScale != displayScale else { return false }
        return commitPhotoResizeInView(at: cellPath, nextScale: nextScale)
    }

    // MARK: - EditCommandOptions Helper (with Soft-Wrapped Visual Lines R032/R033)

    public func makeEditCommandOptions(recursive: Bool = false) -> EditCommandOptions {
        let visualLinesClosure: () -> [WrappedLine]? = { [weak self] in
            guard let self,
                  let editPath = self.document.onePath else {
                return nil
            }
            let layoutRoot = self.currentLayout()
            guard let box = TreeSheetsLayout.box(for: editPath, in: layoutRoot),
                  box.textWidth != nil,
                  !box.lines.isEmpty else {
                return nil
            }
            return box.lines.map { WrappedLine(text: $0.text, start: $0.start) }
        }
        return EditCommandOptions(
            zoomTiny: { [weak self] in
                guard let self else { return }
                self.document.zoomTiny(options: self.configuration.viewOptions)
                self.lastReconciledSelection = self.document.doc.selection
            },
            visualLines: visualLinesClosure,
            shrink: configuration.viewOptions.shrink,
            baseSize: Int(configuration.viewOptions.baseSize.rounded()),
            recursive: recursive,
            thin: configuration.viewOptions.thin,
            width: configuration.defaultColumnWidth
        )
    }
}
