import Foundation
import CoreGraphics
import AppKit
@_exported import enum TreeSheetsCore.TreeSheetsVectorSVGRenderer
import TreeSheetsCore

/// `TreeSheetsMetal` vector SVG print-page integration (`PrintPage`).
public extension TreeSheetsVectorSVGRenderer {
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
