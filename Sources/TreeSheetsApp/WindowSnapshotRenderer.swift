import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import TreeSheetsCore
import TreeSheetsMetal
import UniformTypeIdentifiers

// MARK: - Deterministic 2x Retina Full-Window Composite Snapshot Renderer (`--render-visual-suite`)

@MainActor
enum WindowSnapshotRenderer {

    struct SnapshotSpec {
        let filename: String
        let pointSize: CGSize
        let isDark: Bool
        let configure: @MainActor (WorkbenchState, URL, URL) throws -> Void
    }

    /// Parses `--render-visual-suite=<dir>` or `--render-visual-suite <dir>` from CLI arguments.
    nonisolated static func parseOutputDirectory(arguments: [String] = Array(CommandLine.arguments.dropFirst())) -> URL? {
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg.hasPrefix("--render-visual-suite=") {
                let raw = String(arg.dropFirst("--render-visual-suite=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    let expanded = (raw as NSString).expandingTildeInPath
                    return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
                }
            } else if arg == "--render-visual-suite", idx + 1 < arguments.count {
                let raw = arguments[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    let expanded = (raw as NSString).expandingTildeInPath
                    return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
                }
            }
            idx += 1
        }
        return nil
    }

    /// Renders all 6 canonical Light/Dark 2x Retina full-window PNGs (`swift-1-...` through `swift-6-...`) offscreen without stealing focus.
    static func renderVisualSuite(to outputDirectory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        guard let tutorialSrc = AppResources.exampleURL(named: "tutorial-zh.cts"),
              let personnelSrc = AppResources.exampleURL(named: "personel_file.cts") else {
            throw TreeSheetsError.corruptedFile("Bundled reference examples tutorial-zh.cts / personel_file.cts not found.")
        }

        let tempRoot = fm.temporaryDirectory.appendingPathComponent("treesheets-visual-suite-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempRoot)
        }

        let specs: [SnapshotSpec] = [
            // 1) 1200x800, Light, tutorial-zh.cts, Format Inspector open + Find/Replace bar expanded
            SnapshotSpec(
                filename: "swift-1-light-inspector-find.png",
                pointSize: CGSize(width: 1200, height: 800),
                isDark: false
            ) { wb, tutorialURL, _ in
                guard let doc = try wb.openDocument(at: tutorialURL, addToRecent: false) else {
                    throw TreeSheetsError.corruptedFile("Failed to open tutorial-zh.cts")
                }
                selectCell(in: doc, at: [0])
                wb.inspectorOpen = true
                wb.findMode = .replace
                wb.settings.viewOptions.search = "TreeSheets"
                wb.replaceText = ""
                wb.bumpRevision()
            },

            // 2) 1200x800, Dark, tutorial-zh.cts, Format Inspector open + "Cell fill" 41-color swatch popover expanded
            SnapshotSpec(
                filename: "swift-2-dark-palette.png",
                pointSize: CGSize(width: 1200, height: 800),
                isDark: true
            ) { wb, tutorialURL, _ in
                guard let doc = try wb.openDocument(at: tutorialURL, addToRecent: false) else {
                    throw TreeSheetsError.corruptedFile("Failed to open tutorial-zh.cts")
                }
                selectCell(in: doc, at: [0])
                wb.inspectorOpen = true
                wb.activeInspectorPicker = .cell
                wb.bumpRevision()
            },

            // 3) 1200x800, Light, personel_file.cts, zoomed into [0], photo cell [0, 2] selected + Format Inspector Image section
            SnapshotSpec(
                filename: "swift-3-personnel-photo.png",
                pointSize: CGSize(width: 1200, height: 800),
                isDark: false
            ) { wb, _, personnelURL in
                guard let doc = try wb.openDocument(at: personnelURL, addToRecent: false) else {
                    throw TreeSheetsError.corruptedFile("Failed to open personel_file.cts")
                }
                selectCell(in: doc, at: [0])
                _ = doc.zoom(1)
                selectCell(in: doc, at: [0, 2])
                wb.inspectorOpen = true
                wb.bumpRevision()
            },

            // 4) 1200x800, Light, 2-pane horizontal split (left tutorial-zh.cts overview, right personel_file.cts dirty *)
            SnapshotSpec(
                filename: "swift-4-split-panes.png",
                pointSize: CGSize(width: 1200, height: 800),
                isDark: false
            ) { wb, tutorialURL, personnelURL in
                guard let tutDoc = try wb.openDocument(at: tutorialURL, addToRecent: false),
                      let persDoc = try wb.openDocument(at: personnelURL, addToRecent: false) else {
                    throw TreeSheetsError.corruptedFile("Failed to open split pane documents")
                }
                selectCell(in: tutDoc, at: [0])
                wb.moveTab(persDoc.id, to: tutDoc.id, position: .right)
                wb.activateDocument(persDoc, focusCanvas: false)
                persDoc.change {
                    persDoc.doc.root.modifyCell(at: [0, 0]) { cell in
                        TreeSheetsRichText.updateText(&cell, next: cell.text + " ")
                    }
                }
                selectCell(in: persDoc, at: [0])
                wb.inspectorOpen = false
                wb.bumpRevision()
            },

            // 5) 650x760, Light, narrow responsive (< 720pt) compact toolbar + floating Format Inspector overlay
            SnapshotSpec(
                filename: "swift-5-narrow-overlay.png",
                pointSize: CGSize(width: 650, height: 760),
                isDark: false
            ) { wb, tutorialURL, _ in
                guard let doc = try wb.openDocument(at: tutorialURL, addToRecent: false) else {
                    throw TreeSheetsError.corruptedFile("Failed to open tutorial-zh.cts")
                }
                selectCell(in: doc, at: [0])
                wb.inspectorOpen = true
                wb.bumpRevision()
            },

            // 6) 1100x780, Light, Print Preview modal open on personel_file.cts
            SnapshotSpec(
                filename: "swift-6-print-preview.png",
                pointSize: CGSize(width: 1100, height: 780),
                isDark: false
            ) { wb, _, personnelURL in
                guard let doc = try wb.openDocument(at: personnelURL, addToRecent: false) else {
                    throw TreeSheetsError.corruptedFile("Failed to open personel_file.cts")
                }
                selectCell(in: doc, at: [0])
                wb.showPrintPreview = true
                wb.bumpRevision()
            }
        ]

        for (index, spec) in specs.enumerated() {
            let sceneDir = tempRoot.appendingPathComponent("scene-\(index + 1)", isDirectory: true)
            let profileDir = sceneDir.appendingPathComponent("profile", isDirectory: true)
            try fm.createDirectory(at: profileDir, withIntermediateDirectories: true)

            let tutorialCopy = sceneDir.appendingPathComponent("tutorial-zh.cts")
            let personnelCopy = sceneDir.appendingPathComponent("personel_file.cts")
            try fm.copyItem(at: tutorialSrc, to: tutorialCopy)
            try fm.copyItem(at: personnelSrc, to: personnelCopy)

            let launchCfg = LaunchConfiguration(
                userDataDirectory: profileDir,
                isolated: true,
                minimized: false,
                headless: true
            )
            let loc = AppLocalization()
            loc.setLanguage("en")
            let wb = WorkbenchState(launchConfig: launchCfg, localization: loc)
            wb.pasteboard = SimulatedPasteboardAdapter()
            wb.settings.languagePreference = "en"
            wb.settings.bottomTabs = true
            wb.localization.setLanguage("en")

            try spec.configure(wb, tutorialCopy, personnelCopy)

            let outURL = outputDirectory.appendingPathComponent(spec.filename)
            try renderFullWindowPNG(
                workbench: wb,
                pointSize: spec.pointSize,
                isDark: spec.isDark,
                scale: 2.0,
                outputURL: outURL
            )
            wb.shutdown()
        }
    }

