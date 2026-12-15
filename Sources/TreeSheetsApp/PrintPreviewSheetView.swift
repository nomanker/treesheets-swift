import AppKit
import CoreGraphics
import SwiftUI
import TreeSheetsCore
import TreeSheetsMetal

struct PrintPreviewSheetView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    var windowSize: CGSize = CGSize(width: 1100, height: 780)

    @State private var renderedPDFData: Data? = nil
    @State private var pageDimensionsPoints: CGSize = PrintPaperSize.a4.sizeInPoints
    @State private var currentPageIndex: Int = 1
    @State private var totalPages: Int = 1
    @State private var errorMessage: String = ""

    var body: some View {
        let _ = workbench.revisionToken
        let stageWidth = min(max(240, windowSize.width * 0.74), 840)
        let stageInnerWidth = max(120, stageWidth - 24)
        let maxPaperHeight = max(120, windowSize.height * 0.82 - 60)
        let aspect = max(0.1, pageDimensionsPoints.width / max(1.0, pageDimensionsPoints.height))
        let paperWidth = min(stageInnerWidth, maxPaperHeight * aspect)
        let paperHeight = max(80, paperWidth / aspect)

        VStack(spacing: 0) {
            // Header (`PrintPreview.tsx` lines 28–50 & `style.css` lines 546–563)
            HStack(spacing: 6) {
                Text(localization.tr("Print Preview"))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(WorkbenchPalette.text)
                    .accessibilityAddTraits(.isHeader)

                Spacer()

                if totalPages > 1 {
                    HStack(spacing: 4) {
                        WorkbenchPanelButton(
                            title: "◀",
                            disabled: currentPageIndex <= 1,
                            horizontalPadding: 8
                        ) {
                            currentPageIndex = max(1, currentPageIndex - 1)
                        }
                        Text("\(currentPageIndex) / \(totalPages)")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(WorkbenchPalette.text)
                            .frame(minWidth: 44)
                        WorkbenchPanelButton(
                            title: "▶",
                            disabled: currentPageIndex >= totalPages,
                            horizontalPadding: 8
                        ) {
                            currentPageIndex = min(totalPages, currentPageIndex + 1)
                        }
                    }
                    .padding(.trailing, 6)
                }

                WorkbenchPanelButton(
                    title: localization.tr("Print"),
                    primary: true,
                    disabled: renderedPDFData == nil,
                    horizontalPadding: 12
                ) {
                    workbench.printActiveDocument()
                }

                WorkbenchPanelButton(
                    title: localization.tr("Close"),
                    horizontalPadding: 12
                ) {
                    workbench.closePrintPreview()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(WorkbenchPalette.chrome)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(WorkbenchPalette.line)
                    .frame(height: 1)
            }

            // Shaded `#888` Paper Stage + Synchronous Vector PDF Paper (`style.css` lines 564–582)
            ZStack {
                Color(.sRGB, red: Double(0x88) / 255.0, green: Double(0x88) / 255.0, blue: Double(0x88) / 255.0, opacity: 1.0)

                if !errorMessage.isEmpty {
                    Text(errorMessage)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(16)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.85)))
                } else if let pdfData = renderedPDFData {
                    SynchronousVectorPDFPageRepresentable(pdfData: pdfData, pageIndex: currentPageIndex)
                        .frame(width: paperWidth, height: paperHeight)
                        .background(Color.white)
                        .shadow(color: Color.black.opacity(0.33), radius: 2.5, x: 0, y: 1)
                }
            }
            .frame(width: stageWidth, height: paperHeight + 24)
        }
        .frame(width: stageWidth)
        .background(WorkbenchPalette.chrome)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(WorkbenchPalette.line, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.22), radius: 14, x: 0, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityLabel(localization.tr("Print Preview"))
        .onAppear {
            if workbench.mainWindow?.firstResponder is MetalCanvasView {
                workbench.mainWindow?.makeFirstResponder(nil)
            }
            regeneratePreview()
        }
        .onChange(of: workbench.revisionToken) { _, _ in
            regeneratePreview()
        }
        .onKeyPress(.leftArrow) {
            guard totalPages > 1 else { return .ignored }
            currentPageIndex = max(1, currentPageIndex - 1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard totalPages > 1 else { return .ignored }
            currentPageIndex = min(totalPages, currentPageIndex + 1)
            return .handled
        }
        .onKeyPress(.escape) {
            workbench.closePrintPreview()
            return .handled
        }
        .onExitCommand {
            workbench.closePrintPreview()
        }
    }

    private func regeneratePreview() {
        guard let doc = workbench.activeDocument else { return }
        do {
            let pdfData = try workbench.renderVectorPDFData(for: doc, usePrintSettings: true)
            if let provider = CGDataProvider(data: pdfData as CFData),
               let cgPDF = CGPDFDocument(provider),
               let firstPage = cgPDF.page(at: 1) {
                totalPages = max(1, cgPDF.numberOfPages)
                currentPageIndex = max(1, min(totalPages, currentPageIndex))
                let box = firstPage.getBoxRect(.mediaBox)
                if box.width > 1 && box.height > 1 {
                    pageDimensionsPoints = box.size
                }
            } else {
                totalPages = 1
                currentPageIndex = 1
                let metrics = try TreeSheetsVectorPDFRenderer.computePageMetrics(
                    documentSize: CGSize(width: 400, height: 400),
                    settings: doc.printing
                )
                pageDimensionsPoints = metrics.pageSize
            }
            renderedPDFData = pdfData
            errorMessage = ""
        } catch {
            errorMessage = localization.tr(error.localizedDescription)
        }
    }
}

