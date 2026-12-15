import AppKit
import TreeSheetsCore

@MainActor
func makeMetalCanvasNSView(
    document: SheetDocument,
    configuration: CanvasHostConfiguration,
    delegate: MetalCanvasDelegate?
) -> NSView {
    let view = NSView(frame: .zero)
    view.wantsLayer = true
    return view
}

@MainActor
func updateMetalCanvasNSView(
    _ view: NSView,
    document: SheetDocument,
    configuration: CanvasHostConfiguration,
    delegate: MetalCanvasDelegate?
) {
    _ = (view, document, configuration, delegate)
}