    // MARK: - Full-Window 2x Retina Composite Capture

    static func renderFullWindowPNG(
        workbench: WorkbenchState,
        pointSize: CGSize,
        isDark: Bool,
        scale: CGFloat = 2.0,
        outputURL: URL
    ) throws {
        let appearanceName: NSAppearance.Name = isDark ? .darkAqua : .aqua
        guard let appearance = NSAppearance(named: appearanceName) else {
            throw TreeSheetsError.corruptedFile("Unable to create NSAppearance(\(appearanceName.rawValue))")
        }

        let previousAppAppearance = NSApp.appearance
        NSApp.appearance = appearance
        defer {
            NSApp.appearance = previousAppAppearance
        }

        let offscreenFrame = NSRect(x: -12000, y: -12000, width: pointSize.width, height: pointSize.height)
        let window = NSWindow(
            contentRect: offscreenFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.backgroundColor = isDark ? WorkbenchPalette.chromeNS : WorkbenchPalette.chromeNS

        let rootView = MainWindowView(workbench: workbench)
            .environment(\.colorScheme, isDark ? .dark : .light)
            .frame(width: pointSize.width, height: pointSize.height)

        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = NSRect(origin: .zero, size: pointSize)
        hostingView.appearance = appearance
        window.contentView = hostingView
        workbench.mainWindow = window

        // Pump RunLoop so SwiftUI GeometryReader, ScrollViewReader, and PrintPreview vector PDF settle cleanly
        for _ in 0..<3 {
            window.makeFirstResponder(nil)
            hostingView.needsLayout = true
            hostingView.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        window.makeFirstResponder(nil)
        hostingView.layoutSubtreeIfNeeded()

        // Render every visible `MetalCanvasView` offscreen at exact 2x Retina and mount temporary sibling overlays
        // at each canvas's exact z-order inside its `NSViewRepresentable` container so higher-z SwiftUI overlays
        // (narrow floating Format Inspector shadow, Print Preview `#0005` backdrop + modal) composite on top naturally!
        var metalCanvases: [MetalCanvasView] = []
        collectVisibleMetalCanvases(in: hostingView, into: &metalCanvases)

        var temporaryOverlays: [NSView] = []
        defer {
            for overlay in temporaryOverlays {
                overlay.removeFromSuperview()
            }
            workbench.mainWindow = nil
            window.orderOut(nil)
            window.close()
        }

        for metalView in metalCanvases {
            guard metalView.bounds.width >= 1.0,
                  metalView.bounds.height >= 1.0,
                  let renderer = metalView.renderer else {
                continue
            }
            metalView.controller.contentsScale = scale
            metalView.controller.updateViewportSize(metalView.bounds.size)
            let scene = metalView.controller.buildRenderScene(caretVisible: false)
            let cgImage = try renderer.renderOffscreen(scene: scene)

            if let hostContainer = metalView.superview {
                let overlay = MetalSnapshotOverlayNSView(frame: metalView.frame, cgImage: cgImage, scale: scale)
                hostContainer.addSubview(overlay, positioned: .above, relativeTo: metalView)
                temporaryOverlays.append(overlay)
            }
        }

        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))

        let pixelWidth = Int((pointSize.width * scale).rounded())
        let pixelHeight = Int((pointSize.height * scale).rounded())
        guard let rawRep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelWidth,
            pixelsHigh: pixelHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: pixelWidth * 4,
            bitsPerPixel: 32
        ) else {
            throw TreeSheetsError.corruptedFile("Failed to allocate 2x Retina NSBitmapImageRep (\(pixelWidth)x\(pixelHeight)).")
        }
        let bitmapRep = rawRep.retagging(with: .sRGB) ?? rawRep
        bitmapRep.size = pointSize

