import AppKit
import SwiftUI
import TreeSheetsCore

public extension Notification.Name {
    static let treeSheetsFocusActiveCanvas = Notification.Name("TreeSheetsFocusActiveCanvas")
}

@MainActor
public protocol MetalCanvasDelegate: AnyObject {
    /// Whether this delegate handles workbench command IDs passed to `canvas(_:didRequestCommand:recursive:)`.
    var handlesCanvasCommands: Bool { get }
    /// Called when the user clicks or focuses this canvas pane in a split layout.
    func canvasDidActivate(_ document: SheetDocument)
    /// Called whenever an interactive edit, selection, zoom, or resize mutates `document`.
    func canvasDidMutateDocument(_ document: SheetDocument)
    /// Called when a canvas shortcut or context action requests a workbench-level command (e.g. "OPEN", "SAVE", "FIND", "REPLACE", "HYPERLINK", "EDITNOTE", "IMAGE").
    func canvas(_ document: SheetDocument, didRequestCommand commandID: String, recursive: Bool)
    /// Called when the user clicks an external hyperlink in a cell.
    func canvas(_ document: SheetDocument, didOpenExternalLink urlString: String)
    /// Called when external files (`.cts`, images, XML/CSV/OPML) are dropped onto the canvas.
    func canvas(_ document: SheetDocument, didDropFileURLs urls: [URL])
    /// Called when an image is inserted directly on the canvas so the workbench can update workbench-wide `lastPicture`.
    func canvas(_ document: SheetDocument, didInsertPicture picture: TreeSheetsCore.Picture)
    /// Optional delegate hook supplying the localized `Edit` context menu (`tagPopup == false`) or Quick Tag popup menu (`tagPopup == true`).
    func canvasContextMenu(for document: SheetDocument, tagPopup: Bool) -> NSMenu?
    /// Called when the hovered non-thin cell selection changes (or becomes `nil` on mouse exit / blank margin)
    /// for live Status Bar preview (`upstream/src/tscanvas.h:102-104`, `tsframe.h:2431-2462`).
    func canvas(_ document: SheetDocument, didHoverSelection selection: GridSelection?)
    /// Called when a direct canvas gesture (wheel resize/zoom, pinch zoom) produces a localized status message
    /// (`upstream/src/tscanvas.h:338-339, 369-370`, `document.h:1376-1436`).
    func canvas(_ document: SheetDocument, didReportStatus message: String)
}

public extension MetalCanvasDelegate {
    var handlesCanvasCommands: Bool { true }
    func canvasDidActivate(_ document: SheetDocument) {}
    func canvasDidMutateDocument(_ document: SheetDocument) {}
    func canvas(_ document: SheetDocument, didRequestCommand commandID: String, recursive: Bool) {}
    func canvas(_ document: SheetDocument, didOpenExternalLink urlString: String) {}
    func canvas(_ document: SheetDocument, didDropFileURLs urls: [URL]) {}
    func canvas(_ document: SheetDocument, didInsertPicture picture: TreeSheetsCore.Picture) {}
    func canvasContextMenu(for document: SheetDocument, tagPopup: Bool) -> NSMenu? { nil }
    func canvas(_ document: SheetDocument, didHoverSelection selection: GridSelection?) {}
    func canvas(_ document: SheetDocument, didReportStatus message: String) {}
}

public struct CanvasHostConfiguration: Equatable {
    public var viewOptions: ViewOptions
    public var zoomWheel: Bool
    public var hoverZoom: Bool
    public var inverted: Bool
    public var flatCopy: Bool
    public var defaultJPEG: Bool
    public var defaultColumnWidth: Int
    public var isFocusedPane: Bool
    public var revisionToken: Int
    /// Active `HierarchyTransitionPlugin` identifier (default: `"smoothCameraZoom"`).
    public var hierarchyTransitionPluginID: String
    /// Duration scale multiplier applied to `plugin.defaultDuration` (clamped safely to `0.4...2.5`;
    /// `0.65` = Fast, `1.0` = Smooth default, `1.45` = Cinematic).
    public var hierarchyTransitionDurationScale: Double
    /// Whether interactive 120Hz hierarchy transition animations are active (disable for deterministic snapshot rendering).
    public var animationsEnabled: Bool

