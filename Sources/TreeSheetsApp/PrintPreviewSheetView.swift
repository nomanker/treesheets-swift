import AppKit
import PDFKit
import SwiftUI
import TreeSheetsCore
import TreeSheetsMetal

struct PrintPreviewSheetView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization

    @State private var selectedPaper: PrintPaperSize = .a4
    @State private var isLandscape: Bool = false
    @State private var marginMM: Double = 0
    @State private var scaleWidthPx: Double = 0
    @State private var renderedPDFData: Data? = nil
    @State private var pageDimensionsPoints: CGSize = PrintPaperSize.a4.sizeInPoints
    @State private var errorMessage: String = ""

    var body: some View {
        VStack(spacing: 0) {
            // Header (`PrintPreview.tsx` lines 28–50 & `style.css` lines 546–563)
            HStack(spacing: 8) {
                Text(localization.tr("Print Preview"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WorkbenchPalette.text)

                Text("\(Int(pageDimensionsPoints.width.rounded())) × \(Int(pageDimensionsPoints.height.rounded())) pt")
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(WorkbenchPalette.secondary)

                Spacer()

                WorkbenchPanelButton(
                    title: localization.tr("Print…"),
                    primary: true,
                    disabled: renderedPDFData == nil
                ) {
                    workbench.printActiveDocument()
                }

                WorkbenchPanelButton(
                    title: localization.tr("Export PDF…"),
                    disabled: renderedPDFData == nil
                ) {
                    workbench.runCommand("EXPPDF")
                }

                WorkbenchPanelButton(
                    title: localization.tr("Close")
                ) {
                    workbench.closePrintPreview()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(WorkbenchPalette.chrome)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(WorkbenchPalette.line)
                    .frame(height: 1)
            }

            // Inline Quick Controls Bar (Paper Size / Orientation / Margin mm / Scale px)
            HStack(spacing: 14) {
                HStack(spacing: 6) {
                    Text(localization.tr("Paper size"))
                        .font(.system(size: 12))
                        .foregroundStyle(WorkbenchPalette.secondary)
                    Picker("", selection: $selectedPaper) {
                        ForEach(PrintPaperSize.allCases, id: \.self) { paper in
                            Text(paper.rawValue).tag(paper)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 96)
                }

                Picker("", selection: $isLandscape) {
                    Text(localization.tr("Portrait")).tag(false)
                    Text(localization.tr("Landscape")).tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 156)

                HStack(spacing: 5) {
                    Text(localization.tr("Margins (mm)"))
                        .font(.system(size: 12))
                        .foregroundStyle(WorkbenchPalette.secondary)
                    Stepper(
                        value: $marginMM,
                        in: 0...80,
                        step: 2
                    ) {
                        Text("\(Int(marginMM.rounded()))")
                            .font(.system(size: 12).monospacedDigit())
                            .frame(minWidth: 22, alignment: .trailing)
                    }
                }

                HStack(spacing: 5) {
                    Text(localization.tr("Scale (px)"))
                        .font(.system(size: 12))
                        .foregroundStyle(WorkbenchPalette.secondary)
                    Stepper(
                        value: $scaleWidthPx,
                        in: 0...5000,
                        step: 100
                    ) {
                        Text(scaleWidthPx <= 0 ? localization.tr("Auto") : "\(Int(scaleWidthPx.rounded()))")
                            .font(.system(size: 12).monospacedDigit())
                            .frame(minWidth: 38, alignment: .trailing)
                    }
                }

                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(WorkbenchPalette.subtle)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(WorkbenchPalette.line)
                    .frame(height: 1)
            }

            // Shaded Paper Backdrop + Live Vector `PDFKit.PDFView` (`style.css` lines 564–582)
            ZStack {
                Color(nsColor: NSColor(srgbRed: 0.533, green: 0.533, blue: 0.533, alpha: 1.0))

                if !errorMessage.isEmpty {
                    Text(errorMessage)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(16)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.85)))
                } else if let pdfData = renderedPDFData {
                    GeometryReader { geo in
                        let availW = max(120, geo.size.width - 28)
                        let availH = max(120, geo.size.height - 28)
                        let aspect = max(0.1, pageDimensionsPoints.width / max(1.0, pageDimensionsPoints.height))
                        let fittedW = min(availW, availH * aspect)
                        let fittedH = max(80, fittedW / aspect)

                        ZStack {
                            VectorPDFKitRepresentable(pdfData: pdfData)
                                .frame(width: fittedW, height: fittedH)
                                .background(Color.white)
                                .shadow(color: Color.black.opacity(0.32), radius: 5, x: 0, y: 2)
                        }
                        .frame(width: geo.size.width, height: geo.size.height)
                    }
                }
            }
            .frame(minWidth: 680, idealWidth: 820, maxWidth: .infinity, minHeight: 460, idealHeight: 580, maxHeight: .infinity)
        }
        .onAppear {
            loadInitialSettings()
            regeneratePreview()
        }
        .onChange(of: selectedPaper) { _, _ in applySettingsAndRegenerate() }
        .onChange(of: isLandscape) { _, _ in applySettingsAndRegenerate() }
        .onChange(of: marginMM) { _, _ in applySettingsAndRegenerate() }
        .onChange(of: scaleWidthPx) { _, _ in applySettingsAndRegenerate() }
        .onExitCommand {
            workbench.closePrintPreview()
        }
    }

    private func loadInitialSettings() {
        guard let doc = workbench.activeDocument else { return }
        selectedPaper = doc.printing.paper
        isLandscape = doc.printing.landscape
        marginMM = doc.printing.marginMM
        scaleWidthPx = doc.printing.scaleWidthPixels
    }

    private func applySettingsAndRegenerate() {
        guard let doc = workbench.activeDocument else { return }
        let candidate = PrintSettings(
            paper: selectedPaper,
            landscape: isLandscape,
            marginMM: max(0, marginMM),
            scaleWidthPixels: max(0, scaleWidthPx)
        )
        do {
            let metrics = try TreeSheetsVectorPDFRenderer.computePageMetrics(
                documentSize: CGSize(width: 400, height: 400),
                settings: candidate
            )
            doc.printing = candidate
            pageDimensionsPoints = metrics.pageSize
            errorMessage = ""
            regeneratePreview()
        } catch {
            errorMessage = localization.tr("The margins must leave space on the page.")
        }
    }

    private func regeneratePreview() {
        guard let doc = workbench.activeDocument else { return }
        do {
            let metrics = try TreeSheetsVectorPDFRenderer.computePageMetrics(
                documentSize: CGSize(width: 400, height: 400),
                settings: doc.printing
            )
            pageDimensionsPoints = metrics.pageSize
            renderedPDFData = try workbench.renderVectorPDFData(for: doc, usePrintSettings: true)
            errorMessage = ""
        } catch {
            errorMessage = localization.tr(error.localizedDescription)
        }
    }
}

private struct VectorPDFKitRepresentable: NSViewRepresentable {
    let pdfData: Data

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePage
        view.displaysPageBreaks = false
        view.backgroundColor = .white
        view.document = PDFDocument(data: pdfData)
        return view
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        nsView.document = PDFDocument(data: pdfData)
        nsView.autoScales = true
    }
}