        appearance.performAsCurrentDrawingAppearance {
            hostingView.cacheDisplay(in: hostingView.bounds, to: bitmapRep)
        }

        guard let cgOut = bitmapRep.cgImage else {
            throw TreeSheetsError.corruptedFile("Failed to extract CGImage from NSBitmapImageRep.")
        }
        try writePNG(cgImage: cgOut, scale: scale, to: outputURL)
    }

    // MARK: - Private Helpers

    private static func selectCell(in doc: SheetDocument, at path: CellPath) {
        guard let childIdx = path.last else { return }
        let parentPath = Array(path.dropLast())
        guard let g = doc.doc.cell(at: parentPath)?.grid, g.cols > 0 else { return }
        let col = childIdx % g.cols
        let row = childIdx / g.cols
        doc.choose(GridSelection(grid: parentPath, x: col, y: row, w: 1, h: 1))
    }

    private static func collectVisibleMetalCanvases(in view: NSView, into results: inout [MetalCanvasView]) {
        guard !view.isHidden else { return }
        if let mc = view as? MetalCanvasView {
            results.append(mc)
            return
        }
        for sub in view.subviews {
            collectVisibleMetalCanvases(in: sub, into: &results)
        }
    }

    private static func writePNG(cgImage: CGImage, scale: CGFloat, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw TreeSheetsError.corruptedFile("Unable to create PNG destination at \(url.path)")
        }
        let dpi = 72.0 * Double(scale)
        let props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw TreeSheetsError.corruptedFile("Failed to finalize PNG at \(url.path)")
        }
    }
}

private final class MetalSnapshotOverlayNSView: NSView {
    let cgImage: CGImage
    let snapshotScale: CGFloat

    init(frame frameRect: NSRect, cgImage: CGImage, scale: CGFloat) {
        self.cgImage = cgImage
        self.snapshotScale = scale
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layer?.contents = cgImage
        self.layer?.contentsGravity = .resize
        self.layer?.contentsScale = scale
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override var isOpaque: Bool {
        true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: bounds)
        ctx.restoreGState()
    }
}