    public init(
        viewOptions: ViewOptions = ViewOptions(),
        zoomWheel: Bool = false,
        hoverZoom: Bool = false,
        inverted: Bool = false,
        flatCopy: Bool = false,
        defaultJPEG: Bool = false,
        defaultColumnWidth: Int = 80,
        isFocusedPane: Bool = true,
        revisionToken: Int = 0,
        hierarchyTransitionPluginID: String = SmoothCameraZoomTransitionPlugin.pluginID,
        hierarchyTransitionDurationScale: Double = HierarchyTransitionSpeedPreset.defaultDurationScale,
        animationsEnabled: Bool = true
    ) {
        self.viewOptions = viewOptions
        self.zoomWheel = zoomWheel
        self.hoverZoom = hoverZoom
        self.inverted = inverted
        self.flatCopy = flatCopy
        self.defaultJPEG = defaultJPEG
        self.defaultColumnWidth = defaultColumnWidth
        self.isFocusedPane = isFocusedPane
        self.revisionToken = revisionToken
        self.hierarchyTransitionPluginID = hierarchyTransitionPluginID
        self.hierarchyTransitionDurationScale = HierarchyTransitionSpeedPreset.clampDurationScale(hierarchyTransitionDurationScale)
        self.animationsEnabled = animationsEnabled
    }
}

/// Callback closure adapter so SwiftUI views can bind `TreeSheetsMetalCanvas` without boilerplate delegate classes.
@MainActor
public final class ClosureMetalCanvasDelegate: MetalCanvasDelegate {
    public var onActivate: ((SheetDocument) -> Void)?
    public var onMutate: ((SheetDocument) -> Void)?
    public var onCommand: ((SheetDocument, String, Bool) -> Void)?
    public var onOpenExternalLink: ((SheetDocument, String) -> Void)?
    public var onDropFiles: ((SheetDocument, [URL]) -> Void)?
    public var onInsertPicture: ((SheetDocument, TreeSheetsCore.Picture) -> Void)?
    public var onContextMenu: ((SheetDocument, Bool) -> NSMenu?)?
    public var onHoverSelection: ((SheetDocument, GridSelection?) -> Void)?
    public var onStatusMessage: ((SheetDocument, String) -> Void)?

    public init(
        onActivate: ((SheetDocument) -> Void)? = nil,
        onMutate: ((SheetDocument) -> Void)? = nil,
        onCommand: ((SheetDocument, String, Bool) -> Void)? = nil,
        onOpenExternalLink: ((SheetDocument, String) -> Void)? = nil,
        onDropFiles: ((SheetDocument, [URL]) -> Void)? = nil,
        onInsertPicture: ((SheetDocument, TreeSheetsCore.Picture) -> Void)? = nil,
        onContextMenu: ((SheetDocument, Bool) -> NSMenu?)? = nil,
        onHoverSelection: ((SheetDocument, GridSelection?) -> Void)? = nil,
        onStatusMessage: ((SheetDocument, String) -> Void)? = nil
    ) {
        self.onActivate = onActivate
        self.onMutate = onMutate
        self.onCommand = onCommand
        self.onOpenExternalLink = onOpenExternalLink
        self.onDropFiles = onDropFiles
        self.onInsertPicture = onInsertPicture
        self.onContextMenu = onContextMenu
        self.onHoverSelection = onHoverSelection
        self.onStatusMessage = onStatusMessage
    }

    public var handlesCanvasCommands: Bool {
        onCommand != nil
    }

    public func canvasDidActivate(_ document: SheetDocument) {
        onActivate?(document)
    }

    public func canvasDidMutateDocument(_ document: SheetDocument) {
        onMutate?(document)
    }

    public func canvas(_ document: SheetDocument, didRequestCommand commandID: String, recursive: Bool) {
        onCommand?(document, commandID, recursive)
    }

    public func canvas(_ document: SheetDocument, didOpenExternalLink urlString: String) {
        onOpenExternalLink?(document, urlString)
    }

    public func canvas(_ document: SheetDocument, didDropFileURLs urls: [URL]) {
        onDropFiles?(document, urls)
    }

    public func canvas(_ document: SheetDocument, didInsertPicture picture: TreeSheetsCore.Picture) {
        onInsertPicture?(document, picture)
    }

