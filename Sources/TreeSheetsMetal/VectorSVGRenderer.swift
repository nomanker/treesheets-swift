import Foundation
import CoreGraphics
import AppKit
@_exported import enum TreeSheetsCore.TreeSheetsVectorSVGRenderer
import TreeSheetsCore

/// `TreeSheetsMetal` vector SVG integration & selection-crop helpers (`EXPSVG` / `COPYSVG` / `PrintPage`).
public extension TreeSheetsVectorSVGRenderer {
    /// Renders selection-cropped vector SVG (`COPYSVG`) for `selection` (or the active `sheet.selection`),
    /// falling back to the full view when `selection` is `nil`.
    static func renderSelectionSVG(
        sheet: Sheet,
        layoutRoot: LayoutBox,
        options: ViewOptions = ViewOptions(),
        formulaResults: [CellPath: String] = [:],
        selection explicitSelection: GridSelection? = nil,
        includeLinks: Bool = true
    ) throws -> String {
        let sel = explicitSelection ?? sheet.selection
        var cropRect: CGRect? = nil
        if let sel {
            if sel.isThin {
                throw TreeSheetsError.invalidDimensions("This operation doesn't work on thin selections.")
            }
            cropRect = TreeSheetsLayout.selectionRect(for: sel, in: layoutRoot, sheet: sheet)
        }
        return renderSVG(
            sheet: sheet,
            layoutRoot: layoutRoot,
            options: options,
            formulaResults: formulaResults,
            cropRect: cropRect,
            includeLinks: includeLinks
        )
    }

    /// Wraps a rendered vector SVG document into a centered `PrintPage` matching `workbench.ts` `page()` (`printing.ts` `printPage`).
    static func renderPrintPage(
        sheet: Sheet,
        options: ViewOptions = ViewOptions(),
        settings: PrintSettings? = nil,
        filter: Set<CellPath>? = nil,
        formulaResults: [CellPath: String]? = nil
    ) throws -> PrintPage {
        var printOpts = options
        if settings == nil {
            printOpts.pdf = true
        }
        let evaluated = formulaResults ?? TreeSheetsFormulas.evaluateAll(in: sheet)
        let root = TreeSheetsLayout.layout(
            sheet: sheet,
            options: printOpts,
            filter: filter,
            formulaResults: evaluated
        )
        let docSize = TreeSheetsLayout.documentSize(for: root)
        let svg = renderSVG(
            sheet: sheet,
            layoutRoot: root,
            options: printOpts,
            formulaResults: evaluated,
            cropRect: nil,
            includeLinks: true
        )
        return try TreeSheetsPrinting.printPage(
            svg: svg,
            width: max(1.0, Double(docSize.width)),
            height: max(1.0, Double(docSize.height)),
            settings: settings
        )
    }
}
