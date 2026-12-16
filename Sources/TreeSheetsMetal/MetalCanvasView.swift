import AppKit
import CoreGraphics
import Foundation
import Metal
import QuartzCore
import TreeSheetsCore

private typealias Picture = TreeSheetsCore.Picture

// MARK: - Internal SwiftUI Bridge Entrypoints (Matched to CanvasBridge.swift)

@MainActor
func makeMetalCanvasNSView(
    document: SheetDocument,
    configuration: CanvasHostConfiguration,
    delegate: MetalCanvasDelegate?
) -> NSView {
    MetalCanvasView(
        frame: NSRect(x: 0, y: 0, width: 800, height: 600),
        document: document,
        configuration: configuration,
        delegate: delegate
    )
}

@MainActor
func updateMetalCanvasNSView(
    _ view: NSView,
    document: SheetDocument,
    configuration: CanvasHostConfiguration,
    delegate: MetalCanvasDelegate?
) {
    guard let canvasView = view as? MetalCanvasView else { return }
    canvasView.applyHostUpdate(document: document, configuration: configuration, delegate: delegate)
}

// MARK: - Weak DisplayLink Target Proxy (Prevents CADisplayLink Retain Cycle)

private final class DisplayLinkTargetProxy: NSObject {
    weak var owner: MetalCanvasView?

    init(owner: MetalCanvasView) {
        self.owner = owner
    }

    @MainActor
    @objc func handleDisplayLink(_ link: CADisplayLink) {
        let ts = link.targetTimestamp > 0 ? link.targetTimestamp : CACurrentMediaTime()
        owner?.stepDisplayLink(at: ts)
    }
}

public struct ExternalDragPayload: Equatable, Sendable {
    public var plainText: String?
    public var htmlFragment: String?
    public var ctsData: Data?
    public var imageData: Data?
    public var imageFormat: PictureFormat?

    public init(
        plainText: String? = nil,
        htmlFragment: String? = nil,
        ctsData: Data? = nil,
        imageData: Data? = nil,
        imageFormat: PictureFormat? = nil
    ) {
        self.plainText = plainText
        self.htmlFragment = htmlFragment
        self.ctsData = ctsData
        self.imageData = imageData
        self.imageFormat = imageFormat
    }

    public var isEmpty: Bool {
        (plainText?.isEmpty ?? true)
            && (htmlFragment?.isEmpty ?? true)
            && (ctsData?.isEmpty ?? true)
            && (imageData?.isEmpty ?? true)
    }
}

// MARK: - MetalCanvasView

@MainActor
public final class MetalCanvasView: NSView, @preconcurrency NSTextInputClient, NSDraggingSource {

    public static let focusActiveCanvasNotification = Notification.Name.treeSheetsFocusActiveCanvas
    public static let structuredPasteboardType = NSPasteboard.PasteboardType("com.treesheets.cts")
    private static var lastInProcessClipboard: StructuredClipboard? = nil
    private static var lastInProcessClipboardChangeCount: Int? = nil
    private static var lastInProcessClipboardMatchesText: Bool = false

    private static let caretBlinkInterval: CFTimeInterval = 0.500
    private static let caretSolidAfterTypingDuration: CFTimeInterval = 0.520

    public let controller: CanvasInteractionController
    public let renderer: TreeSheetsMetalRenderer?
    public weak var delegate: MetalCanvasDelegate?

    public var document: SheetDocument {
        get { controller.document }
        set {
            controller.syncDocumentAndConfiguration(document: newValue, configuration: controller.configuration)
            resetCaretBlinkSolid()
            requestRender()
        }
    }

    public var configuration: CanvasHostConfiguration {
        get { controller.configuration }
        set {
            controller.syncDocumentAndConfiguration(document: controller.document, configuration: newValue)
            updateDisplayLinkState()
            requestRender()
        }
    }

    public private(set) var renderedFrameCount: Int = 0
    public private(set) var caretVisible: Bool = true
    public private(set) var postedAccessibilityNotifications: [NSAccessibility.Notification] = []
    /// Most recent standalone canvas status/error message (e.g. `NoThin()` or `"No text selected."`).
    public private(set) var lastStatusMessage: String? = nil

    private struct AccessibilityObservationKey: Equatable {
        var documentID: String
        var documentRevision: Int
        var documentName: String
        var viewPath: CellPath
        var selection: GridSelection?
        var extraSelections: [GridSelection]
        var isEditing: Bool
        var caret: Caret?
        var imeState: IMECompositionState?
    }

    private var lastAccessibilityKey: AccessibilityObservationKey? = nil
    private var lastAccessibilitySelectionKey: (docID: String, view: CellPath, sel: GridSelection?, extras: [GridSelection])? = nil
    private var lastAccessibilityLabel: String = ""
    private var lastAccessibilityValue: String = ""
    private var lastAccessibilitySelectedRange: NSRange = NSRange(location: NSNotFound, length: 0)

    private var trackingAreaRef: NSTrackingArea? = nil
    private var activeDisplayLink: CADisplayLink? = nil
    private lazy var displayLinkProxy = DisplayLinkTargetProxy(owner: self)

    private var lastCaretBlinkToggleTime: CFTimeInterval = CACurrentMediaTime()
    private var caretSolidUntilTime: CFTimeInterval = 0.0

    private var didInvokeInputClientCallback: Bool = false
    private var currentKeyEvent: NSEvent? = nil
    private var pendingExternalDragOrigin: CGPoint? = nil
    private var lastAppliedRevisionToken: Int = -1
    private var lastAppliedDocumentRevision: Int = -1
    private var lastAppliedSyncGeneration: UInt64 = 0
    private var lastNotifiedHoverSelection: GridSelection? = nil
    private nonisolated(unsafe) var focusObserver: NSObjectProtocol? = nil
    private nonisolated(unsafe) var resignKeyObserver: NSObjectProtocol? = nil
    private nonisolated(unsafe) var resignActiveObserver: NSObjectProtocol? = nil

    // MARK: - Initialization & Deinit

    public init(
        frame frameRect: NSRect = NSRect(x: 0, y: 0, width: 800, height: 600),
        document: SheetDocument = SheetDocument(),
        configuration: CanvasHostConfiguration = CanvasHostConfiguration(),
        delegate: MetalCanvasDelegate? = nil,
        renderer explicitRenderer: TreeSheetsMetalRenderer? = nil
    ) {
        let resolvedRenderer = explicitRenderer ?? (try? TreeSheetsMetalRenderer())
        let initialScale = NSScreen.main?.backingScaleFactor ?? 2.0
        self.renderer = resolvedRenderer
        self.controller = CanvasInteractionController(
            document: document,
            configuration: configuration,
            viewportSize: frameRect.size,
            contentsScale: initialScale
        )
        self.delegate = delegate
        self.lastAppliedRevisionToken = configuration.revisionToken
        self.lastAppliedDocumentRevision = document.revision
        self.lastAppliedSyncGeneration = document.syncGeneration

        super.init(frame: frameRect)

        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .duringViewResize
        registerForDraggedTypes([Self.structuredPasteboardType, .fileURL, .png, .tiff, .string])
        syncBackingLayerMetrics()
        primeInitialAccessibilitySnapshot()

        focusObserver = NotificationCenter.default.addObserver(
            forName: Self.focusActiveCanvasNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      let win = self.window,
                      self.configuration.isFocusedPane else {
                    return
                }
                win.makeFirstResponder(self)
                self.resetCaretBlinkSolid()
                self.updateDisplayLinkState()
                self.requestRender()
            }
        }