    public func canvasContextMenu(for document: SheetDocument, tagPopup: Bool) -> NSMenu? {
        onContextMenu?(document, tagPopup)
    }

    public func canvas(_ document: SheetDocument, didHoverSelection selection: GridSelection?) {
        onHoverSelection?(document, selection)
    }

    public func canvas(_ document: SheetDocument, didReportStatus message: String) {
        onStatusMessage?(document, message)
    }
}

/// SwiftUI bridge hosting the 120Hz Apple Metal 2D interactive TreeSheets canvas (`MetalCanvasView`).
/// Note: `CanvasBridge.swift` provides the stable public SwiftUI contract used by `TreeSheetsApp`;
/// `MetalCanvasView` provides the full `CAMetalLayer` + `NSTextInputClient` + gesture implementation.
@MainActor
public struct TreeSheetsMetalCanvas: NSViewRepresentable {
    public static let focusActiveCanvasNotification = Notification.Name.treeSheetsFocusActiveCanvas

    public let document: SheetDocument
    public let configuration: CanvasHostConfiguration
    public let onActivate: ((SheetDocument) -> Void)?
    public let onMutate: ((SheetDocument) -> Void)?
    public let onCommand: ((SheetDocument, String, Bool) -> Void)?
    public let onOpenExternalLink: ((SheetDocument, String) -> Void)?
    public let onDropFiles: ((SheetDocument, [URL]) -> Void)?
    public let onInsertPicture: ((SheetDocument, TreeSheetsCore.Picture) -> Void)?
    public let onContextMenu: ((SheetDocument, Bool) -> NSMenu?)?
    public let onHoverSelection: ((SheetDocument, GridSelection?) -> Void)?
    public let onStatusMessage: ((SheetDocument, String) -> Void)?

    public init(
        document: SheetDocument,
        configuration: CanvasHostConfiguration = CanvasHostConfiguration(),
        onActivate: ((SheetDocument) -> Void)? = nil,
        onMutate: ((SheetDocument) -> Void)? = nil,
        onCommand: ((SheetDocument, String, Bool) -> Void)? = nil,
        onOpenExternalLink: ((SheetDocument, String) -> Void)? = nil,
        onDropFiles: ((SheetDocument, [URL]) -> Void)? = nil,
        onInsertPicture: ((SheetDocument, TreeSheetsCore.Picture) -> Void)? = nil,
        onContextMenu: ((SheetDocument, Bool) -> NSMenu?)? = nil,
        onHoverSelection: ((SheetDocument, GridSelection?) -> Void)? = nil,
        onStatusMessage: ((SheetDocument, String) -> Void)? = nil
    ) {
        self.document = document
        self.configuration = configuration
        self.onActivate = onActivate
        self.onMutate = onMutate
        self.onCommand = onCommand
        self.onOpenExternalLink = onOpenExternalLink
        self.onDropFiles = onDropFiles
        self.onInsertPicture = onInsertPicture
        self.onContextMenu = onContextMenu
        self.onHoverSelection = onHoverSelection
        self.onStatusMessage = onStatusMessage
    }

    @MainActor
    public final class Coordinator {
        let delegateProxy = ClosureMetalCanvasDelegate()
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeNSView(context: Context) -> NSView {
        updateDelegate(context.coordinator.delegateProxy)
        return makeMetalCanvasNSView(
            document: document,
            configuration: configuration,
            delegate: context.coordinator.delegateProxy
        )
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        updateDelegate(context.coordinator.delegateProxy)
        updateMetalCanvasNSView(
            nsView,
            document: document,
            configuration: configuration,
            delegate: context.coordinator.delegateProxy
        )
    }

    private func updateDelegate(_ proxy: ClosureMetalCanvasDelegate) {
        proxy.onActivate = onActivate
        proxy.onMutate = onMutate
        proxy.onCommand = onCommand
        proxy.onOpenExternalLink = onOpenExternalLink
        proxy.onDropFiles = onDropFiles
        proxy.onInsertPicture = onInsertPicture
        proxy.onContextMenu = onContextMenu
        proxy.onHoverSelection = onHoverSelection
        proxy.onStatusMessage = onStatusMessage
    }
}