// MARK: - Synchronous CoreGraphics Vector PDF Page View (Zero Async Tile Lag, Full 2x Retina Crispness)

private struct SynchronousVectorPDFPageRepresentable: NSViewRepresentable {
    let pdfData: Data
    let pageIndex: Int

    func makeNSView(context: Context) -> SynchronousVectorPDFPageNSView {
        let view = SynchronousVectorPDFPageNSView()
        view.pageIndex = pageIndex
        view.pdfData = pdfData
        return view
    }

    func updateNSView(_ nsView: SynchronousVectorPDFPageNSView, context: Context) {
        if nsView.pageIndex != pageIndex {
            nsView.pageIndex = pageIndex
        }
        if nsView.pdfData != pdfData {
            nsView.pdfData = pdfData
        }
    }
}

private final class SynchronousVectorPDFPageNSView: NSView {
    var pageIndex: Int = 1 {
        didSet {
            if oldValue != pageIndex {
                needsDisplay = true
            }
        }
    }

    var pdfData: Data = Data() {
        didSet {
            if let provider = CGDataProvider(data: pdfData as CFData) {
                cgPDFDocument = CGPDFDocument(provider)
            } else {
                cgPDFDocument = nil
            }
            needsDisplay = true
        }
    }

    private var cgPDFDocument: CGPDFDocument? = nil

    override var isOpaque: Bool {
        true
    }

    override func isAccessibilityElement() -> Bool {
        true
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .image
    }

    override func accessibilityLabel() -> String? {
        "Print Preview Page \(pageIndex)"
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()

        guard let ctx = NSGraphicsContext.current?.cgContext,
              let doc = cgPDFDocument else {
            return
        }
        let clampedPage = max(1, min(doc.numberOfPages, pageIndex))
        guard let page = doc.page(at: clampedPage) else {
            return
        }

        let mediaBox = page.getBoxRect(.mediaBox)
        guard mediaBox.width > 0.5, mediaBox.height > 0.5, bounds.width > 0.5, bounds.height > 0.5 else {
            return
        }

        ctx.saveGState()
        ctx.interpolationQuality = .high
        let sx = bounds.width / mediaBox.width
        let sy = bounds.height / mediaBox.height
        let scale = min(sx, sy)
        let drawnW = mediaBox.width * scale
        let drawnH = mediaBox.height * scale
        let offsetX = (bounds.width - drawnW) * 0.5 - mediaBox.minX * scale
        let offsetY = (bounds.height - drawnH) * 0.5 - mediaBox.minY * scale
        ctx.translateBy(x: offsetX, y: offsetY)
        ctx.scaleBy(x: scale, y: scale)
        ctx.drawPDFPage(page)
        ctx.restoreGState()
    }
}