        // Match `PictureResizer.tsx:66` & `Canvas.tsx:112` (`window.addEventListener('blur', ...)`):
        // losing window/app focus cleanly cancels any in-flight drag/photo-resize/fold-peek so a missed `mouseUp`
        // (e.g. during screenshot capture or app switching) can never lock subsequent clicks or scrolling.
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, let win = self.window, notification.object as AnyObject? === win else {
                    return
                }
                self.handleWindowOrAppDeactivation()
            }
        }
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWindowOrAppDeactivation()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported; use MetalCanvasView(frame:document:configuration:delegate:)")
    }

    deinit {
        if let obs = focusObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = resignKeyObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = resignActiveObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        activeDisplayLink?.isPaused = true
        activeDisplayLink?.invalidate()
    }

    private func handleWindowOrAppDeactivation() {
        pendingExternalDragOrigin = nil
        var needsRender = false
        if document.endResize() {
            needsRender = true
        }
        if hasMarkedText() {
            inputContext?.discardMarkedText()
            controller.cancelMarkedText()
            needsRender = true
        }
        if controller.cancelActiveDrag(restoreSelection: true) {
            needsRender = true
        }
        if needsRender {
            updateDisplayLinkState()
            requestRender()
        }
    }

    // MARK: - Host Update Entrypoint

    public func applyHostUpdate(
        document nextDocument: SheetDocument,
        configuration nextConfiguration: CanvasHostConfiguration,
        delegate nextDelegate: MetalCanvasDelegate?
    ) {
        self.delegate = nextDelegate
        let prevDoc = controller.document
        let prevConfig = controller.configuration
        let needsUpdate = (prevDoc !== nextDocument)
            || (prevDoc.id != nextDocument.id)
            || (prevConfig != nextConfiguration)
            || (lastAppliedDocumentRevision != nextDocument.revision)
            || (lastAppliedSyncGeneration != nextDocument.syncGeneration)
            || (lastAppliedRevisionToken != nextConfiguration.revisionToken)
            || (controller.lastKnownViewPath != nextDocument.doc.view)

        guard needsUpdate else { return }

        let becameFocusedPane = (!prevConfig.isFocusedPane && nextConfiguration.isFocusedPane)
        let switchedDocument = (prevDoc !== nextDocument) || (prevDoc.id != nextDocument.id)

        controller.syncDocumentAndConfiguration(document: nextDocument, configuration: nextConfiguration)
        lastAppliedRevisionToken = nextConfiguration.revisionToken
        lastAppliedDocumentRevision = nextDocument.revision
        lastAppliedSyncGeneration = nextDocument.syncGeneration
        if switchedDocument || (prevConfig.viewOptions.hoverShadow && !nextConfiguration.viewOptions.hoverShadow) {
            lastNotifiedHoverSelection = nil
        }

        if (becameFocusedPane || switchedDocument) && nextConfiguration.isFocusedPane {
            claimInitialFocusIfAppropriate()
        }

        updateDisplayLinkState()
        requestRender()
    }

    // MARK: - CAMetalLayer & Backing Properties

    override public func makeBackingLayer() -> CALayer {
        let metalLayer = CAMetalLayer()
        metalLayer.device = renderer?.device ?? MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.presentsWithTransaction = false
        let scale = effectiveBackingScale
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(
            width: max(1.0, round(bounds.width * scale)),
            height: max(1.0, round(bounds.height * scale))
        )
        return metalLayer
    }

    public var metalLayer: CAMetalLayer? {
        layer as? CAMetalLayer
    }

    public var effectiveBackingScale: CGFloat {
        max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
    }

    private func syncBackingLayerMetrics() {
        let scale = effectiveBackingScale
        controller.contentsScale = scale
        if bounds.width >= 1.0 && bounds.height >= 1.0 {
            controller.updateViewportSize(bounds.size)
        }
        if let mLayer = layer as? CAMetalLayer {
            if mLayer.device == nil {
                mLayer.device = renderer?.device ?? MTLCreateSystemDefaultDevice()
            }
            mLayer.pixelFormat = .bgra8Unorm
            mLayer.framebufferOnly = true
            mLayer.contentsScale = scale
            let pixelW = max(1.0, round(max(1.0, bounds.width) * scale))
            let pixelH = max(1.0, round(max(1.0, bounds.height) * scale))
            let nextDrawableSize = CGSize(width: pixelW, height: pixelH)
            if mLayer.drawableSize != nextDrawableSize {
                mLayer.drawableSize = nextDrawableSize
            }
        }
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopDisplayLink()
            _ = controller.cancelActiveDrag(restoreSelection: false)
        } else {
            syncBackingLayerMetrics()
            claimInitialFocusIfAppropriate()
            updateDisplayLinkState()
            requestRender()
        }
    }

    /// Claims `window.firstResponder` when this canvas mounts as the focused pane and no dedicated `NSTextView` field editor holds focus.
    private func claimInitialFocusIfAppropriate() {
        guard configuration.isFocusedPane, let win = window else { return }
        if !(win.firstResponder is NSTextView) && win.firstResponder !== self {
            win.makeFirstResponder(self)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.configuration.isFocusedPane,
                  let liveWin = self.window,
                  !(liveWin.firstResponder is NSTextView),
                  liveWin.firstResponder !== self else {
                return
            }
            liveWin.makeFirstResponder(self)
        }
    }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncBackingLayerMetrics()
        requestRender()
    }

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncBackingLayerMetrics()
        requestRender()
    }

    override public func layout() {
        super.layout()
        syncBackingLayerMetrics()
    }

    // MARK: - 120Hz ProMotion On-Demand Rendering & 0% Idle DisplayLink

    public var isDisplayLinkActive: Bool {
        guard let link = activeDisplayLink else { return false }
        return !link.isPaused
    }

    private var shouldBlinkCaret: Bool {
        window != nil && configuration.isFocusedPane && document.editing != nil
    }

    private var shouldRunDisplayLink: Bool {
        guard window != nil else { return false }
        return controller.needsDisplayLink || shouldBlinkCaret
    }

    private func updateDisplayLinkState() {
        if shouldRunDisplayLink {
            if activeDisplayLink == nil {
                let link = self.displayLink(
                    target: displayLinkProxy,
                    selector: #selector(DisplayLinkTargetProxy.handleDisplayLink(_:))
                )
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)
                link.isPaused = false
                activeDisplayLink = link
            } else if activeDisplayLink?.isPaused == true {
                activeDisplayLink?.isPaused = false
            }
        } else {
            stopDisplayLink()
        }
    }

    private func stopDisplayLink() {
        guard let link = activeDisplayLink else { return }
        link.isPaused = true
        link.invalidate()
        activeDisplayLink = nil
    }

    private func resetCaretBlinkSolid(now: CFTimeInterval = CACurrentMediaTime()) {
        caretVisible = true
        lastCaretBlinkToggleTime = now
        caretSolidUntilTime = now + Self.caretSolidAfterTypingDuration
    }

    /// Advances active ProMotion animations and caret blink at `timestamp`.
    public func stepDisplayLink(at timestamp: CFTimeInterval) {
        var needsRender = controller.tickAnimation(at: timestamp)

        if shouldBlinkCaret {
            if timestamp < caretSolidUntilTime {
                if !caretVisible {
                    caretVisible = true
                    needsRender = true
                }
            } else if timestamp - lastCaretBlinkToggleTime >= Self.caretBlinkInterval {
                lastCaretBlinkToggleTime = timestamp
                caretVisible.toggle()
                needsRender = true
            }
        } else if !caretVisible {
            caretVisible = true
        }

        updateDisplayLinkState()
        if needsRender {
            renderNow()
        }
    }

    public func requestRender() {
        syncAccessibilityNotificationsIfNeeded()
        updateDisplayLinkState()
        renderNow()
    }

    /// Replays a non-destructive 120Hz GPU transition preview for `pluginID` right on this canvas
    /// without mutating `document.doc.view`, `document.doc.selection`, dirty state, or undo history.
    @discardableResult
    public func triggerTransitionPreview(
        pluginID: String,
        now: CFTimeInterval = CACurrentMediaTime()
    ) -> Bool {
        syncBackingLayerMetrics()
        let started = controller.triggerTransitionPreview(pluginID: pluginID, now: now)
        updateDisplayLinkState()
        if started {
            renderNow()
        }
        return started
    }

    public func renderNow() {
        syncBackingLayerMetrics()
        guard bounds.width >= 1.0,
              bounds.height >= 1.0,
              let renderer,
              let mLayer = layer as? CAMetalLayer else {
            return
        }
        let effectiveCaretVisible = shouldBlinkCaret ? caretVisible : true
        let scene = controller.buildRenderScene(caretVisible: effectiveCaretVisible)
        guard let drawable = mLayer.nextDrawable() else {
            return
        }
        if let trans = controller.activeHierarchyTransition {
            let plugin = HierarchyTransitionRegistry.shared.plugin(for: trans.pluginID)
            renderer.renderTransition(
                transitionToken: trans.token,
                outgoingScene: trans.outgoingScene,
                incomingScene: scene,
                frame: trans.currentFrame,
                direction: trans.direction,
                plugin: plugin,
                to: drawable
            )
            // Ensure DisplayLink is active immediately if a transition was initiated inside buildRenderScene.
            updateDisplayLinkState()
        } else {
            renderer.invalidateTransitionCache()
            renderer.render(scene: scene, to: drawable)
        }
        renderedFrameCount += 1
        lastAppliedDocumentRevision = document.revision
    }

    /// Renders the exact current interactive scene (including active 120Hz hierarchy transitions,
    /// IME composition underline, caret, stationary photo resize preview, or drag drop indicator)
    /// to an offscreen `CGImage`.
    public func renderOffscreenImage() throws -> CGImage {
        syncBackingLayerMetrics()
        guard let renderer else {
            throw TreeSheetsMetalError.metalDeviceUnavailable
        }
        let effectiveCaretVisible = shouldBlinkCaret ? caretVisible : true
        let scene = controller.buildRenderScene(caretVisible: effectiveCaretVisible)
        if let trans = controller.activeHierarchyTransition {
            let plugin = HierarchyTransitionRegistry.shared.plugin(for: trans.pluginID)
            return try renderer.renderTransitionOffscreen(
                outgoingScene: trans.outgoingScene,
                incomingScene: scene,
                frame: trans.currentFrame,
                direction: trans.direction,
                plugin: plugin
            )
        }
        return try renderer.renderOffscreen(scene: scene)
    }

    // MARK: - Coordinate Conversion Helpers (Unflipped CAMetalLayer <-> Top-Left Document/Camera)

    public func topLeftViewPoint(fromAppKitViewPoint local: NSPoint) -> CGPoint {
        CGPoint(x: local.x, y: bounds.height - local.y)
    }

    public func appKitViewPoint(fromTopLeftViewPoint topLeft: CGPoint) -> NSPoint {
        NSPoint(x: topLeft.x, y: bounds.height - topLeft.y)
    }

    public func topLeftViewPoint(fromWindowPoint windowPoint: NSPoint) -> CGPoint {
        topLeftViewPoint(fromAppKitViewPoint: convert(windowPoint, from: nil))
    }

    public func topLeftViewPoint(for event: NSEvent) -> CGPoint {
        topLeftViewPoint(fromWindowPoint: event.locationInWindow)
    }

    public func windowPoint(fromTopLeftViewPoint topLeft: CGPoint) -> NSPoint {
        convert(appKitViewPoint(fromTopLeftViewPoint: topLeft), to: nil)
    }

    public func windowPoint(forDocumentPoint documentPoint: CGPoint) -> NSPoint {
        windowPoint(fromTopLeftViewPoint: controller.presentedCamera.documentToScreen(documentPoint))
    }

    public func appKitViewRect(fromTopLeftViewRect topLeftRect: CGRect) -> NSRect {
        NSRect(
            x: topLeftRect.origin.x,
            y: bounds.height - topLeftRect.origin.y - topLeftRect.size.height,
            width: topLeftRect.size.width,
            height: topLeftRect.size.height
        )
    }

    /// Converts a document-space rectangle through `controller.presentedCamera` into top-left
    /// macOS screen coordinates (`primaryScreen.frame.maxY - cocoaMaxY`), matching C++ wxWidgets
    /// `ClientToScreen` (`upstream/src/treesheets_impl.h:666-678`).
    public func topLeftScreenRect(forDocumentRect documentRect: CGRect) -> CGRect {
        let topLeftViewRect = controller.presentedCamera.documentToScreen(documentRect)
        guard let window else {
            return topLeftViewRect
        }
        let localAppKitRect = appKitViewRect(fromTopLeftViewRect: topLeftViewRect)
        let winRect = convert(localAppKitRect, to: nil)
        let cocoaScreenRect = window.convertToScreen(winRect)
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? window.screen?.frame.maxY
        guard let primaryMaxY else {
            return CGRect(
                x: cocoaScreenRect.minX,
                y: topLeftViewRect.origin.y,
                width: topLeftViewRect.width,
                height: topLeftViewRect.height
            )
        }
        return CGRect(
            x: cocoaScreenRect.minX,
            y: primaryMaxY - cocoaScreenRect.maxY,
            width: topLeftViewRect.width,
            height: topLeftViewRect.height
        )
    }

    // MARK: - First Responder & Tracking Area

    override public var acceptsFirstResponder: Bool {
        true
    }

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override public func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            resetCaretBlinkSolid()
            updateDisplayLinkState()
            requestRender()
        }
        return accepted
    }

    override public func resignFirstResponder() -> Bool {
        pendingExternalDragOrigin = nil
        _ = document.endResize()
        if hasMarkedText() {
            inputContext?.discardMarkedText()
            controller.cancelMarkedText()
        }
        _ = controller.cancelActiveDrag(restoreSelection: true)
        let resigned = super.resignFirstResponder()
        updateDisplayLinkState()
        requestRender()
        return resigned
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private func refreshCursor(
        at topLeftPoint: CGPoint,
        modifiers: NSEvent.ModifierFlags = NSEvent.modifierFlags
    ) {
        let resolved = controller.cursor(at: topLeftPoint, modifiers: modifiers, isSpacePressed: false)
        resolved.set()
    }

    override public func cursorUpdate(with event: NSEvent) {
        let pt = topLeftViewPoint(for: event)
        refreshCursor(at: pt, modifiers: event.modifierFlags)
    }

    private func notifyHoverIfNeeded() {
        // `upstream/src/tscanvas.h:102-104`, `tsframe.h:2431-2462`:
        // notify live hover status bar preview only when entering a different non-thin cell
        // (never thrashing within the same cell, and leaving status bar untouched over thin borders).
        let nextHoverSel = controller.hoveredSelection
        if let sel = nextHoverSel, !sel.isThin {
            if sel != lastNotifiedHoverSelection {
                lastNotifiedHoverSelection = sel
                delegate?.canvas(document, didHoverSelection: sel)
            }
        } else if nextHoverSel == nil, lastNotifiedHoverSelection != nil {
            lastNotifiedHoverSelection = nil
            delegate?.canvas(document, didHoverSelection: nil)
        }
    }

    override public func mouseMoved(with event: NSEvent) {
        let pt = topLeftViewPoint(for: event)
        let hadBadgeHover = controller.hasBadgeHover
        let changed = controller.updateHover(at: pt)
        let nextTooltip = controller.tooltip(at: pt)
        if self.toolTip != nextTooltip {
            self.toolTip = nextTooltip
        }
        refreshCursor(at: pt, modifiers: event.modifierFlags)
        notifyHoverIfNeeded()
        // `upstream/src/document.h:1746-1752`: badge hover highlights repaint even when `hoverShadow` is off.
        if changed && (configuration.viewOptions.hoverShadow || controller.dragIndicator != nil || hadBadgeHover || controller.hasBadgeHover) {
            requestRender()
        }
    }

    override public func mouseExited(with event: NSEvent) {
        if self.toolTip != nil {
            self.toolTip = nil
        }
        if lastNotifiedHoverSelection != nil {
            lastNotifiedHoverSelection = nil
            delegate?.canvas(document, didHoverSelection: nil)
        }
        let hadBadgeHover = controller.hasBadgeHover
        if controller.clearHover() && (configuration.viewOptions.hoverShadow || controller.dragIndicator != nil || hadBadgeHover) {
            requestRender()
        }
        NSCursor.arrow.set()
    }

    // MARK: - Mouse & Trackpad Interaction

    override public func mouseDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // On macOS, `Control + Left-Click` is the standard secondary-click context-menu gesture (`⌘ + Control + Left-Click`
        // opens the Quick Tag Popup Menu). Route unmodified / `⌘`-modified `Control + Left-Click` to `super.mouseDown`
        // so AppKit invokes `menu(for: event)` naturally (`upstream/src/tscanvas.h:239-248` `__WXMAC__` parity).
        if flags.contains(.control) && !flags.contains(.option) && !flags.contains(.shift) && event.clickCount == 1 {
            super.mouseDown(with: event)
            return
        }

        window?.makeFirstResponder(self)
        delegate?.canvasDidActivate(document)
        if lastNotifiedHoverSelection != nil {
            lastNotifiedHoverSelection = nil
            delegate?.canvas(document, didHoverSelection: nil)
        }

        let pt = topLeftViewPoint(for: event)
        // `upstream/src/tscanvas.h:88-90, 207-218`: `⌥⇧+Drag` (`Alt+Shift+Drag`) initiates external drag-out
        // (`A_DRAGANDDROP`) of the current selection without altering it.
        if flags.contains(.option) && flags.contains(.shift) && !flags.contains(.command) && event.clickCount == 1 {
            pendingExternalDragOrigin = pt
            refreshCursor(at: pt, modifiers: event.modifierFlags)
            requestRender()
            return
        }
        pendingExternalDragOrigin = nil

        let outcome = controller.handlePointerDown(
            at: pt,
            modifiers: event.modifierFlags,
            clickCount: event.clickCount,
            isSpacePressed: false,
            timestamp: event.timestamp
        )
        refreshCursor(at: pt)
        resetCaretBlinkSolid()

        switch outcome {
        case .requestedCommand(let cmdID):
            delegate?.canvasDidMutateDocument(document)
            delegate?.canvas(document, didRequestCommand: cmdID, recursive: false)
        case .openedExternalLink(let url):
            delegate?.canvasDidMutateDocument(document)
            delegate?.canvas(document, didOpenExternalLink: url)
        case .changedSelection, .toggledCheckbox, .openedInternalLink, .updatedInlineCaret, .startedFoldPeek:
            delegate?.canvasDidMutateDocument(document)
        case .none, .startedPan, .startedPhotoResize, .startedColumnDividerOrClick:
            break
        }

        requestRender()
    }

    override public func mouseDragged(with event: NSEvent) {
        let pt = topLeftViewPoint(for: event)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.option) && flags.contains(.shift) && !flags.contains(.command) {
            let origin = pendingExternalDragOrigin ?? pt
            let dist = hypot(Double(pt.x - origin.x), Double(pt.y - origin.y))
            if pendingExternalDragOrigin == nil || dist >= 3.0 {
                pendingExternalDragOrigin = nil
                _ = controller.cancelActiveDrag(restoreSelection: true)
                if beginExternalDragOutSession(with: event) {
                    requestRender()
                    return
                }
            }
            return
        }
        pendingExternalDragOrigin = nil
        let changed = controller.handlePointerDragged(at: pt)
        refreshCursor(at: pt)
        updateDisplayLinkState()
        if changed {
            requestRender()
        }
    }

    override public func mouseUp(with event: NSEvent) {
        if pendingExternalDragOrigin != nil {
            pendingExternalDragOrigin = nil
            requestRender()
            return
        }
        let pt = topLeftViewPoint(for: event)
        let outcome = controller.handlePointerUp(at: pt, timestamp: event.timestamp)
        refreshCursor(at: pt)
        resetCaretBlinkSolid()
        updateDisplayLinkState()

        switch outcome {
        case .openedExternalLink(let url):
            delegate?.canvasDidMutateDocument(document)
            delegate?.canvas(document, didOpenExternalLink: url)
        case .committedPhotoResize,
             .committedColumnResize,
             .toggledMultiSelection,
             .beganInlineEdit,
             .openedInternalLink,
             .finishedSelection:
            delegate?.canvasDidMutateDocument(document)
        case .finishedFoldPeek:
            delegate?.canvasDidMutateDocument(document)
        case .committedCellDrag(let mutated):
            if mutated {
                delegate?.canvasDidMutateDocument(document)
            }
        case .none:
            break
        }

        requestRender()
    }

    /// Handles macOS 5-button mouse navigation side buttons (`buttonNumber == 3` -> `VIEWBACK`,
    /// `buttonNumber == 4` -> `VIEWFORWARD`). Returns `true` when handled as view-history navigation,
    /// leaving middle mouse button (`buttonNumber == 2`) for canvas panning.
    @discardableResult
    public func handleNavigationButton(_ buttonNumber: Int) -> Bool {
        switch buttonNumber {
        case 3:
            window?.makeFirstResponder(self)
            delegate?.canvasDidActivate(document)
            dispatchOrExecuteEditCommand("VIEWBACK", recursive: false)
            return true
        case 4:
            window?.makeFirstResponder(self)
            delegate?.canvasDidActivate(document)
            dispatchOrExecuteEditCommand("VIEWFORWARD", recursive: false)
            return true
        default:
            return false
        }
    }

    /// Handles macOS horizontal swipe gestures (`deltaX > 0` -> `VIEWBACK`, `deltaX < 0` -> `VIEWFORWARD`).
    /// Returns `true` when a view-history navigation command was dispatched.
    @discardableResult
    public func handleHorizontalSwipe(deltaX: CGFloat) -> Bool {
        if deltaX > 0 {
            window?.makeFirstResponder(self)
            delegate?.canvasDidActivate(document)
            dispatchOrExecuteEditCommand("VIEWBACK", recursive: false)
            return true
        } else if deltaX < 0 {
            window?.makeFirstResponder(self)
            delegate?.canvasDidActivate(document)
            dispatchOrExecuteEditCommand("VIEWFORWARD", recursive: false)
            return true
        }
        return false
    }

    override public func otherMouseDown(with event: NSEvent) {
        if handleNavigationButton(event.buttonNumber) {
            return
        }
        window?.makeFirstResponder(self)
        delegate?.canvasDidActivate(document)
        let pt = topLeftViewPoint(for: event)
        controller.beginMiddlePan(at: pt)
        refreshCursor(at: pt)
    }

    override public func otherMouseDragged(with event: NSEvent) {
        guard event.buttonNumber != 3 && event.buttonNumber != 4, controller.isPanning else {
            return
        }
        let pt = topLeftViewPoint(for: event)
        if controller.handlePointerDragged(at: pt) {
            refreshCursor(at: pt)
            requestRender()
        }
    }

    override public func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber != 3 && event.buttonNumber != 4, controller.isPanning else {
            return
        }
        let pt = topLeftViewPoint(for: event)
        _ = controller.handlePointerUp(at: pt, timestamp: event.timestamp)
        refreshCursor(at: pt)
        requestRender()
    }

    override public func swipe(with event: NSEvent) {
        if !handleHorizontalSwipe(deltaX: event.deltaX) {
            super.swipe(with: event)
        }
    }

    override public func scrollWheel(with event: NSEvent) {
        let pt = topLeftViewPoint(for: event)
        let outcome = controller.handleScrollWheel(
            deltaX: Double(event.scrollingDeltaX),
            deltaY: Double(event.scrollingDeltaY),
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            modifiers: event.modifierFlags,
            at: pt
        )
        let wheelStatus = controller.lastWheelStatusMessage
        if outcome == .none {
            if let wheelStatus, !wheelStatus.isEmpty {
                delegate?.canvas(document, didReportStatus: wheelStatus)
            }
            return
        }
        if outcome == .panned {
            // `upstream/src/tscanvas.h:391-394` (`CursorScroll`): cells moved beneath a stationary pointer,
            // so immediately refresh tooltip, Hover Status Bar (`Edited`/`Width`/`Size`), and cursor shape.
            let nextTooltip = controller.tooltip(at: pt)
            if self.toolTip != nextTooltip {
                self.toolTip = nextTooltip
            }
            notifyHoverIfNeeded()
            refreshCursor(at: pt, modifiers: event.modifierFlags)
        } else {
            delegate?.canvasDidActivate(document)
            if case .adjustedFontSize(let steps) = outcome {
                let cmdID = steps > 0 ? "INCFONTSIZE" : "DECFONTSIZE"
                for _ in 0..<abs(steps) {
                    delegate?.canvas(document, didRequestCommand: cmdID, recursive: false)
                }
            }
            if let wheelStatus, !wheelStatus.isEmpty {
                delegate?.canvas(document, didReportStatus: wheelStatus)
            }
            delegate?.canvasDidMutateDocument(document)
        }
        updateDisplayLinkState()
        requestRender()
    }

    override public func magnify(with event: NSEvent) {
        let pt = topLeftViewPoint(for: event)
        if event.phase.contains(.began) {
            delegate?.canvasDidActivate(document)
        }
        let didZoom = controller.handleMagnify(
            magnification: Double(event.magnification),
            at: pt,
            phase: event.phase
        )
        if let pinchStatus = controller.lastWheelStatusMessage, !pinchStatus.isEmpty {
            delegate?.canvas(document, didReportStatus: pinchStatus)
        }
        if didZoom {
            delegate?.canvasDidMutateDocument(document)
            updateDisplayLinkState()
            requestRender()
        }
    }

    override public func flagsChanged(with event: NSEvent) {
        if controller.handleModifierFlagsChanged(event.modifierFlags) {
            delegate?.canvasDidMutateDocument(document)
            updateDisplayLinkState()
            requestRender()
        }
        if let win = window {
            let mouseInWin = win.mouseLocationOutsideOfEventStream
            let pt = topLeftViewPoint(fromWindowPoint: mouseInWin)
            if bounds.contains(convert(mouseInWin, from: nil)) {
                refreshCursor(at: pt, modifiers: event.modifierFlags)
            }
        }
    }

    // MARK: - Keyboard Routing & Native macOS IME (NSTextInputClient)

    override public func keyDown(with event: NSEvent) {
        currentKeyEvent = event
        defer { currentKeyEvent = nil }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasCmd = flags.contains(.command)
        let hasCtrl = flags.contains(.control)
        let hasOpt = flags.contains(.option)
        let hasShift = flags.contains(.shift)

        // 1. Escape during active photo resize or mouse drag cancels immediately with zero mutation!
        if event.keyCode == 53 && !hasMarkedText() {
            if controller.cancelActiveDrag(restoreSelection: true) {
                updateDisplayLinkState()
                requestRender()
                return
            }
        }

        // 2. When IME marked text is active, give macOS Pinyin/Japanese inputContext full control
        // over candidate selection, arrows, space, numbers, backspace, return, and escape!
        if hasMarkedText() {
            didInvokeInputClientCallback = false
            let handled = inputContext?.handleEvent(event) ?? false
            if event.keyCode == 53 && hasMarkedText() {
                // Fallback if offscreen/headless test sent Escape without active system IME session
                inputContext?.discardMarkedText()
                controller.cancelMarkedText()
                resetCaretBlinkSolid()
                requestRender()
                return
            }
            if !handled && !didInvokeInputClientCallback {
                interpretKeyEvents([event])
            }
            return
        }

        // 3. Command / Control / Function-key shortcuts
        if handleExplicitShortcut(
            event: event,
            hasCmd: hasCmd,
            hasCtrl: hasCtrl,
            hasOpt: hasOpt,
            hasShift: hasShift
        ) {
            return
        }

        // 4. Route through NSTextInputContext so macOS Chinese Pinyin, Japanese Kana, Dead Keys,
        // Emoji picker, Spacebar typing (`main.tsx:100`), and NSStandardKeyBindingResponding (`doCommand(by:)`) all work natively!
        didInvokeInputClientCallback = false
        let handledByInputContext = inputContext?.handleEvent(event) ?? false
        if !handledByInputContext && !didInvokeInputClientCallback {
            interpretKeyEvents([event])
        }
    }

    private func handleExplicitShortcut(
        event: NSEvent,
        hasCmd: Bool,
        hasCtrl: Bool,
        hasOpt: Bool,
        hasShift: Bool
    ) -> Bool {
        // On macOS, both `⌘` (`Command`) and `⌃` (`Control`) map to TreeSheets' `CTRL` accelerator (`menus.ts:50`, `tutorial-zh.cts`).
        let hasPrimaryMod = hasCmd || hasCtrl
        let isEditing = (document.editing != nil)

        // 1. Function keys, Home/End, PageUp/PageDown (`Fn+Up/Down` on MacBooks), Insert & Word-Delete
        switch event.keyCode {
        case 122: // F1: Help / Operation Reference
            let cmdID = (hasPrimaryMod && hasOpt) ? "HELP_OP_REF" : "HELP"
            delegate?.canvas(document, didRequestCommand: cmdID, recursive: false)
            return true
        case 120: // F2: `ENTERCELL_JUMPTOEND` (enter inline editing at end, or commit & step down if already editing)
            if !hasPrimaryMod && !hasOpt && !hasShift {
                executeEditCommand("ENTERCELL_JUMPTOEND")
                return true
            }
        case 99: // F3: Find Next / Previous / Next Filter Match
            if hasPrimaryMod {
                delegate?.canvas(document, didRequestCommand: "FILTERMATCHNEXT", recursive: false)
            } else {
                delegate?.canvas(document, didRequestCommand: hasShift ? "SEARCHPREV" : "SEARCHNEXT", recursive: false)
            }
            return true
        case 118: // F4: Open File
            if !hasPrimaryMod && !hasOpt && !hasShift {
                delegate?.canvas(document, didRequestCommand: "BROWSEF", recursive: false)
                return true
            }
        case 96: // F5: Open Link / Execute Program (`⌘⌥F5`)
            if hasPrimaryMod && hasOpt {
                executeEditCommand("EXECUTE", recursive: false)
            } else {
                delegate?.canvas(document, didRequestCommand: "BROWSE", recursive: false)
            }
            return true
        case 97: // F6: Jump to next/previous cell with matching title
            executeEditCommand(hasShift ? "LINKREV" : "LINK", recursive: false)
            return true
        case 98: // F7: Jump to next/previous cell with matching image
            executeEditCommand(hasShift ? "LINKIMGREV" : "LINKIMG", recursive: false)
            return true
        case 100: // F8: Hierarchy Swap
            executeEditCommand("HSWAP", recursive: hasShift)
            return true
        case 101: // F9: Wrap in new parent (`SHIFT+ALT+F9` opens cell colors)
            if hasShift && hasOpt && !hasPrimaryMod {
                delegate?.canvas(document, didRequestCommand: "OPENCELLCOLOR", recursive: false)
                return true
            }
            if !hasPrimaryMod && !hasOpt {
                executeEditCommand("WRAP", recursive: hasShift)
                return true
            }
        case 109: // F10 / Cmd+F10 / Ctrl+F10: Fold / Fold All / Unfold All (`SHIFT+ALT+F10` opens text colors)
            if hasShift && hasOpt && !hasPrimaryMod {
                delegate?.canvas(document, didRequestCommand: "OPENTEXTCOLOR", recursive: false)
                return true
            }
            if hasPrimaryMod && hasOpt {
                executeEditCommand("UNFOLDALL", recursive: false)
                return true
            }
            let cmdID = hasShift ? "FOLDALL" : "FOLD"
            executeEditCommand(cmdID, recursive: hasShift)
            return true
        case 103: // F11: `SHIFT+ALT+F11` opens border colors; `⌘F11` toggles fullscreen
            if hasShift && hasOpt && !hasPrimaryMod {
                delegate?.canvas(document, didRequestCommand: "OPENBORDCOLOR", recursive: false)
                return true
            }
            if hasPrimaryMod && !hasOpt && !hasShift {
                delegate?.canvas(document, didRequestCommand: "FULLSCREEN", recursive: false)
                return true
            }
        case 111: // F12: `SHIFT+ALT+F12` opens image dropdown; `⌘F12` toggles scaled presentation view
            if hasShift && hasOpt && !hasPrimaryMod {
                delegate?.canvas(document, didRequestCommand: "OPENIMGDROPDOWN", recursive: false)
                return true
            }
            if hasPrimaryMod && !hasOpt && !hasShift {
                delegate?.canvas(document, didRequestCommand: "SCALED", recursive: false)
                return true
            }
        case 114: // Insert / Help key: Enter/Create Subgrid
            if !isEditing {
                dispatchOrExecuteEditCommand("ENTERGRID", recursive: false)
                return true
            }
        case 116: // PageUp (`Fn+Up` on MacBook keyboards)
            if hasPrimaryMod {
                if hasOpt {
                    executeEditCommand("INCWIDTHNH")
                } else if hasShift {
                    executeEditCommand("INCSIZENH")
                } else {
                    _ = controller.zoomSteps(at: CGPoint(x: bounds.midX, y: bounds.midY), steps: 1, animated: true)
                    notifyDocumentMutatedAndRender()
                }
                return true
            }
            if hasOpt {
                executeEditCommand("INCWIDTH")
                return true
            }
            if hasShift {
                executeEditCommand("INCSIZE")
                return true
            }
            _ = scrollCanvasCommand("AUP")
            return true
        case 121: // PageDown (`Fn+Down` on MacBook keyboards)
            if hasPrimaryMod {
                if hasOpt {
                    executeEditCommand("DECWIDTHNH")
                } else if hasShift {
                    executeEditCommand("DECSIZENH")
                } else {
                    _ = controller.zoomSteps(at: CGPoint(x: bounds.midX, y: bounds.midY), steps: -1, animated: true)
                    notifyDocumentMutatedAndRender()
                }
                return true
            }
            if hasOpt {
                executeEditCommand("DECWIDTH")
                return true
            }
            if hasShift {
                executeEditCommand("DECSIZE")
                return true
            }
            _ = scrollCanvasCommand("ADOWN")
            return true
        case 115: // Home
            if hasPrimaryMod {
                executeEditCommand(hasShift ? "SHOME" : "CHOME")
                return true
            }
            if !hasOpt {
                executeEditCommand(hasShift ? "SHOME" : "HOME")
                return true
            }
        case 119: // End
            if hasPrimaryMod {
                executeEditCommand(hasShift ? "SEND" : "CEND")
                return true
            }
            if !hasOpt {
                executeEditCommand(hasShift ? "SEND" : "END")
                return true
            }
        case 51 where hasPrimaryMod || hasOpt: // Cmd/Ctrl/Option + Backspace (`BACKSPACE_WORD`: no-op in grid mode per `edit-commands.ts:245-246`)
            executeEditCommand("BACKSPACE_WORD")
            return true
        case 117 where hasPrimaryMod || hasOpt: // Cmd/Ctrl/Option + ForwardDelete (`DELETE_WORD`: no-op in grid mode per `navigation.test.ts:70`)
            executeEditCommand("DELETE_WORD")
            return true
        case 117 where hasShift && !hasPrimaryMod && !hasOpt && !isEditing: // Shift + ForwardDelete -> `DELGRID`
            executeEditCommand("DELGRID")
            return true
        default:
            break
        }

        // 2. Return / Enter (`ENTERCELL`, `PROGRESSCELL`, `ENTERCELL_JUMPTOSTART`, `SPLITCELL`, `ENTERGRID`, `ENTERGRIDN`)
        if event.keyCode == 36 || event.keyCode == 76 {
            if hasPrimaryMod && hasShift && !hasOpt {
                if let delegate {
                    delegate.canvas(document, didRequestCommand: "ENTERGRIDN", recursive: false)
                } else {
                    executeEditCommand("ENTERGRID", recursive: false)
                }
                return true
            }
            if !hasPrimaryMod && hasOpt && hasShift {
                executeEditCommand("SPLITCELL", recursive: false)
                return true
            }
            if !hasPrimaryMod && !hasOpt && hasShift {
                dispatchOrExecuteEditCommand("ENTERGRID", recursive: false)
                return true
            }
            if hasPrimaryMod && !hasOpt && !hasShift {
                executeEditCommand("PROGRESSCELL", recursive: false)
                return true
            }
            if !hasPrimaryMod && hasOpt && !hasShift {
                executeEditCommand("ENTERCELL_JUMPTOSTART", recursive: false)
                return true
            }
            if !hasPrimaryMod && !hasOpt && !hasShift {
                executeEditCommand("ENTERCELL", recursive: false)
                return true
            }
        }

        // 3. Control + Tab / Control + Shift + Tab -> `NEXTFILE` / `PREVFILE` (`tsframe.h:704-707`)
        if hasCtrl && !hasCmd && !hasOpt && event.keyCode == 48 {
            delegate?.canvas(document, didRequestCommand: hasShift ? "PREVFILE" : "NEXTFILE", recursive: false)
            return true
        }

        // 4. `⌘` / `⌃` + Arrow keys (`tsframe.h:272-278, 343-359, 373-379` & `tutorial-zh.cts` Step 12 1:1 parity):
        //    - Grid mode: `MLEFT`/`MRIGHT`/`MUP`/`MDOWN` (moves cells), `SCLEFT`/`SCRIGHT`/`SCUP`/`SCDOWN` (with Shift, extends to grid edge),
        //      and `⌘/⌃+⌥+Up/Down` -> `INCWIDTHNH`/`DECWIDTHNH` (Mac extra accelerator from `tsframe.h:272-278`).
        //    - Inline edit mode: `MLEFT`/`MRIGHT` (word jump), `SCLEFT`/`SCRIGHT` (word select), `MUP`/`MDOWN`/`SCUP`/`SCDOWN` (visual line).
        if hasPrimaryMod {
            switch event.keyCode {
            case 123: // Cmd/Ctrl + Left (or Cmd/Ctrl + Option [+ Shift] + Left to nudge selected picture width)
                if hasOpt && !isEditing && controller.nudgeSelectedPicture(sign: -1, largeStep: hasShift) {
                    notifyDocumentMutatedAndRender()
                } else {
                    executeEditCommand(hasShift ? "SCLEFT" : "MLEFT")
                }
                return true
            case 124: // Cmd/Ctrl + Right (or Cmd/Ctrl + Option [+ Shift] + Right to nudge selected picture width)
                if hasOpt && !isEditing && controller.nudgeSelectedPicture(sign: 1, largeStep: hasShift) {
                    notifyDocumentMutatedAndRender()
                } else {
                    executeEditCommand(hasShift ? "SCRIGHT" : "MRIGHT")
                }
                return true
            case 126: // Cmd/Ctrl + Up
                if hasOpt && !isEditing {
                    executeEditCommand("INCWIDTHNH")
                } else {
                    executeEditCommand(hasShift ? "SCUP" : "MUP")
                }
                return true
            case 125: // Cmd/Ctrl + Down
                if hasOpt && !isEditing {
                    executeEditCommand("DECWIDTHNH")
                } else {
                    executeEditCommand(hasShift ? "SCDOWN" : "MDOWN")
                }
                return true
            default:
                break
            }
        }

        // 5. Direct keyCode handling for Escape, Tab, Backspace, ForwardDelete, and plain / Shift / Option Arrow keys when not in IME composition
        if !hasPrimaryMod {
            switch event.keyCode {
            case 53: // Escape
                handleEscapeCommand()
                return true
            case 48 where !hasOpt: // Tab / Shift+Tab
                executeEditCommand(hasShift ? "PREV" : "NEXT")
                return true
            case 51 where !hasOpt: // Backspace
                executeEditCommand("BACKSPACE")
                return true
            case 117 where !hasOpt && !hasShift: // ForwardDelete
                executeEditCommand("DELETE")
                return true
            case 123: // Left / Shift+Left / Option+Left
                if hasOpt {
                    if isEditing {
                        executeEditCommand(hasShift ? "SCLEFT" : "MLEFT")
                    } else if !hasShift {
                        _ = scrollCanvasCommand("ALEFT")
                    }
                } else {
                    executeEditCommand(hasShift ? "SLEFT" : "LEFT")
                }
                return true
            case 124: // Right / Shift+Right / Option+Right
                if hasOpt {
                    if isEditing {
                        executeEditCommand(hasShift ? "SCRIGHT" : "MRIGHT")
                    } else if !hasShift {
                        _ = scrollCanvasCommand("ARIGHT")
                    }
                } else {
                    executeEditCommand(hasShift ? "SRIGHT" : "RIGHT")
                }
                return true
            case 126: // Up / Shift+Up / Option+Up / Option+Shift+Up
                if hasOpt {
                    if hasShift && !isEditing {
                        // `tsframe.h:268`: `ALT+SHIFT+UP` extra accelerator -> `INCWIDTH`
                        executeEditCommand("INCWIDTH")
                    } else if !hasShift {
                        _ = scrollCanvasCommand("AUP")
                    }
                } else {
                    executeEditCommand(hasShift ? "SUP" : "UP")
                }
                return true
            case 125: // Down / Shift+Down / Option+Down / Option+Shift+Down
                if hasOpt {
                    if hasShift && !isEditing {
                        // `tsframe.h:269`: `ALT+SHIFT+DOWN` extra accelerator -> `DECWIDTH`
                        executeEditCommand("DECWIDTH")
                    } else if !hasShift {
                        _ = scrollCanvasCommand("ADOWN")
                    }
                } else {
                    executeEditCommand(hasShift ? "SDOWN" : "DOWN")
                }
                return true
            default:
                break
            }
        }

        // Control + Command + G -> ENTERGRID
        if hasCmd && hasCtrl,
           let gKey = Self.canonicalShortcutKey(for: event),
           gKey == "g" {
            dispatchOrExecuteEditCommand("ENTERGRID", recursive: hasShift)
            return true
        }

        // `SHIFT+ALT+C/T/B/I` (`tsframe.h:442-444, 494`): `LASTCELLCOLOR`, `LASTTEXTCOLOR`, `LASTBORDCOLOR`, `LASTIMAGE`
        // Must execute cleanly without falling through to `interpretKeyEvents` (which would type `"Ç"`, `"ˇ"`, `"ı"`, `"ˆ"`).
        if !hasPrimaryMod && hasOpt && hasShift,
           let optShiftKey = Self.canonicalShortcutKey(for: event) {
            switch optShiftKey {
            case "c":
                delegate?.canvas(document, didRequestCommand: "LASTCELLCOLOR", recursive: false)
                requestRender()
                return true
            case "t":
                delegate?.canvas(document, didRequestCommand: "LASTTEXTCOLOR", recursive: false)
                requestRender()
                return true
            case "b":
                delegate?.canvas(document, didRequestCommand: "LASTBORDCOLOR", recursive: false)
                requestRender()
                return true
            case "i":
                if let delegate, delegate.handlesCanvasCommands {
                    delegate.canvas(document, didRequestCommand: "LASTIMAGE", recursive: false)
                    requestRender()
                } else {
                    document.repeatLastPicture()
                    notifyDocumentMutatedAndRender()
                }
                return true
            default:
                break
            }
        }

        guard hasCmd else { return false }

        guard let key = Self.canonicalShortcutKey(for: event), !key.isEmpty else {
            return false
        }

        switch key {
        case "z":
            guard !hasOpt else { return false }
            if hasShift {
                document.redo()
            } else {
                document.undo()
            }
            controller.revealSelection(animated: true)
            resetCaretBlinkSolid()
            notifyDocumentMutatedAndRender()
            return true

        case "y":
            guard !hasOpt else { return false }
            if hasShift {
                executeEditCommand("ALIGNTOP")
            } else {
                document.redo()
                controller.revealSelection(animated: true)
                resetCaretBlinkSolid()
                notifyDocumentMutatedAndRender()
            }
            return true

        case "x":
            if hasShift && !hasOpt {
                if let delegate, delegate.handlesCanvasCommands {
                    delegate.canvas(document, didRequestCommand: "TOGGLECHECK", recursive: false)
                    resetCaretBlinkSolid()
                    requestRender()
                } else {
                    executeEditCommand("TOGGLECHECK")
                }
                return true
            }
            guard !hasOpt && !hasShift else { return false }
            if let delegate, delegate.handlesCanvasCommands {
                delegate.canvas(document, didRequestCommand: "CUT", recursive: false)
                controller.revealSelection(animated: true)
                resetCaretBlinkSolid()
                requestRender()
            } else {
                cutToPasteboard()
            }
            return true

        case "c":
            if hasShift && !hasOpt {
                if let delegate, delegate.handlesCanvasCommands {
                    delegate.canvas(document, didRequestCommand: "RESETCOLOR", recursive: false)
                    resetCaretBlinkSolid()
                    requestRender()
                } else {
                    executeEditCommand("RESETCOLOR")
                }
                return true
            }
            if hasOpt && !hasShift {
                if let delegate, delegate.handlesCanvasCommands {
                    delegate.canvas(document, didRequestCommand: "COPYWI", recursive: false)
                } else {
                    copyToPasteboard(mode: .withImages)
                }
                return true
            }
            guard !hasOpt && !hasShift else { return false }
            if let delegate, delegate.handlesCanvasCommands {
                delegate.canvas(document, didRequestCommand: "COPY", recursive: false)
            } else {
                copyToPasteboard(mode: .normal)
            }
            return true

        case "v":
            if hasShift && !hasOpt {
                if let delegate, delegate.handlesCanvasCommands {
                    delegate.canvas(document, didRequestCommand: "PASTESTYLE", recursive: false)
                    resetCaretBlinkSolid()
                    requestRender()
                } else {
                    pasteFromPasteboard(styleOnly: true, forceTable: false)
                }
                return true
            }
            if hasOpt && !hasShift {
                if let delegate, delegate.handlesCanvasCommands {
                    delegate.canvas(document, didRequestCommand: "PASTETSV", recursive: false)
                    controller.revealSelection(animated: true)
                    resetCaretBlinkSolid()
                    requestRender()
                } else {
                    pasteFromPasteboard(styleOnly: false, forceTable: true)
                }
                return true
            }
            guard !hasOpt && !hasShift else { return false }
            if let delegate, delegate.handlesCanvasCommands {
                delegate.canvas(document, didRequestCommand: "PASTE", recursive: false)
                controller.revealSelection(animated: true)
                resetCaretBlinkSolid()
                requestRender()
            } else {
                pasteFromPasteboard(styleOnly: false, forceTable: false)
            }
            return true

        case "a":
            if hasShift && !hasOpt {
                executeEditCommand("SCOLS")
            } else if hasOpt && !hasShift {
                dispatchOrExecuteEditCommand("MARKVARD")
            } else if !hasOpt {
                executeEditCommand("SELECTALL")
            } else {
                return false
            }
            return true

        case "b":
            if hasShift && !hasOpt {
                executeEditCommand("SROWS")
            } else if !hasOpt {
                executeEditCommand("BOLD", recursive: false)
            } else {
                return false
            }
            return true

        case "d":
            if hasShift && !hasOpt {
                executeEditCommand("ALIGNAUTO")
                return true
            }
            if hasOpt && !hasShift {
                dispatchOrExecuteEditCommand("MARKDATA")
                return true
            }
            return false

        case "i":
            if hasOpt && !hasShift {
                delegate?.canvas(document, didRequestCommand: "FORMAT", recursive: false)
                return true
            }
            guard !hasOpt else { return false }
            executeEditCommand("ITALIC", recursive: hasShift)
            return true

        case "u":
            guard !hasOpt else { return false }
            executeEditCommand("UNDERLINE", recursive: hasShift)
            return true

        case "t":
            if hasOpt {
                executeEditCommand("TT", recursive: hasShift)
            } else if hasShift {
                executeEditCommand("TRANSPOSE")
            } else {
                executeEditCommand("STRIKETHROUGH", recursive: false)
            }
            return true

        case "h":
            if hasShift && !hasOpt {
                executeEditCommand("ALIGNMIDDLE")
                return true
            }
            return false

        case "j":
            guard !hasOpt else { return false }
            let cmdID = hasShift ? "REPLACEONCE" : "REPLACEONCEJ"
            delegate?.canvas(document, didRequestCommand: cmdID, recursive: false)
            return true

        case "k":
            guard !hasOpt else { return false }
            if hasShift {
                executeEditCommand("RESETSTYLE")
            } else {
                delegate?.canvas(document, didRequestCommand: "HYPERLINK", recursive: false)
            }
            return true

        case "l":
            if hasOpt {
                let cmdID = hasShift ? "DETSCRIPT" : "ADDSCRIPT"
                delegate?.canvas(document, didRequestCommand: cmdID, recursive: false)
            } else if hasShift {
                executeEditCommand("ALIGNLEFT")
            } else {
                dispatchOrExecuteEditCommand("COLLAPSE")
            }
            return true

        case "m":
            if hasShift && !hasOpt {
                dispatchOrExecuteEditCommand("MINISIZE")
                return true
            }
            return false

        case "e":
            guard !hasOpt else { return false }
            if hasShift {
                executeEditCommand("ALIGNCENTER")
            } else {
                delegate?.canvas(document, didRequestCommand: "EDITNOTE", recursive: false)
            }
            return true

        case "f":
            if hasShift && !hasOpt {
                delegate?.canvas(document, didRequestCommand: "FILTEROFF", recursive: false)
            } else if hasOpt && !hasShift {
                delegate?.canvas(document, didRequestCommand: "REPLACE", recursive: false)
            } else if !hasOpt && !hasShift {
                delegate?.canvas(document, didRequestCommand: "FIND", recursive: false)
            } else {
                return false
            }
            return true

        case "g":
            guard !hasOpt && !hasShift else { return false }
            dispatchOrExecuteEditCommand("ENTERGRID")
            return true

        case "p":
            if hasShift && hasOpt {
                delegate?.canvas(document, didRequestCommand: "COMMANDPALETTE", recursive: false)
            } else if hasShift && !hasOpt {
                delegate?.canvas(document, didRequestCommand: "PAGESETUP", recursive: false)
            } else if hasOpt && !hasShift {
                delegate?.canvas(document, didRequestCommand: "PRINTPREVIEW", recursive: false)
            } else if !hasOpt && !hasShift {
                delegate?.canvas(document, didRequestCommand: "PRINT", recursive: false)
            } else {
                return false
            }
            return true

        case "r":
            if hasShift && !hasOpt {
                executeEditCommand("ALIGNRIGHT")
            } else if hasOpt && !hasShift {
                dispatchOrExecuteEditCommand("MARKVARU")
            } else if !hasOpt && !hasShift {
                executeEditCommand("RESETWIDTH")
            } else {
                return false
            }
            return true

        case "s":
            if hasShift && !hasOpt {
                dispatchOrExecuteEditCommand("RESETSIZE")
            } else if hasOpt && !hasShift {
                delegate?.canvas(document, didRequestCommand: "SAVEALL", recursive: false)
            } else if !hasOpt && !hasShift {
                delegate?.canvas(document, didRequestCommand: "SAVE", recursive: false)
            } else {
                return false
            }
            return true

        case "o":
            if hasShift && !hasOpt {
                delegate?.canvas(document, didRequestCommand: "QUICKJUMP", recursive: false)
                return true
            }
            if hasOpt && !hasShift {
                dispatchOrExecuteEditCommand("MARKCODE")
                return true
            }
            guard !hasOpt && !hasShift else { return false }
            delegate?.canvas(document, didRequestCommand: "OPEN", recursive: false)
            return true

        case "n":
            guard !hasOpt else { return false }
            if hasShift {
                executeEditCommand("ALIGNBOTTOM")
            } else {
                delegate?.canvas(document, didRequestCommand: "NEW", recursive: false)
            }
            return true

        case "w":
            guard !hasOpt && !hasShift else { return false }
            delegate?.canvas(document, didRequestCommand: "CLOSE", recursive: false)
            return true

        case "0", "1", "2", "3", "4", "5", "6", "7", "8", "9":
            guard !hasOpt else { return false }
            if hasShift {
                if key == "0" {
                    executeEditCommand("TEXTGRID", recursive: true)
                    return true
                }
                let borderMap: [String: String] = [
                    "1": "BORD1", "2": "BORD2", "3": "BORD3", "4": "BORD4", "5": "BORD5", "9": "BORD0"
                ]
                guard let bordCmd = borderMap[key] else { return false }
                executeEditCommand(bordCmd)
                return true
            }
            let layoutMap: [String: String] = [
                "1": "V_GS", "2": "V_BS", "3": "V_LS",
                "4": "H_GS", "5": "H_BS", "6": "H_LS",
                "7": "GS", "8": "BS", "9": "LS", "0": "TEXTGRID"
            ]
            if let layCmd = layoutMap[key] {
                executeEditCommand(layCmd)
                return true
            }
            return false

        case ".", ",":
            if hasOpt && !hasShift {
                dispatchOrExecuteEditCommand(key == "." ? "MARKVIEWH" : "MARKVIEWV")
                return true
            }
            if !hasOpt && !hasShift {
                delegate?.canvas(document, didRequestCommand: key == "." ? "INCFONTSIZE" : "DECFONTSIZE", recursive: false)
                return true
            }
            return false

        case "[", "]":
            if hasShift && !hasOpt {
                delegate?.canvas(document, didRequestCommand: key == "]" ? "NEXTFILE" : "PREVFILE", recursive: false)
                return true
            }
            if hasOpt && !hasShift {
                delegate?.canvas(document, didRequestCommand: key == "]" ? "NEXTSIBLING" : "PREVSIBLING", recursive: false)
                return true
            }
            if !hasOpt && !hasShift {
                dispatchOrExecuteEditCommand(key == "]" ? "VIEWFORWARD" : "VIEWBACK")
                return true
            }
            return false

        case "=", "+":
            if controller.zoomSteps(at: CGPoint(x: bounds.midX, y: bounds.midY), steps: 1, animated: true) {
                notifyDocumentMutatedAndRender()
            }
            return true

        case "-":
            if !hasOpt && !hasShift, let delegate, delegate.handlesCanvasCommands {
                delegate.canvas(document, didRequestCommand: "RESETFONTSIZE", recursive: false)
                return true
            }
            if controller.zoomSteps(at: CGPoint(x: bounds.midX, y: bounds.midY), steps: -1, animated: true) {
                notifyDocumentMutatedAndRender()
            }
            return true

        default:
            return false
        }
    }

    private func dispatchOrExecuteEditCommand(_ commandID: String, recursive: Bool = false) {
        if let delegate, delegate.handlesCanvasCommands {
            delegate.canvas(document, didRequestCommand: commandID, recursive: recursive)
            controller.revealSelection(animated: true)
            resetCaretBlinkSolid()
            requestRender()
        } else {
            executeEditCommand(commandID, recursive: recursive)
        }
    }

    private static func canonicalShortcutKey(for event: NSEvent) -> String? {
        if let chars = event.characters, chars == "+" {
            return "+"
        }
        let raw = event.charactersIgnoringModifiers ?? ""
        if raw.count == 1, let scalar = raw.unicodeScalars.first {
            if (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122) {
                return raw.lowercased()
            }
            if scalar.value >= 48 && scalar.value <= 57 {
                return raw
            }
            if raw == "." || raw == "," || raw == "-" || raw == "=" || raw == "[" || raw == "]" {
                return raw
            }
        }
        switch event.keyCode {
        case 0: return "a"
        case 11: return "b"
        case 8: return "c"
        case 2: return "d"
        case 14: return "e"
        case 3: return "f"
        case 5: return "g"
        case 4: return "h"
        case 34: return "i"
        case 38: return "j"
        case 40: return "k"
        case 37: return "l"
        case 46: return "m"
        case 45: return "n"
        case 31: return "o"
        case 35: return "p"
        case 12: return "q"
        case 15: return "r"
        case 1: return "s"
        case 17: return "t"
        case 32: return "u"
        case 9: return "v"
        case 13: return "w"
        case 7: return "x"
        case 16: return "y"
        case 6: return "z"
        case 29: return "0"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 23: return "5"
        case 22: return "6"
        case 26: return "7"
        case 28: return "8"
        case 25: return "9"
        case 30: return "]"
        case 33: return "["
        case 47: return "."
        case 43: return ","
        case 27: return "-"
        default: break
        }
        let lowered = raw.lowercased()
        return lowered.isEmpty ? nil : lowered
    }

    // MARK: - NSTextInputClient Implementation

    private static func extractPlainString(_ value: Any) -> String {
        if let str = value as? String {
            return str
        }
        if let attr = value as? NSAttributedString {
            return attr.string
        }
        return String(describing: value)
    }

    override public func insertText(_ insertString: Any) {
        insertText(insertString, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    public func insertText(_ string: Any, replacementRange: NSRange) {
        didInvokeInputClientCallback = true
        let plain = Self.extractPlainString(string)
        guard controller.commitInsertedText(plain, replacementRange: replacementRange) else {
            return
        }
        resetCaretBlinkSolid()
        notifyDocumentMutatedAndRender()
    }

    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        didInvokeInputClientCallback = true
        let plain = Self.extractPlainString(string)
        controller.setMarkedText(plain, selectedRange: selectedRange, replacementRange: replacementRange)
        resetCaretBlinkSolid()
        requestRender()
    }

    public func unmarkText() {
        didInvokeInputClientCallback = true
        let committed = controller.unmarkText()
        resetCaretBlinkSolid()
        if committed {
            notifyDocumentMutatedAndRender()
        } else {
            requestRender()
        }
    }

    public func selectedRange() -> NSRange {
        if let ime = controller.imeState {
            return NSRange(
                location: ime.baseReplacementRange.location + ime.markedSelectedRange.location,
                length: ime.markedSelectedRange.length
            )
        }
        if let edit = document.editing {
            let loc = max(0, edit.caret.start)
            let len = max(0, edit.caret.end - loc)
            return NSRange(location: loc, length: len)
        }
        return NSRange(location: NSNotFound, length: 0)
    }

    public func markedRange() -> NSRange {
        guard let ime = controller.imeState else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return NSRange(location: ime.baseReplacementRange.location, length: ime.markedText.utf16.count)
    }

    public func hasMarkedText() -> Bool {
        controller.imeState != nil
    }

    public func attributedSubstring(
        forProposedRange range: NSRange,
        actualRange: NSRangePointer?
    ) -> NSAttributedString? {
        guard range.location != NSNotFound,
              let text = controller.currentEffectiveEditingText() else {
            return nil
        }
        let nsText = text as NSString
        let total = nsText.length
        let loc = max(0, min(total, range.location))
        let len = max(0, min(total - loc, range.length))
        let clamped = NSRange(location: loc, length: len)
        actualRange?.pointee = clamped
        return NSAttributedString(string: nsText.substring(with: clamped))
    }

    public func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        [
            .underlineStyle,
            .underlineColor,
            .foregroundColor,
            .backgroundColor,
            .markedClauseSegment
        ]
    }

    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let layoutRoot = controller.currentLayout()
        let cam = controller.presentedCamera
        let docRect: CGRect

        if let editPath = document.onePath,
           let box = TreeSheetsLayout.box(for: editPath, in: layoutRoot) {
            let text = controller.currentEffectiveEditingText() ?? box.cell.text
            let totalUTF16 = text.utf16.count
            let fallbackLoc = max(0, min(totalUTF16, selectedRange().location == NSNotFound ? totalUTF16 : selectedRange().location))
            let loc = (range.location == NSNotFound) ? fallbackLoc : max(0, min(totalUTF16, range.location))
            let len = (range.location == NSNotFound) ? 0 : max(0, min(totalUTF16 - loc, range.length))
            let clamped = NSRange(location: loc, length: len)
            actualRange?.pointee = clamped

            let sStart = TreeSheetsTextNavigation.scalarOffset(in: text, fromUTF16: clamped.location)
            let sEnd = TreeSheetsTextNavigation.scalarOffset(in: text, fromUTF16: clamped.location + clamped.length)

            if sEnd > sStart,
               let firstHi = TreeSheetsLayout.selectionHighlightRects(
                   in: box,
                   scalarStart: sStart,
                   scalarEnd: sEnd,
                   options: configuration.viewOptions
               ).first {
                docRect = firstHi
            } else {
                docRect = TreeSheetsLayout.caretRect(
                    in: box,
                    scalarIndex: sStart,
                    options: configuration.viewOptions
                )
            }
        } else if let sel = document.doc.selection,
                  let selRect = TreeSheetsLayout.selectionRect(for: sel, in: layoutRoot, sheet: document.doc) {
            actualRange?.pointee = NSRange(location: 0, length: 0)
            docRect = CGRect(
                x: selRect.minX,
                y: selRect.minY,
                width: max(2.0, selRect.width),
                height: max(14.0, selRect.height)
            )
        } else {
            actualRange?.pointee = NSRange(location: 0, length: 0)
            docRect = CGRect(x: 12.0, y: 12.0, width: 2.0, height: 16.0)
        }

        var topLeftScreenRect = cam.documentToScreen(docRect)
        topLeftScreenRect.size.width = max(1.5, topLeftScreenRect.size.width)
        topLeftScreenRect.size.height = max(12.0, topLeftScreenRect.size.height)

        let localAppKitRect = appKitViewRect(fromTopLeftViewRect: topLeftScreenRect)
        let windowRect = convert(localAppKitRect, to: nil)
        return window?.convertToScreen(windowRect) ?? windowRect
    }

    public func characterIndex(for point: NSPoint) -> Int {
        let layoutRoot = controller.currentLayout()
        guard let editPath = document.onePath,
              let box = TreeSheetsLayout.box(for: editPath, in: layoutRoot) else {
            return NSNotFound
        }
        let windowPoint = window?.convertPoint(fromScreen: point) ?? point
        let topLeftPoint = topLeftViewPoint(fromWindowPoint: windowPoint)
        let docPoint = controller.presentedCamera.screenToDocument(topLeftPoint)
        let scalarIdx = TreeSheetsLayout.characterScalarIndex(
            in: box,
            at: docPoint,
            options: configuration.viewOptions
        )
        let text = controller.currentEffectiveEditingText() ?? box.cell.text
        return TreeSheetsTextNavigation.utf16Offset(in: text, fromScalar: scalarIdx)
    }

    override public func doCommand(by selector: Selector) {
        didInvokeInputClientCallback = true
        let isEditing = (document.editing != nil)

        switch selector {
        // Basic Arrow Navigation
        case #selector(NSStandardKeyBindingResponding.moveLeft(_:)):
            executeEditCommand("LEFT")
        case #selector(NSStandardKeyBindingResponding.moveRight(_:)):
            executeEditCommand("RIGHT")
        case #selector(NSStandardKeyBindingResponding.moveUp(_:)):
            executeEditCommand("UP")
        case #selector(NSStandardKeyBindingResponding.moveDown(_:)):
            executeEditCommand("DOWN")

        // Shift + Arrow Selection Extension
        case #selector(NSStandardKeyBindingResponding.moveLeftAndModifySelection(_:)):
            executeEditCommand("SLEFT")
        case #selector(NSStandardKeyBindingResponding.moveRightAndModifySelection(_:)):
            executeEditCommand("SRIGHT")
        case #selector(NSStandardKeyBindingResponding.moveUpAndModifySelection(_:)):
            executeEditCommand("SUP")
        case #selector(NSStandardKeyBindingResponding.moveDownAndModifySelection(_:)):
            executeEditCommand("SDOWN")

        // Option + Arrow Word Navigation / Sheet Scroll
        case #selector(NSStandardKeyBindingResponding.moveWordLeft(_:)):
            if isEditing {
                executeEditCommand("MLEFT")
            } else {
                _ = scrollCanvasCommand("ALEFT")
            }
        case #selector(NSStandardKeyBindingResponding.moveWordRight(_:)):
            if isEditing {
                executeEditCommand("MRIGHT")
            } else {
                _ = scrollCanvasCommand("ARIGHT")
            }
        case #selector(NSStandardKeyBindingResponding.moveWordLeftAndModifySelection(_:)):
            executeEditCommand(isEditing ? "SCLEFT" : "SLEFT")
        case #selector(NSStandardKeyBindingResponding.moveWordRightAndModifySelection(_:)):
            executeEditCommand(isEditing ? "SCRIGHT" : "SRIGHT")
        case #selector(NSStandardKeyBindingResponding.pageUp(_:)),
             #selector(NSStandardKeyBindingResponding.scrollPageUp(_:)):
            _ = scrollCanvasCommand("AUP")
        case #selector(NSStandardKeyBindingResponding.pageDown(_:)),
             #selector(NSStandardKeyBindingResponding.scrollPageDown(_:)):
            _ = scrollCanvasCommand("ADOWN")

        // Home / End / Line Start & End
        case #selector(NSStandardKeyBindingResponding.moveToLeftEndOfLine(_:)),
             #selector(NSStandardKeyBindingResponding.moveToBeginningOfLine(_:)),
             #selector(NSStandardKeyBindingResponding.moveToBeginningOfParagraph(_:)):
            executeEditCommand("HOME")
        case #selector(NSStandardKeyBindingResponding.moveToRightEndOfLine(_:)),
             #selector(NSStandardKeyBindingResponding.moveToEndOfLine(_:)),
             #selector(NSStandardKeyBindingResponding.moveToEndOfParagraph(_:)):
            executeEditCommand("END")
        case #selector(NSStandardKeyBindingResponding.moveToLeftEndOfLineAndModifySelection(_:)),
             #selector(NSStandardKeyBindingResponding.moveToBeginningOfLineAndModifySelection(_:)):
            executeEditCommand("SHOME")
        case #selector(NSStandardKeyBindingResponding.moveToRightEndOfLineAndModifySelection(_:)),
             #selector(NSStandardKeyBindingResponding.moveToEndOfLineAndModifySelection(_:)):
            executeEditCommand("SEND")
        case #selector(NSStandardKeyBindingResponding.moveToBeginningOfDocument(_:)),
             #selector(NSStandardKeyBindingResponding.scrollToBeginningOfDocument(_:)):
            executeEditCommand("CHOME")
        case #selector(NSStandardKeyBindingResponding.moveToEndOfDocument(_:)),
             #selector(NSStandardKeyBindingResponding.scrollToEndOfDocument(_:)):
            executeEditCommand("CEND")
        case #selector(NSStandardKeyBindingResponding.moveToBeginningOfDocumentAndModifySelection(_:)):
            executeEditCommand("SHOME")
        case #selector(NSStandardKeyBindingResponding.moveToEndOfDocumentAndModifySelection(_:)):
            executeEditCommand("SEND")

        // Tab / Shift + Tab (`NEXT` / `PREV` parity)
        case #selector(NSStandardKeyBindingResponding.insertTab(_:)):
            executeEditCommand("NEXT")

        case #selector(NSStandardKeyBindingResponding.insertBacktab(_:)):
            executeEditCommand("PREV")

        // Return / Enter (`ENTERCELL`: enters edit mode or commits & advances down onto thin line / next cell)
        case #selector(NSStandardKeyBindingResponding.insertNewline(_:)),
             #selector(NSStandardKeyBindingResponding.insertLineBreak(_:)),
             #selector(NSStandardKeyBindingResponding.insertNewlineIgnoringFieldEditor(_:)):
            executeEditCommand("ENTERCELL")

        // Backspace / Forward Delete / Word Delete (R003, R031, R037)
        case #selector(NSStandardKeyBindingResponding.deleteBackward(_:)):
            executeEditCommand("BACKSPACE")
        case #selector(NSStandardKeyBindingResponding.deleteForward(_:)):
            executeEditCommand("DELETE")
        case #selector(NSStandardKeyBindingResponding.deleteWordBackward(_:)):
            executeEditCommand("BACKSPACE_WORD")
        case #selector(NSStandardKeyBindingResponding.deleteWordForward(_:)):
            executeEditCommand("DELETE_WORD")
        case #selector(NSStandardKeyBindingResponding.deleteToBeginningOfLine(_:)):
            if isEditing, var caret = document.editing?.caret, caret.start > 0 {
                caret = Caret(start: 0, end: caret.end, backward: true)
                document.editing?.caret = caret
                executeEditCommand("BACKSPACE")
            }

        // Escape / Cancel (R001)
        case #selector(NSStandardKeyBindingResponding.cancelOperation(_:)):
            handleEscapeCommand()

        case #selector(NSResponder.selectAll(_:)):
            executeEditCommand("SELECTALL")

        default:
            break
        }
    }

    public func handleEscapeCommand() {
        if hasMarkedText() {
            inputContext?.discardMarkedText()
            controller.cancelMarkedText()
            resetCaretBlinkSolid()
            requestRender()
            return
        }
        if controller.cancelActiveDrag(restoreSelection: true) {
            updateDisplayLinkState()
            requestRender()
            return
        }
        if document.editing != nil {
            // R001: If editing?.changed == false, cancels inline editing preserving existing cell text;
            // if changed == true, reverts this session's edits cleanly.
            document.finish(cancel: true)
            notifyDocumentMutatedAndRender()
            return
        }
        if !document.extraSelections.isEmpty {
            document.extraSelections = []
            notifyDocumentMutatedAndRender()
            return
        }
        if let delegate, delegate.handlesCanvasCommands {
            delegate.canvas(document, didRequestCommand: "CANCELEDIT", recursive: false)
            controller.revealSelection(animated: true)
            notifyDocumentMutatedAndRender()
            return
        }
        var opts = controller.makeEditCommandOptions(recursive: false)
        opts.isFullScreen = { [weak self] in
            self?.window?.styleMask.contains(.fullScreen) == true
        }
        opts.exitFullScreen = { [weak self] in
            if let win = self?.window, win.styleMask.contains(.fullScreen) {
                win.toggleFullScreen(nil)
            }
        }
        _ = try? TreeSheetsEditCommands.execute("CANCELEDIT", on: document, options: &opts)
        controller.revealSelection(animated: true)
        notifyDocumentMutatedAndRender()
    }

    @discardableResult
    public func executeEditCommand(_ commandID: String, recursive: Bool = false) -> Bool {
        var opts = controller.makeEditCommandOptions(recursive: recursive)
        let executed = (try? TreeSheetsEditCommands.execute(commandID, on: document, options: &opts)) ?? false
        if executed {
            controller.revealSelection(animated: true)
            resetCaretBlinkSolid()
            notifyDocumentMutatedAndRender()
        }
        return executed
    }

    /// Scrolls the viewport by 240pt for `AUP`, `ADOWN`, `ALEFT`, `ARIGHT` (`workbench.ts:1518-1530` parity).
    @discardableResult
    public func scrollCanvasCommand(_ commandID: String, animated: Bool = false) -> Bool {
        let (dx, dy): (Double, Double)
        switch commandID {
        case "AUP": (dx, dy) = (0.0, -240.0)
        case "ADOWN": (dx, dy) = (0.0, 240.0)
        case "ALEFT": (dx, dy) = (-240.0, 0.0)
        case "ARIGHT": (dx, dy) = (240.0, 0.0)
        default: return false
        }
        controller.scrollBy(dx: dx, dy: dy, animated: animated)
        updateDisplayLinkState()
        requestRender()
        return true
    }

    private func notifyDocumentMutatedAndRender() {
        lastAppliedDocumentRevision = document.revision
        delegate?.canvasDidMutateDocument(document)
        updateDisplayLinkState()
        requestRender()
    }

    // MARK: - Clipboard (Cut / Copy / Paste / Paste Style) & External Drag-Out (`A_DRAGANDDROP`)

    private func flatCopyHiddenPredicate() -> ((Cell, CellPath) -> Bool)? {
        guard configuration.flatCopy else { return nil }
        let layoutRoot = controller.currentLayout()
        return { _, path in
            guard let b = TreeSheetsLayout.box(for: path, in: layoutRoot) else { return true }
            return b.tiny || b.filtered
        }
    }

    /// Builds the external macOS drag-out payload for `⌥⇧+Drag` (`upstream/src/tscanvas.h:88-90`, `document.h:1159-1180`):
    /// - While inline-editing text with a non-empty text selection: drags plain selected text only.
    /// - For a single image-only cell (empty text + image): drags PNG/TIFF image data plus structured `.cts` data.
    /// - For any non-thin cell selection: drags plain text, HTML table fragment, and structured `.cts` data
    ///   (respecting `configuration.flatCopy`), and refreshes `lastInProcessClipboard` (`CopyToCellClipboard`).
    public func buildExternalDragPayload() -> ExternalDragPayload? {
        guard let sel = document.doc.selection, !sel.isThin else {
            return nil
        }

        if let edit = document.editing {
            guard let cell = document.one, edit.caret.start < edit.caret.end else {
                return nil
            }
            let ns = cell.text as NSString
            let loc = max(0, min(ns.length, edit.caret.start))
            let len = max(0, min(ns.length - loc, edit.caret.end - loc))
            guard len > 0 else { return nil }
            let slice = ns.substring(with: NSRange(location: loc, length: len))
            return ExternalDragPayload(plainText: slice)
        }

        guard let clip = try? document.copySelection(
            mode: .normal,
            viewOptions: configuration.viewOptions,
            flatHidden: flatCopyHiddenPredicate()
        ) else {
            return nil
        }
        Self.lastInProcessClipboard = clip
        Self.lastInProcessClipboardChangeCount = nil
        Self.lastInProcessClipboardMatchesText = true
        let ctsData = try? TreeSheetsCTS.writeCTS(clip.sheet)

        if let single = document.one,
           single.text.isEmpty,
           single.image >= 0,
           single.image < document.doc.images.count {
            let pic = document.doc.images[single.image]
            if !pic.bytes.isEmpty {
                return ExternalDragPayload(
                    plainText: nil,
                    htmlFragment: nil,
                    ctsData: ctsData,
                    imageData: pic.bytes,
                    imageFormat: pic.format
                )
            }
        }

        return ExternalDragPayload(
            plainText: clip.text,
            htmlFragment: clip.htmlFragment.isEmpty ? nil : clip.htmlFragment,
            ctsData: ctsData
        )
    }

    /// Converts an `ExternalDragPayload` into `NSDraggingItem`s ready for `NSView.beginDraggingSession`.
    public func makeExternalDraggingItems(for payload: ExternalDragPayload, origin: NSPoint) -> [NSDraggingItem] {
        guard !payload.isEmpty else { return [] }

        let pbItem = NSPasteboardItem()
        var wroteAny = false

        if let ctsData = payload.ctsData, !ctsData.isEmpty {
            pbItem.setData(ctsData, forType: Self.structuredPasteboardType)
            wroteAny = true
        }
        if let imageData = payload.imageData, !imageData.isEmpty {
            if payload.imageFormat == .png {
                pbItem.setData(imageData, forType: .png)
                wroteAny = true
            }
            if let nsImg = NSImage(data: imageData), let tiff = nsImg.tiffRepresentation {
                pbItem.setData(tiff, forType: .tiff)
                wroteAny = true
            } else if payload.imageFormat != .png {
                pbItem.setData(imageData, forType: .png)
                wroteAny = true
            }
        }
        if let html = payload.htmlFragment, !html.isEmpty {
            pbItem.setString(html, forType: .html)
            wroteAny = true
        }
        if let text = payload.plainText {
            pbItem.setString(text, forType: .string)
            wroteAny = true
        }
        guard wroteAny else { return [] }

        let draggingItem = NSDraggingItem(pasteboardWriter: pbItem)
        let previewImage: NSImage
        let previewSize: NSSize
        if let imageData = payload.imageData, let nsImg = NSImage(data: imageData) {
            let maxDim: CGFloat = 128.0
            let scale = min(1.0, maxDim / max(1.0, max(nsImg.size.width, nsImg.size.height)))
            previewSize = NSSize(
                width: max(24.0, round(nsImg.size.width * scale)),
                height: max(24.0, round(nsImg.size.height * scale))
            )
            previewImage = nsImg
        } else {
            let labelText = (payload.plainText ?? "TreeSheets")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(48)
            let badgeText = labelText.isEmpty ? "TreeSheets" : String(labelText)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12.0, weight: .medium),
                .foregroundColor: NSColor.labelColor
            ]
            let measured = (badgeText as NSString).size(withAttributes: attrs)
            previewSize = NSSize(
                width: min(240.0, max(48.0, ceil(measured.width) + 16.0)),
                height: max(24.0, ceil(measured.height) + 10.0)
            )
            previewImage = NSImage(size: previewSize, flipped: false) { rect in
                NSColor.controlBackgroundColor.withAlphaComponent(0.92).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 5.0, yRadius: 5.0).fill()
                NSColor.separatorColor.setStroke()
                NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 5.0, yRadius: 5.0).stroke()
                (badgeText as NSString).draw(
                    in: rect.insetBy(dx: 8.0, dy: 5.0),
                    withAttributes: attrs
                )
                return true
            }
        }
        let frame = NSRect(
            x: origin.x - previewSize.width * 0.5,
            y: origin.y - previewSize.height * 0.5,
            width: previewSize.width,
            height: previewSize.height
        )
        draggingItem.setDraggingFrame(frame, contents: previewImage)
        return [draggingItem]
    }

    @discardableResult
    public func beginExternalDragOutSession(with event: NSEvent) -> Bool {
        guard let payload = buildExternalDragPayload() else { return false }
        let localOrigin = convert(event.locationInWindow, from: nil)
        let items = makeExternalDraggingItems(for: payload, origin: localOrigin)
        guard !items.isEmpty else { return false }
        _ = beginDraggingSession(with: items, event: event, source: self)
        return true
    }

    public func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        // `upstream/src/document.h:1178`: `dragsource.DoDragDrop(wxDrag_CopyOnly)`.
        .copy
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        requestRender()
    }

    @discardableResult
    public func copyToPasteboard(mode: CopyMode = .normal, pasteboard pb: NSPasteboard = .general) -> String? {
        // `upstream/src/document.h:3105-3115`: reject thin selections with `NoThin()` and collapsed inline caret with `"No text selected."`.
        if let sel = document.doc.selection, sel.isThin {
            let msg = "This operation doesn't work on thin selections."
            lastStatusMessage = msg
            return msg
        }
        if let edit = document.editing, edit.caret.start == edit.caret.end {
            let msg = "No text selected."
            lastStatusMessage = msg
            return msg
        }

        if mode == .normal, document.editing != nil {
            guard let rangeCopy = document.copyEditingTextRange() else {
                let msg = "No text selected."
                lastStatusMessage = msg
                return msg
            }
            pb.clearContents()
            if let richClip = rangeCopy.richClipboard {
                if let ctsBytes = try? TreeSheetsCTS.writeCTS(richClip.sheet) {
                    pb.setData(ctsBytes, forType: Self.structuredPasteboardType)
                }
                pb.setString(richClip.text, forType: .string)
                Self.lastInProcessClipboard = richClip
                Self.lastInProcessClipboardChangeCount = pb.changeCount
                Self.lastInProcessClipboardMatchesText = true
            } else {
                pb.setString(rangeCopy.text, forType: .string)
                Self.lastInProcessClipboardMatchesText = false
            }
            lastStatusMessage = nil
            return nil
        }

        guard let clip = try? document.copySelection(
            mode: mode,
            viewOptions: configuration.viewOptions,
            flatHidden: flatCopyHiddenPredicate()
        ) else {
            return nil
        }

        // `upstream/src/document.h:1181-1196`: `A_COPYCT` clears the cell clipboard and writes plain text only.
        if mode == .continuousText {
            Self.lastInProcessClipboard = nil
            Self.lastInProcessClipboardChangeCount = nil
            Self.lastInProcessClipboardMatchesText = false
            pb.clearContents()
            pb.setString(clip.text, forType: .string)
            lastStatusMessage = nil
            return nil
        }

        pb.clearContents()
        if let ctsBytes = try? TreeSheetsCTS.writeCTS(clip.sheet) {
            pb.setData(ctsBytes, forType: Self.structuredPasteboardType)
        }
        if !clip.htmlFragment.isEmpty {
            pb.setString(clip.htmlFragment, forType: .html)
        }
        pb.setString(clip.text, forType: .string)
        // `upstream/src/document.h:1210-1216`: image-only single cell also populates bitmap clipboard data.
        if let single = document.one,
           single.text.isEmpty,
           single.image >= 0,
           single.image < document.doc.images.count {
            let pic = document.doc.images[single.image]
            if pic.format == .png {
                pb.setData(pic.bytes, forType: .png)
            }
            if let nsImg = NSImage(data: pic.bytes), let tiff = nsImg.tiffRepresentation {
                pb.setData(tiff, forType: .tiff)
            }
        }
        Self.lastInProcessClipboard = clip
        Self.lastInProcessClipboardChangeCount = pb.changeCount
        Self.lastInProcessClipboardMatchesText = true
        lastStatusMessage = nil
        return nil
    }

    @discardableResult
    public func cutToPasteboard(pasteboard pb: NSPasteboard = .general) -> String? {
        // `upstream/src/document.h:3105-3128`: reject thin selections with `NoThin()` and collapsed inline caret with `"No text selected."`.
        if let sel = document.doc.selection, sel.isThin {
            let msg = "This operation doesn't work on thin selections."
            lastStatusMessage = msg
            return msg
        }
        if let edit = document.editing, edit.caret.start == edit.caret.end {
            let msg = "No text selected."
            lastStatusMessage = msg
            return msg
        }

        if document.editing != nil {
            guard let rangeCopy = document.copyEditingTextRange() else {
                let msg = "No text selected."
                lastStatusMessage = msg
                return msg
            }
            pb.clearContents()
            if let richClip = rangeCopy.richClipboard {
                if let ctsBytes = try? TreeSheetsCTS.writeCTS(richClip.sheet) {
                    pb.setData(ctsBytes, forType: Self.structuredPasteboardType)
                }
                pb.setString(richClip.text, forType: .string)
                Self.lastInProcessClipboard = richClip
                Self.lastInProcessClipboardChangeCount = pb.changeCount
                Self.lastInProcessClipboardMatchesText = true
            } else {
                pb.setString(rangeCopy.text, forType: .string)
                Self.lastInProcessClipboardMatchesText = false
            }
            document.eraseText(before: true, word: false)
            resetCaretBlinkSolid()
            notifyDocumentMutatedAndRender()
            lastStatusMessage = nil
            return nil
        }

        guard let clip = try? document.cutSelection(viewOptions: configuration.viewOptions) else {
            return nil
        }
        pb.clearContents()
        if let ctsBytes = try? TreeSheetsCTS.writeCTS(clip.sheet) {
            pb.setData(ctsBytes, forType: Self.structuredPasteboardType)
        }
        if !clip.htmlFragment.isEmpty {
            pb.setString(clip.htmlFragment, forType: .html)
        }
        pb.setString(clip.text, forType: .string)
        Self.lastInProcessClipboard = clip
        Self.lastInProcessClipboardChangeCount = pb.changeCount
        Self.lastInProcessClipboardMatchesText = true
        controller.revealSelection(animated: true)
        resetCaretBlinkSolid()
        notifyDocumentMutatedAndRender()
        lastStatusMessage = nil
        return nil
    }

    public func pasteFromPasteboard(
        styleOnly: Bool = false,
        forceTable: Bool = false,
        plainTextOnly: Bool = false,
        pasteboard pb: NSPasteboard = .general
    ) {

        if styleOnly {
            if let ctsData = pb.data(forType: Self.structuredPasteboardType),
               let sheet = try? TreeSheetsCTS.readCTS(ctsData) {
                try? document.pasteStyle(from: sheet)
                notifyDocumentMutatedAndRender()
            } else if let inProc = Self.lastInProcessClipboard {
                try? document.pasteStyle(from: inProc.sheet)
                notifyDocumentMutatedAndRender()
            }
            return
        }

        if document.editing != nil {
            if forceTable {
                if let str = pb.string(forType: .string), !str.isEmpty {
                    try? TreeSheetsGrids.pasteText(in: document, input: str, forceTable: true)
                    controller.revealSelection(animated: true)
                    resetCaretBlinkSolid()
                    notifyDocumentMutatedAndRender()
                }
                return
            }
            let plainStr = pb.string(forType: .string)
            if !plainTextOnly {
                var richSheet: Sheet? = nil
                if let inProc = Self.lastInProcessClipboard,
                   Self.lastInProcessClipboardMatchesText,
                   Self.lastInProcessClipboardChangeCount == pb.changeCount {
                    richSheet = inProc.sheet
                } else if let ctsData = pb.data(forType: Self.structuredPasteboardType),
                          let sheet = try? TreeSheetsCTS.readCTS(ctsData) {
                    richSheet = sheet
                } else if let inProc = Self.lastInProcessClipboard,
                          Self.lastInProcessClipboardMatchesText,
                          let plainStr,
                          plainStr == inProc.text {
                    richSheet = inProc.sheet
                }
                if let richSheet,
                   let grid = richSheet.root.grid,
                   grid.cells.count == 1,
                   let single = grid.cells.first,
                   single.grid == nil,
                   !single.text.isEmpty,
                   document.pasteRichTextInEditor(from: single, sourceImages: richSheet.images) {
                    controller.revealSelection(animated: true)
                    resetCaretBlinkSolid()
                    notifyDocumentMutatedAndRender()
                    return
                }
            }
            if let raw = plainStr, !raw.isEmpty {
                document.typeText(raw)
                controller.revealSelection(animated: true)
                resetCaretBlinkSolid()
                notifyDocumentMutatedAndRender()
            }
            return
        }

        if !forceTable,
           !plainTextOnly,
           let ctsData = pb.data(forType: Self.structuredPasteboardType),
           let sheet = try? TreeSheetsCTS.readCTS(ctsData) {
            try? document.pasteSheet(sheet)
            controller.revealSelection(animated: true)
            notifyDocumentMutatedAndRender()
            return
        }

        let plainText = pb.string(forType: .string)
        if !forceTable,
           !plainTextOnly,
           (plainText == nil || plainText?.isEmpty == true),
           let (imgData, imgScale) = Self.readImageWithScale(from: pb),
           let pic = Self.decodePicture(from: imgData, scale: imgScale, defaultJPEG: configuration.defaultJPEG) {
            document.putPicture(pic)
            if let inserted = document.lastInsertedPicture {
                delegate?.canvas(document, didInsertPicture: inserted)
            }
            notifyDocumentMutatedAndRender()
            return
        }

        if let plainText, !plainText.isEmpty {
            let matchingClip: StructuredClipboard? = (!plainTextOnly && Self.lastInProcessClipboardMatchesText)
                ? Self.lastInProcessClipboard
                : nil
            try? document.paste(
                text: plainText,
                forceTable: forceTable,
                structuredClipboard: matchingClip
            )
            controller.revealSelection(animated: true)
            resetCaretBlinkSolid()
            notifyDocumentMutatedAndRender()
        }
    }

    // MARK: - Native Context Menu (menu(for:))

    /// Determines whether a context-menu `NSEvent` requests the Quick Tag Popup Menu (`wb.canvasMenu(true)`)
    /// vs the full `Edit` context menu (`wb.canvasMenu(false)`):
    /// - `⌘ + Right-Click` (`flags.contains(.command)`) and `⌘ + Control + Left-Click` open the Quick Tag Popup Menu.
    /// - Physical `⌃ + Right-Click` (`event.type == .rightMouseDown && flags.contains(.control)`) also opens the Quick Tag Popup Menu.
    /// - Plain `Right-Click` and standard macOS `Control + Left-Click` (`event.type == .leftMouseDown && flags == [.control]`)
    ///   open the regular `Edit` context menu (`upstream/src/tscanvas.h:244` `me.CmdDown()` on `__WXMAC__` parity).
    public static func isQuickTagPopupEvent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            return true
        }
        if event.type == .rightMouseDown && flags.contains(.control) {
            return true
        }
        return false
    }

    override public func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        delegate?.canvasDidActivate(document)

        let pt = topLeftViewPoint(for: event)
        if !controller.isResizingPhoto {
            let pos = controller.locateSelectionForContextMenu(at: pt)
            let insidePrimary = pos.map { document.doc.insideSelection(inner: $0, outer: document.doc.selection) } ?? false
            let insideExtra = pos.map { p in document.extraSelections.contains { document.doc.insideSelection(inner: p, outer: $0) } } ?? false
            if pos == nil || (!insidePrimary && !insideExtra) {
                document.choose(pos)
                delegate?.canvasDidMutateDocument(document)
                requestRender()
            }
        }

        let tagPopup = Self.isQuickTagPopupEvent(event)
        if let suppliedMenu = delegate?.canvasContextMenu(for: document, tagPopup: tagPopup) {
            return suppliedMenu
        }

        let hasSel = (document.doc.selection != nil)
        let hasCells = (document.doc.selection.map { $0.w > 0 && $0.h > 0 } ?? false) || !document.extraSelections.isEmpty
        let isSingle = (document.one != nil)
        let hasImage = (document.doc.selectedCells(recursive: true).contains { $0.image >= 0 })
        let evaluatedForMenu = document.evaluatedFormulas()
        let selectedPathsForMenu = document.multiSelectedCellPaths(recursive: false).map(\.path)

        func makeTagItems() -> [NSMenuItem] {
            var items: [NSMenuItem] = []
            for tagEntry in document.doc.tags {
                let tagItem = NSMenuItem(title: tagEntry.name, action: #selector(contextMenuTagCommand(_:)), keyEquivalent: "")
                tagItem.target = self
                tagItem.isEnabled = hasCells
                if !selectedPathsForMenu.isEmpty {
                    let matchCount = selectedPathsForMenu.filter { p in
                        let disp = evaluatedForMenu[p] ?? (document.doc.cell(at: p)?.text ?? "")
                        return disp == tagEntry.name
                    }.count
                    if matchCount == selectedPathsForMenu.count {
                        tagItem.state = .on
                    } else if matchCount > 0 {
                        tagItem.state = .mixed
                    } else {
                        tagItem.state = .off
                    }
                }
                tagItem.representedObject = "tag:\(tagEntry.name)"
                items.append(tagItem)
            }
            return items
        }

        func makeAddAndRemoveTagItems() -> (add: NSMenuItem, remove: NSMenuItem) {
            let addTagItem = NSMenuItem(title: "Add Cell Text as Tag", action: #selector(contextMenuCommand(_:)), keyEquivalent: "")
            addTagItem.target = self
            addTagItem.isEnabled = hasCells
            addTagItem.representedObject = "TAGADD"
            let removeTagItem = NSMenuItem(title: "Remove Cell Text from Tags", action: #selector(contextMenuCommand(_:)), keyEquivalent: "")
            removeTagItem.target = self
            removeTagItem.isEnabled = hasCells
            removeTagItem.representedObject = "TAGREMOVE"
            return (addTagItem, removeTagItem)
        }

        if tagPopup {
            let quickTagMenu = NSMenu(title: "Tags")
            quickTagMenu.autoenablesItems = false
            let tagItems = makeTagItems()
            for item in tagItems {
                quickTagMenu.addItem(item)
            }
            if !tagItems.isEmpty {
                quickTagMenu.addItem(.separator())
            }
            let (addTagItem, removeTagItem) = makeAddAndRemoveTagItems()
            quickTagMenu.addItem(addTagItem)
            quickTagMenu.addItem(removeTagItem)
            return quickTagMenu
        }

        let menu = NSMenu(title: "TreeSheets")
        menu.autoenablesItems = false

        func addItem(
            _ title: String,
            action: Selector,
            key: String = "",
            mods: NSEvent.ModifierFlags = [.command],
            enabled: Bool = true,
            state: NSControl.StateValue = .off,
            represented: String? = nil
        ) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = key.isEmpty ? [] : mods
            item.target = self
            item.isEnabled = enabled
            item.state = state
            item.representedObject = represented
            menu.addItem(item)
        }

        func triState(_ flag: TextStyleFlags) -> NSControl.StateValue {
            switch document.styleState(for: flag) {
            case .on: return .on
            case .mixed: return .mixed
            case .off: return .off
            }
        }

        addItem("Edit Text", action: #selector(contextMenuBeginEdit(_:)), enabled: hasSel)
        menu.addItem(.separator())

        addItem("Cut", action: #selector(contextMenuCut(_:)), key: "x", enabled: hasCells)
        addItem("Copy", action: #selector(contextMenuCopy(_:)), key: "c", enabled: hasCells)
        addItem("Copy Selection as SVG", action: #selector(contextMenuDelegateCommand(_:)), enabled: hasCells, represented: "COPYSVG")
        addItem("Paste", action: #selector(contextMenuPaste(_:)), key: "v", enabled: hasSel)
        addItem("Paste Style", action: #selector(contextMenuPasteStyle(_:)), key: "v", mods: [.command, .shift], enabled: hasCells)
        menu.addItem(.separator())

        addItem("Bold", action: #selector(contextMenuCommand(_:)), key: "b", enabled: hasCells, state: triState(.bold), represented: "BOLD")
        addItem("Italic", action: #selector(contextMenuCommand(_:)), key: "i", enabled: hasCells, state: triState(.italic), represented: "ITALIC")
        addItem("Underline", action: #selector(contextMenuCommand(_:)), key: "u", enabled: hasCells, state: triState(.underline), represented: "UNDERLINE")
        menu.addItem(.separator())

        let isThin = (document.doc.selection?.isThin == true)
        addItem("Edit Note…", action: #selector(contextMenuDelegateCommand(_:)), key: "e", enabled: isSingle || isThin, state: document.selectionHasNote ? .on : .off, represented: "EDITNOTE")
        addItem("Link…", action: #selector(contextMenuDelegateCommand(_:)), key: "k", enabled: isSingle, state: document.selectionHasLink ? .on : .off, represented: "HYPERLINK")
        let tagsMenuItem = NSMenuItem(title: "Tags", action: nil, keyEquivalent: "")
        let tagsSubmenu = NSMenu(title: "Tags")
        tagsSubmenu.autoenablesItems = false
        for tagItem in makeTagItems() {
            tagsSubmenu.addItem(tagItem)
        }
        if !document.doc.tags.isEmpty {
            tagsSubmenu.addItem(.separator())
        }
        let (addTagItem, removeTagItem) = makeAddAndRemoveTagItems()
        tagsSubmenu.addItem(addTagItem)
        tagsSubmenu.addItem(removeTagItem)
        tagsMenuItem.submenu = tagsSubmenu
        menu.addItem(tagsMenuItem)
        menu.addItem(.separator())

        addItem("New Subgrid", action: #selector(contextMenuCommand(_:)), key: "g", mods: [.command, .control], enabled: hasSel, represented: "ENTERGRID")
        addItem("Fold / Unfold", action: #selector(contextMenuCommand(_:)), enabled: hasCells, represented: "FOLD")
        addItem("Insert Row", action: #selector(contextMenuInsertRow(_:)), enabled: hasSel)
        addItem("Insert Column", action: #selector(contextMenuInsertColumn(_:)), enabled: hasSel)
        addItem("Delete / Clear", action: #selector(contextMenuCommand(_:)), enabled: hasSel, represented: "DELETE")
        menu.addItem(.separator())

        addItem("Add Image…", action: #selector(contextMenuDelegateCommand(_:)), enabled: hasSel, represented: "IMAGE")
        addItem("Resize Image (50%)", action: #selector(contextMenuScaleImageHalf(_:)), enabled: hasImage)
        addItem("Reset Image Scale", action: #selector(contextMenuResetImageScale(_:)), enabled: hasImage)
        addItem("Remove Image", action: #selector(contextMenuCommand(_:)), enabled: hasImage, represented: "IMAGER")
        menu.addItem(.separator())

        let canSort = document.doc.selection.map { !$0.isThin && $0.h > 1 } ?? false
        addItem("Sort Ascending", action: #selector(contextMenuCommand(_:)), enabled: canSort, represented: "SORT")
        addItem("Sort Descending", action: #selector(contextMenuCommand(_:)), enabled: canSort, represented: "SORTD")
        addItem("Transpose", action: #selector(contextMenuCommand(_:)), enabled: hasCells, represented: "TRANSPOSE")
        addItem("Hierarchy Swap", action: #selector(contextMenuCommand(_:)), enabled: isSingle, represented: "HSWAP")

        return menu
    }

    @objc private func contextMenuBeginEdit(_ sender: NSMenuItem) {
        document.begin(.end)
        resetCaretBlinkSolid()
        notifyDocumentMutatedAndRender()
    }

    @objc private func contextMenuCut(_ sender: NSMenuItem) {
        cutToPasteboard()
    }

    @objc private func contextMenuCopy(_ sender: NSMenuItem) {
        copyToPasteboard()
    }

    @objc private func contextMenuPaste(_ sender: NSMenuItem) {
        pasteFromPasteboard(styleOnly: false)
    }

    @objc private func contextMenuPasteStyle(_ sender: NSMenuItem) {
        pasteFromPasteboard(styleOnly: true)
    }

    @objc private func contextMenuCommand(_ sender: NSMenuItem) {
        guard let cmdID = sender.representedObject as? String else { return }
        executeEditCommand(cmdID)
    }

    @objc private func contextMenuTagCommand(_ sender: NSMenuItem) {
        guard let cmdID = sender.representedObject as? String else { return }
        executeEditCommand(cmdID)
    }

    @objc private func contextMenuDelegateCommand(_ sender: NSMenuItem) {
        guard let cmdID = sender.representedObject as? String else { return }
        delegate?.canvas(document, didRequestCommand: cmdID, recursive: false)
    }

    @objc private func contextMenuInsertRow(_ sender: NSMenuItem) {
        guard let s = document.doc.selection else { return }
        document.choose(GridSelection(grid: s.grid, x: s.x, y: s.y, w: max(1, s.w), h: 0))
        document.change {
            var tracker = CellPathTracker(trackedSet: document.filtered)
            _ = try? TreeSheetsGrids.expand(in: &document.doc, tracker: &tracker)
        }
        notifyDocumentMutatedAndRender()
    }

    @objc private func contextMenuInsertColumn(_ sender: NSMenuItem) {
        guard let s = document.doc.selection else { return }
        document.choose(GridSelection(grid: s.grid, x: s.x, y: s.y, w: 0, h: max(1, s.h)))
        document.change {
            var tracker = CellPathTracker(trackedSet: document.filtered)
            _ = try? TreeSheetsGrids.expand(in: &document.doc, tracker: &tracker)
        }
        notifyDocumentMutatedAndRender()
    }

    @objc private func contextMenuScaleImageHalf(_ sender: NSMenuItem) {
        document.scaleSelectedPicturesInView(percent: 50.0)
        notifyDocumentMutatedAndRender()
    }

    @objc private func contextMenuResetImageScale(_ sender: NSMenuItem) {
        document.scaleSelectedPicturesInView(percent: nil)
        notifyDocumentMutatedAndRender()
    }

    // MARK: - External Drag & Drop (Images R068, .cts/XML/CSV Files, Plain Text)

    private static let imageFileExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "tiff", "tif", "bmp", "webp", "heic"
    ]

    override public func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        updateExternalDropPreview(for: sender)
    }

    override public func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        updateExternalDropPreview(for: sender)
    }

    override public func draggingExited(_ sender: NSDraggingInfo?) {
        if controller.externalDragIndicator != nil {
            controller.externalDragIndicator = nil
            requestRender()
        }
    }

    override public func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        controller.externalDragIndicator = nil
        window?.makeFirstResponder(self)
        delegate?.canvasDidActivate(document)

        let pt = topLeftViewPoint(fromWindowPoint: sender.draggingLocation)
        let layoutRoot = controller.currentLayout()
        let docPoint = controller.presentedCamera.screenToDocument(pt)
        let hitPos = TreeSheetsLayout.hitTestSelection(
            in: layoutRoot,
            sheet: document.doc,
            at: docPoint,
            thinEnabled: configuration.viewOptions.thin
        )
        if let hitPos {
            document.choose(hitPos)
        }

        let pb = sender.draggingPasteboard

        // 0. Dropped structured TreeSheets CTS tile (e.g. from `⌥⇧+Drag` out of another tab/window)
        if let ctsData = pb.data(forType: Self.structuredPasteboardType),
           let tileSheet = try? TreeSheetsCTS.readCTS(ctsData),
           hitPos != nil {
            try? document.pasteSheet(tileSheet)
            notifyDocumentMutatedAndRender()
            return true
        }

        // 1. Dropped file URLs
        if let urls = pb.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            if let delegate, delegate.handlesCanvasCommands {
                delegate.canvas(document, didDropFileURLs: urls)
                requestRender()
                return true
            }
            let allImages = urls.allSatisfy { Self.imageFileExtensions.contains($0.pathExtension.lowercased()) }
            if allImages {
                var insertedAny = false
                for url in urls {
                    if let rawData = try? Data(contentsOf: url),
                       let pic = Self.decodePicture(from: rawData) {
                        document.putPicture(pic)
                        if let inserted = document.lastInsertedPicture {
                            delegate?.canvas(document, didInsertPicture: inserted)
                        }
                        insertedAny = true
                    }
                }
                if insertedAny {
                    notifyDocumentMutatedAndRender()
                    return true
                }
            }
            delegate?.canvas(document, didDropFileURLs: urls)
            requestRender()
            return true
        }

        // 2. Dropped raw PNG / TIFF image data (R068)
        if let imgData = pb.data(forType: .png) ?? pb.data(forType: .tiff),
           let pic = Self.decodePicture(from: imgData) {
            document.putPicture(pic)
            if let inserted = document.lastInsertedPicture {
                delegate?.canvas(document, didInsertPicture: inserted)
            }
            notifyDocumentMutatedAndRender()
            return true
        }

        // 3. Dropped plain string
        if let text = pb.string(forType: .string), !text.isEmpty, hitPos != nil {
            try? document.paste(text: text)
            notifyDocumentMutatedAndRender()
            return true
        }

        requestRender()
        return false
    }

    private func updateExternalDropPreview(for sender: NSDraggingInfo) -> NSDragOperation {
        let pt = topLeftViewPoint(fromWindowPoint: sender.draggingLocation)
        let layoutRoot = controller.currentLayout()
        let docPoint = controller.presentedCamera.screenToDocument(pt)
        if let pos = TreeSheetsLayout.hitTestSelection(
            in: layoutRoot,
            sheet: document.doc,
            at: docPoint,
            thinEnabled: configuration.viewOptions.thin
        ),
        let rect = TreeSheetsLayout.selectionRect(for: pos, in: layoutRoot, sheet: document.doc) {
            let nextIndicator = DragDropIndicator(
                rect: CanvasInteractionController.expandedDropIndicatorRect(rect),
                isCopy: true
            )
            if controller.externalDragIndicator != nextIndicator {
                controller.externalDragIndicator = nextIndicator
                requestRender()
            }
        } else if controller.externalDragIndicator != nil {
            controller.externalDragIndicator = nil
            requestRender()
        }
        return .copy
    }

    /// Mirrors `GetImageFromMacClipboard()` in `upstream/src/macos.mm:4-41`:
    /// checks PNG, `public.jpeg`, and TIFF in order and extracts Retina `pixelWidth / pointSize.width`.
    public static func readImageWithScale(from pasteboard: NSPasteboard) -> (data: Data, scale: Double)? {
        let supportedTypes: [NSPasteboard.PasteboardType] = [
            .png,
            NSPasteboard.PasteboardType("public.jpeg"),
            .tiff
        ]
        guard let bestType = pasteboard.availableType(from: supportedTypes),
              let data = pasteboard.data(forType: bestType),
              !data.isEmpty else {
            return nil
        }
        var scaleFactor = 1.0
        if let items = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let nsImage = items.first {
            let pointSize = nsImage.size
            for rep in nsImage.representations {
                if let bitmapRep = rep as? NSBitmapImageRep, pointSize.width > 0, bitmapRep.pixelsWide > 0 {
                    let computed = Double(bitmapRep.pixelsWide) / Double(pointSize.width)
                    if computed.isFinite && computed > 0 {
                        scaleFactor = computed
                    }
                    break
                }
            }
        }
        return (data, scaleFactor)
    }

    public static func decodePicture(
        from imageData: Data,
        scale rawScale: Double = 1.0,
        defaultJPEG: Bool = false
    ) -> TreeSheetsCore.Picture? {
        guard imageData.count >= 4 else { return nil }
        let scale = TreeSheetsPictures.imageScale(rawScale)
        let b0 = imageData[imageData.startIndex]
        let b1 = imageData[imageData.startIndex + 1]
        if b0 == 0x89 && b1 == 0x50 {
            if !defaultJPEG {
                return Picture(format: .png, scale: scale, bytes: imageData)
            }
            guard let rgba = try? TreeSheetsImageResampler.decodeRGBA(imageData),
                  let jpegBytes = try? TreeSheetsImageResampler.encode(rgba, format: .jpeg) else {
                return nil
            }
            return Picture(format: .jpeg, scale: scale, bytes: jpegBytes)
        }
        if b0 == 0xff && b1 == 0xd8 {
            return Picture(format: .jpeg, scale: scale, bytes: imageData)
        }
        let targetFormat: PictureFormat = defaultJPEG ? .jpeg : .png
        guard let rgba = try? TreeSheetsImageResampler.decodeRGBA(imageData),
              let encodedBytes = try? TreeSheetsImageResampler.encode(rgba, format: targetFormat) else {
            return nil
        }
        return Picture(format: targetFormat, scale: scale, bytes: encodedBytes)
    }

    // MARK: - Native macOS Accessibility (NSAccessibility)

    public func clearRecordedAccessibilityNotifications() {
        postedAccessibilityNotifications.removeAll(keepingCapacity: true)
    }

    /// Explicitly synchronizes and posts pending `NSAccessibility` notifications after programmatic `document` mutations.
    public func refreshAccessibilityState() {
        syncAccessibilityNotificationsIfNeeded()
    }

    private func makeCurrentAccessibilityKey() -> AccessibilityObservationKey {
        AccessibilityObservationKey(
            documentID: document.id,
            documentRevision: document.revision,
            documentName: document.name,
            viewPath: document.doc.view,
            selection: document.doc.selection,
            extraSelections: document.extraSelections,
            isEditing: isInlineEditingForAccessibility,
            caret: document.editing?.caret,
            imeState: controller.imeState
        )
    }

    private func primeInitialAccessibilitySnapshot() {
        lastAccessibilityKey = makeCurrentAccessibilityKey()
        lastAccessibilitySelectionKey = (
            docID: document.id,
            view: document.doc.view,
            sel: document.doc.selection,
            extras: document.extraSelections
        )
        lastAccessibilityLabel = accessibilityLabel() ?? ""
        lastAccessibilityValue = (accessibilityValue() as? String) ?? ""
        lastAccessibilitySelectedRange = accessibilitySelectedTextRange()
    }

    private func emitAccessibilityNotification(_ notification: NSAccessibility.Notification) {
        if postedAccessibilityNotifications.count >= 128 {
            postedAccessibilityNotifications.removeFirst(postedAccessibilityNotifications.count - 127)
        }
        postedAccessibilityNotifications.append(notification)
        NSAccessibility.post(element: self, notification: notification)
    }

    private func syncAccessibilityNotificationsIfNeeded() {
        let nextKey = makeCurrentAccessibilityKey()
        guard nextKey != lastAccessibilityKey else { return }
        let wasEditing = lastAccessibilityKey?.isEditing ?? false
        lastAccessibilityKey = nextKey

        let nextSelTuple = (
            docID: document.id,
            view: document.doc.view,
            sel: document.doc.selection,
            extras: document.extraSelections
        )
        let selectionOrViewChanged: Bool
        if let prev = lastAccessibilitySelectionKey {
            selectionOrViewChanged = prev.docID != nextSelTuple.docID
                || prev.view != nextSelTuple.view
                || prev.sel != nextSelTuple.sel
                || prev.extras != nextSelTuple.extras
        } else {
            selectionOrViewChanged = true
        }
        lastAccessibilitySelectionKey = nextSelTuple

        let nextLabel = accessibilityLabel() ?? ""
        if nextLabel != lastAccessibilityLabel {
            lastAccessibilityLabel = nextLabel
            emitAccessibilityNotification(.titleChanged)
        }

        if selectionOrViewChanged {
            emitAccessibilityNotification(.selectedChildrenChanged)
        }

        let nextValue = (accessibilityValue() as? String) ?? ""
        if nextValue != lastAccessibilityValue {
            lastAccessibilityValue = nextValue
            emitAccessibilityNotification(.valueChanged)
        }

        let nextRange = accessibilitySelectedTextRange()
        if (nextKey.isEditing || wasEditing) && nextRange != lastAccessibilitySelectedRange {
            lastAccessibilitySelectedRange = nextRange
            emitAccessibilityNotification(.selectedTextChanged)
        } else {
            lastAccessibilitySelectedRange = nextRange
        }
    }

    private var isInlineEditingForAccessibility: Bool {
        document.editing != nil || controller.imeState != nil
    }

    override public func isAccessibilityElement() -> Bool {
        true
    }

    override public func accessibilityRole() -> NSAccessibility.Role? {
        .table
    }

    override public func accessibilityRoleDescription() -> String? {
        "TreeSheets hierarchical table"
    }

    override public func accessibilityLabel() -> String? {
        let rawBase = (document.name as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let docTitle = rawBase.isEmpty ? "Untitled" : rawBase

        var crumbs: [String] = ["Overview"]
        let viewPath = document.doc.view
        if !viewPath.isEmpty {
            let evaluated = document.evaluatedFormulas()
            var currentCell = document.doc.root
            var currentPath: CellPath = []
            for childIdx in viewPath {
                guard let g = currentCell.grid, g.cols > 0, childIdx >= 0, childIdx < g.cells.count else {
                    break
                }
                currentPath.append(childIdx)
                currentCell = g.cells[childIdx]
                let rawText = (evaluated[currentPath] ?? currentCell.text)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let firstLine = rawText
                    .components(separatedBy: .newlines)
                    .first?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let col1 = (childIdx % g.cols) + 1
                let row1 = (childIdx / g.cols) + 1
                crumbs.append(firstLine.isEmpty ? "Cell (\(col1), \(row1))" : firstLine)
            }
        }
        return "\(docTitle) — \(crumbs.joined(separator: " › "))"
    }

    override public func accessibilityValue() -> Any? {
        if isInlineEditingForAccessibility {
            return controller.currentEffectiveEditingText() ?? ""
        }
        return buildSelectionAccessibilitySummary()
    }

    override public func accessibilitySelectedTextRange() -> NSRange {
        guard isInlineEditingForAccessibility else {
            return NSRange(location: NSNotFound, length: 0)
        }
        let liveText = (controller.currentEffectiveEditingText() ?? "") as NSString
        let total = liveText.length
        let raw = selectedRange()
        guard raw.location != NSNotFound else {
            return NSRange(location: total, length: 0)
        }
        let loc = max(0, min(total, raw.location))
        let len = max(0, min(total - loc, raw.length))
        return NSRange(location: loc, length: len)
    }

    override public func accessibilitySelectedText() -> String? {
        guard isInlineEditingForAccessibility else {
            return nil
        }
        let liveText = (controller.currentEffectiveEditingText() ?? "") as NSString
        let clamped = accessibilitySelectedTextRange()
        guard clamped.location != NSNotFound,
              clamped.location >= 0,
              clamped.location + clamped.length <= liveText.length else {
            return ""
        }
        return liveText.substring(with: clamped)
    }

    override public func accessibilityNumberOfCharacters() -> Int {
        if isInlineEditingForAccessibility {
            return ((controller.currentEffectiveEditingText() ?? "") as NSString).length
        }
        return ((accessibilityValue() as? String) as NSString?)?.length ?? 0
    }

    override public func accessibilityString(for range: NSRange) -> String? {
        let source: NSString
        if isInlineEditingForAccessibility {
            source = (controller.currentEffectiveEditingText() ?? "") as NSString
        } else {
            source = ((accessibilityValue() as? String) ?? "") as NSString
        }
        guard range.location != NSNotFound else { return nil }
        let loc = max(0, min(source.length, range.location))
        let len = max(0, min(source.length - loc, range.length))
        return source.substring(with: NSRange(location: loc, length: len))
    }

    override public func accessibilityChildren() -> [Any]? {
        buildCellAccessibilityElements(selectedOnly: false)
    }

    override public func accessibilitySelectedChildren() -> [Any]? {
        buildCellAccessibilityElements(selectedOnly: true)
    }

    internal func summarizeCellForAccessibility(cell: Cell, path: CellPath, col: Int, row: Int, evaluated: [CellPath: String]) -> String {
        var parts: [String] = ["(\(col + 1), \(row + 1))"]
        if cell.type == 6 {
            let evalStr = evaluated[path] ?? cell.text
            parts.append("\(evalStr) (\(cell.text))")
        } else if !cell.text.isEmpty {
            parts.append(cell.text)
        } else {
            parts.append("Empty")
        }

        if !cell.note.isEmpty {
            let compactNote = cell.note
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = compactNote.count > 80 ? String(compactNote.prefix(80)) + "…" : compactNote
            parts.append("Note: \(preview)")
        }

        if cell.image >= 0, cell.image < document.doc.images.count {
            let pic = document.doc.images[cell.image]
            let (pw, ph) = TreeSheetsPictures.pixels(pic)
            parts.append("Image \(pw)×\(ph) px")
        }

        if let sub = cell.grid {
            if sub.folded {
                parts.append("Folded subgrid \(sub.cols)×\(sub.rows)")
            } else {
                parts.append("Subgrid \(sub.cols)×\(sub.rows)")
            }
        }
        return parts.joined(separator: ", ")
    }

    private func buildSelectionAccessibilitySummary() -> String {
        guard let sel = document.doc.selection else {
            return "No selection"
        }
        if sel.isThin {
            return "Insertion (\(sel.x + 1), \(sel.y + 1)) [\(sel.w)×\(sel.h)]"
        }

        let evaluated = document.evaluatedFormulas()
        if sel.w == 1, sel.h == 1, document.extraSelections.isEmpty,
           let path = document.onePath,
           let cell = document.one {
            return summarizeCellForAccessibility(cell: cell, path: path, col: sel.x, row: sel.y, evaluated: evaluated)
        }

        var parts: [String] = ["(\(sel.x + 1), \(sel.y + 1)) [\(sel.w)×\(sel.h)]"]
        let targets = document.multiSelectedCellPaths(recursive: false)
        if !document.extraSelections.isEmpty {
            parts.append("\(targets.count) cells selected")
        }

        var snippets: [String] = []
        var noteCount = 0
        var imageCount = 0
        var foldedCount = 0
        for entry in targets {
            guard let c = document.doc.cell(at: entry.path) else { continue }
            let disp = (c.type == 6 ? (evaluated[entry.path] ?? c.text) : c.text)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !disp.isEmpty && snippets.count < 4 {
                snippets.append(disp)
            }
            if !c.note.isEmpty { noteCount += 1 }
            if c.image >= 0, c.image < document.doc.images.count { imageCount += 1 }
            if c.grid?.folded == true { foldedCount += 1 }
        }
        if !snippets.isEmpty {
            parts.append(snippets.joined(separator: "; "))
        }
        if noteCount > 0 {
            parts.append("\(noteCount) note\(noteCount == 1 ? "" : "s")")
        }
        if imageCount > 0 {
            parts.append("\(imageCount) image\(imageCount == 1 ? "" : "s")")
        }
        if foldedCount > 0 {
            parts.append("\(foldedCount) folded")
        }
        return parts.joined(separator: ", ")
    }

    private func buildCellAccessibilityElements(selectedOnly: Bool) -> [CanvasCellAccessibilityElement] {
        let evaluated = document.evaluatedFormulas()
        let selectedSet = Set(document.multiSelectedCellPaths(recursive: false).map(\.path))

        if selectedOnly {
            var elements: [CanvasCellAccessibilityElement] = []
            for (idx, entry) in document.multiSelectedCellPaths(recursive: false).prefix(256).enumerated() {
                guard let parentGrid = document.doc.cell(at: entry.parentGridPath)?.grid,
                      parentGrid.cols > 0,
                      let childIdx = entry.path.last,
                      let cell = document.doc.cell(at: entry.path) else {
                    continue
                }
                let col = childIdx % parentGrid.cols
                let row = childIdx / parentGrid.cols
                elements.append(
                    CanvasCellAccessibilityElement(
                        canvas: self,
                        cellPath: entry.path,
                        parentGridPath: entry.parentGridPath,
                        col: col,
                        row: row,
                        index: idx,
                        isSelected: true,
                        summary: summarizeCellForAccessibility(cell: cell, path: entry.path, col: col, row: row, evaluated: evaluated)
                    )
                )
            }
            return elements
        }

        let activeGridPath = document.doc.selection?.grid ?? document.doc.view
        guard let activeGrid = document.doc.cell(at: activeGridPath)?.grid, activeGrid.cols > 0 else {
            return []
        }

        let maxExposed = 256
        var candidateIndices: [Int] = []
        candidateIndices.reserveCapacity(min(activeGrid.cells.count, maxExposed))
        for i in 0..<min(activeGrid.cells.count, maxExposed) {
            candidateIndices.append(i)
        }
        // Ensure any selected cells in `activeGridPath` beyond index 255 are still included for VoiceOver.
        if activeGrid.cells.count > maxExposed {
            for selPath in selectedSet where selPath.count == activeGridPath.count + 1 && Array(selPath.dropLast()) == activeGridPath {
                if let last = selPath.last, last >= maxExposed, last < activeGrid.cells.count, !candidateIndices.contains(last) {
                    candidateIndices.append(last)
                }
            }
        }

        return candidateIndices.enumerated().map { elemIdx, cellIdx in
            let path = activeGridPath + [cellIdx]
            let col = cellIdx % activeGrid.cols
            let row = cellIdx / activeGrid.cols
            let cell = activeGrid.cells[cellIdx]
            return CanvasCellAccessibilityElement(
                canvas: self,
                cellPath: path,
                parentGridPath: activeGridPath,
                col: col,
                row: row,
                index: elemIdx,
                isSelected: selectedSet.contains(path),
                summary: summarizeCellForAccessibility(cell: cell, path: path, col: col, row: row, evaluated: evaluated)
            )
        }
    }

    internal func screenAccessibilityFrame(for cellPath: CellPath) -> NSRect {
        let layoutRoot = controller.currentLayout()
        guard let box = TreeSheetsLayout.box(for: cellPath, in: layoutRoot) else {
            let winRect = convert(bounds, to: nil)
            return window?.convertToScreen(winRect) ?? winRect
        }
        let topLeftRect = controller.presentedCamera.documentToScreen(box.frame)
        let localRect = appKitViewRect(fromTopLeftViewRect: topLeftRect)
        let winRect = convert(localRect, to: nil)
        return window?.convertToScreen(winRect) ?? winRect
    }

    internal func selectCellFromAccessibility(parentGridPath: CellPath, col: Int, row: Int) {
        window?.makeFirstResponder(self)
        delegate?.canvasDidActivate(document)
        document.choose(GridSelection(grid: parentGridPath, x: col, y: row, w: 1, h: 1))
        controller.revealSelection(animated: false)
        notifyDocumentMutatedAndRender()
    }

    override public func accessibilityPerformIncrement() -> Bool {
        guard controller.nudgeSelectedPicture(sign: 1, largeStep: false) else {
            return false
        }
        notifyDocumentMutatedAndRender()
        return true
    }

    override public func accessibilityPerformDecrement() -> Bool {
        guard controller.nudgeSelectedPicture(sign: -1, largeStep: false) else {
            return false
        }
        notifyDocumentMutatedAndRender()
        return true
    }
}

// MARK: - Child Cell Accessibility Element (`NSAccessibilityElement`)

@MainActor
public final class CanvasCellAccessibilityElement: NSAccessibilityElement {
    private weak var canvas: MetalCanvasView?
    public let cellPath: CellPath
    public let parentGridPath: CellPath
    public let col: Int
    public let row: Int
    private let elementIndex: Int
    private let selectedFlag: Bool
    private let summaryText: String

    init(
        canvas: MetalCanvasView,
        cellPath: CellPath,
        parentGridPath: CellPath,
        col: Int,
        row: Int,
        index: Int,
        isSelected: Bool,
        summary: String
    ) {
        self.canvas = canvas
        self.cellPath = cellPath
        self.parentGridPath = parentGridPath
        self.col = col
        self.row = row
        self.elementIndex = index
        self.selectedFlag = isSelected
        self.summaryText = summary
        super.init()
    }

    override public func accessibilityParent() -> Any? {
        canvas
    }

    override public func accessibilityRole() -> NSAccessibility.Role? {
        .cell
    }

    override public func accessibilityLabel() -> String? {
        "Cell (\(col + 1), \(row + 1))"
    }

    override public func accessibilityValue() -> Any? {
        summaryText
    }

    override public func accessibilityIndex() -> Int {
        elementIndex
    }

    override public func isAccessibilitySelected() -> Bool {
        selectedFlag
    }

    override public func accessibilityFrame() -> NSRect {
        canvas?.screenAccessibilityFrame(for: cellPath) ?? .zero
    }

    override public func accessibilityPerformPress() -> Bool {
        guard let canvas else { return false }
        canvas.selectCellFromAccessibility(parentGridPath: parentGridPath, col: col, row: row)
        return true
    }
}
