import CoreGraphics
import Foundation
import ImageIO
import XCTest
import TreeSheetsCore

final class WindowVisualSnapshotTests: XCTestCase {

    private struct ExpectedSnapshot {
        let filename: String
        let pixelWidth: Int
        let pixelHeight: Int
    }

    private struct RegionStats {
        var meanR: Double
        var meanG: Double
        var meanB: Double
        var meanLuminance: Double
        var luminanceStdDev: Double
        var distinctColorBuckets: Int
    }

    private func locateTreeSheetsAppExecutable() throws -> URL {
        let fm = FileManager.default
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let testBundleURL = Bundle(for: Self.self).bundleURL
        let binDir = testBundleURL.deletingLastPathComponent()
        let candidates = [
            binDir.appendingPathComponent("TreeSheetsApp"),
            repoRoot.appendingPathComponent(".build/debug/TreeSheetsApp"),
            repoRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/TreeSheetsApp")
        ]

        let appSourcesDir = repoRoot.appendingPathComponent("Sources/TreeSheetsApp", isDirectory: true)
        let latestSourceDate: Date = {
            guard let items = try? fm.contentsOfDirectory(at: appSourcesDir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
                return .distantPast
            }
            return items.compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }.max() ?? .distantPast
        }()

        func findUpToDateBinary() -> URL? {
            for url in candidates where fm.isExecutableFile(atPath: url.path) {
                let binDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantFuture
                if binDate >= latestSourceDate {
                    return url
                }
            }
            return nil
        }

        if let fresh = findUpToDateBinary() {
            return fresh
        }

        // Ensure `TreeSheetsApp` executable product is built and up-to-date when running standalone `swift test`
        if fm.fileExists(atPath: repoRoot.appendingPathComponent("Package.swift").path) {
            let buildProc = Process()
            buildProc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            buildProc.arguments = ["swift", "build", "--product", "TreeSheetsApp"]
            buildProc.currentDirectoryURL = repoRoot
            buildProc.standardOutput = Pipe()
            buildProc.standardError = Pipe()
            try? buildProc.run()
            buildProc.waitUntilExit()
        }

        for url in (candidates + [repoRoot.appendingPathComponent("release/TreeSheets.app/Contents/MacOS/TreeSheets")])
        where fm.isExecutableFile(atPath: url.path) {
            return url
        }
        throw XCTSkip("TreeSheetsApp executable not found near \(binDir.path)")
    }

    private func decodePNG(at url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) >= 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw NSError(
                domain: "WindowVisualSnapshotTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to decode PNG at \(url.path)"]
            )
        }
        return image
    }

    private func extractRGBAPixels(from image: CGImage) throws -> [UInt8] {
        let w = image.width
        let h = image.height
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let ok = buffer.withUnsafeMutableBytes { rawPtr -> Bool in
            guard let base = rawPtr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w * 4,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        XCTAssertTrue(ok, "Failed to rasterize CGImage (\(w)x\(h)) into RGBA byte buffer")
        return buffer
    }

    private func analyzeRegion(
        pixels: [UInt8],
        imageWidth: Int,
        imageHeight: Int,
        rect: CGRect
    ) -> RegionStats {
        let minX = max(0, min(imageWidth - 1, Int(rect.minX.rounded(.down))))
        let maxX = max(minX + 1, min(imageWidth, Int(rect.maxX.rounded(.up))))
        let minY = max(0, min(imageHeight - 1, Int(rect.minY.rounded(.down))))
        let maxY = max(minY + 1, min(imageHeight, Int(rect.maxY.rounded(.up))))

        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        var sumLum = 0.0
        var sumLumSq = 0.0
        var count = 0
        var buckets = Set<Int>()

        for y in minY..<maxY {
            let rowBase = y * imageWidth * 4
            for x in minX..<maxX {
                let idx = rowBase + x * 4
                let r = Double(pixels[idx]) / 255.0
                let g = Double(pixels[idx + 1]) / 255.0
                let b = Double(pixels[idx + 2]) / 255.0
                let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b

                sumR += r
                sumG += g
                sumB += b
                sumLum += lum
                sumLumSq += lum * lum
                count += 1

                let qR = Int(pixels[idx]) >> 3
                let qG = Int(pixels[idx + 1]) >> 3
                let qB = Int(pixels[idx + 2]) >> 3
                buckets.insert((qR << 10) | (qG << 5) | qB)
            }
        }

        let n = Double(max(1, count))
        let meanLum = sumLum / n
        let variance = max(0.0, (sumLumSq / n) - (meanLum * meanLum))
        return RegionStats(
            meanR: sumR / n,
            meanG: sumG / n,
            meanB: sumB / n,
            meanLuminance: meanLum,
            luminanceStdDev: sqrt(variance),
            distinctColorBuckets: buckets.count
        )
    }

    func testRenderVisualSuiteGeneratesAllSixRetinaLightDarkWindowComposites() throws {
        let appBinary = try locateTreeSheetsAppExecutable()
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("treesheets-window-visual-tests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempDir)
        }

        let proc = Process()
        proc.executableURL = appBinary
        proc.arguments = ["--render-visual-suite=\(tempDir.path)"]
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        proc.standardOutput = Pipe()

        try proc.run()
        proc.waitUntilExit()

        let stderrText = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(proc.terminationStatus, 0, "Expected --render-visual-suite exit code 0; stderr: \(stderrText)")

        let expected: [ExpectedSnapshot] = [
            ExpectedSnapshot(filename: "swift-1-light-inspector-find.png", pixelWidth: 2400, pixelHeight: 1600),
            ExpectedSnapshot(filename: "swift-2-dark-palette.png", pixelWidth: 2400, pixelHeight: 1600),
            ExpectedSnapshot(filename: "swift-3-personnel-photo.png", pixelWidth: 2400, pixelHeight: 1600),
            ExpectedSnapshot(filename: "swift-4-split-panes.png", pixelWidth: 2400, pixelHeight: 1600),
            ExpectedSnapshot(filename: "swift-5-narrow-overlay.png", pixelWidth: 1300, pixelHeight: 1520),
            ExpectedSnapshot(filename: "swift-6-print-preview.png", pixelWidth: 2200, pixelHeight: 1560)
        ]

        var decodedImages: [String: (image: CGImage, pixels: [UInt8])] = [:]

        for spec in expected {
            let fileURL = tempDir.appendingPathComponent(spec.filename)
            XCTAssertTrue(fm.fileExists(atPath: fileURL.path), "Missing rendered visual snapshot: \(spec.filename)")

            let cgImage = try decodePNG(at: fileURL)
            XCTAssertEqual(cgImage.width, spec.pixelWidth, "\(spec.filename) Retina pixel width mismatch")
            XCTAssertEqual(cgImage.height, spec.pixelHeight, "\(spec.filename) Retina pixel height mismatch")

            let rgba = try extractRGBAPixels(from: cgImage)
            decodedImages[spec.filename] = (cgImage, rgba)
        }

        // 1. Verify Light vs Dark mode chrome luminance difference (`swift-1` vs `swift-2`)
        let light1 = try XCTUnwrap(decodedImages["swift-1-light-inspector-find.png"])
        let dark2 = try XCTUnwrap(decodedImages["swift-2-dark-palette.png"])

        // Sample empty toolbar chrome region between "Overview" breadcrumb and right tool buttons (x: 450..900px, y: 12..80px)
        let lightToolbarChrome = analyzeRegion(
            pixels: light1.pixels,
            imageWidth: light1.image.width,
            imageHeight: light1.image.height,
            rect: CGRect(x: 450, y: 12, width: 450, height: 68)
        )
        let darkToolbarChrome = analyzeRegion(
            pixels: dark2.pixels,
            imageWidth: dark2.image.width,
            imageHeight: dark2.image.height,
            rect: CGRect(x: 450, y: 12, width: 450, height: 68)
        )
        XCTAssertGreaterThan(lightToolbarChrome.meanLuminance, 0.90, "Light mode toolbar chrome (#f6f6f8) should have high luminance")
        XCTAssertLessThan(darkToolbarChrome.meanLuminance, 0.25, "Dark mode toolbar chrome (#292a2c) should have low luminance")
        XCTAssertGreaterThan(
            lightToolbarChrome.meanLuminance - darkToolbarChrome.meanLuminance,
            0.68,
            "Light vs Dark mode chrome luminance delta must be substantial"
        )

        // Verify Light vs Dark Format Inspector header background & text contrast (x: 1920..2360px, y: 200..1500px)
        let lightInspector = analyzeRegion(
            pixels: light1.pixels,
            imageWidth: light1.image.width,
            imageHeight: light1.image.height,
            rect: CGRect(x: 1920, y: 260, width: 450, height: 1100)
        )
        let darkInspector = analyzeRegion(
            pixels: dark2.pixels,
            imageWidth: dark2.image.width,
            imageHeight: dark2.image.height,
            rect: CGRect(x: 1920, y: 120, width: 450, height: 1320)
        )
        XCTAssertGreaterThan(lightInspector.luminanceStdDev, 0.05, "Light Format Inspector must render non-blank controls and typography")
        XCTAssertGreaterThan(darkInspector.luminanceStdDev, 0.08, "Dark Format Inspector + 41-color swatch popover must render non-blank controls")
        XCTAssertGreaterThan(darkInspector.distinctColorBuckets, 35, "Dark mode expanded 41-color palette popover must render rich multi-hue swatches")
        XCTAssertGreaterThan(lightInspector.meanLuminance - darkInspector.meanLuminance, 0.50)

        // Verify Metal canvas region in `swift-1` & `swift-2` is non-blank (contains TreeSheets logo, CJK tutorial text, and nested grids)
        let lightCanvas = analyzeRegion(
            pixels: light1.pixels,
            imageWidth: light1.image.width,
            imageHeight: light1.image.height,
            rect: CGRect(x: 80, y: 300, width: 1700, height: 1150)
        )
        let darkCanvas = analyzeRegion(
            pixels: dark2.pixels,
            imageWidth: dark2.image.width,
            imageHeight: dark2.image.height,
            rect: CGRect(x: 80, y: 150, width: 1700, height: 1300)
        )
        XCTAssertGreaterThan(lightCanvas.luminanceStdDev, 0.12, "Light mode composited Metal canvas must not be blank")
        XCTAssertGreaterThan(darkCanvas.luminanceStdDev, 0.12, "Dark mode composited Metal canvas must not be blank")

        // 2. Verify `swift-3-personnel-photo.png` renders multi-color portrait photos on Metal canvas + Image inspector section
        let photo3 = try XCTUnwrap(decodedImages["swift-3-personnel-photo.png"])
        let photoCanvas = analyzeRegion(
            pixels: photo3.pixels,
            imageWidth: photo3.image.width,
            imageHeight: photo3.image.height,
            rect: CGRect(x: 100, y: 400, width: 1700, height: 750)
        )
        let photoInspector = analyzeRegion(
            pixels: photo3.pixels,
            imageWidth: photo3.image.width,
            imageHeight: photo3.image.height,
            rect: CGRect(x: 1920, y: 110, width: 450, height: 1300)
        )
        XCTAssertGreaterThan(photoCanvas.distinctColorBuckets, 80, "Personnel file Metal canvas must render full-color portraits and grid cells")
        XCTAssertGreaterThan(photoInspector.luminanceStdDev, 0.05, "Personnel file Format Inspector must render Image metrics and controls")

        // 3. Verify `swift-4-split-panes.png` renders BOTH left (`tutorial-zh`) and right (`personel_file*`) Metal canvases + 5pt center divider
        let split4 = try XCTUnwrap(decodedImages["swift-4-split-panes.png"])
        let leftPaneCanvas = analyzeRegion(
            pixels: split4.pixels,
            imageWidth: split4.image.width,
            imageHeight: split4.image.height,
            rect: CGRect(x: 60, y: 160, width: 1080, height: 1280)
        )
        let rightPaneCanvas = analyzeRegion(
            pixels: split4.pixels,
            imageWidth: split4.image.width,
            imageHeight: split4.image.height,
            rect: CGRect(x: 1260, y: 160, width: 1080, height: 1280)
        )
        XCTAssertGreaterThan(leftPaneCanvas.luminanceStdDev, 0.12, "Left split pane Metal canvas must be non-blank")
        XCTAssertGreaterThan(rightPaneCanvas.luminanceStdDev, 0.10, "Right split pane Metal canvas must be non-blank")
        XCTAssertGreaterThan(rightPaneCanvas.distinctColorBuckets, 80, "Right split pane must render personnel photos")

        // 4. Verify `swift-5-narrow-overlay.png` (`1300x1520`) renders left visible Metal canvas + right floating Format Inspector overlay
        let narrow5 = try XCTUnwrap(decodedImages["swift-5-narrow-overlay.png"])
        let narrowLeftCanvas = analyzeRegion(
            pixels: narrow5.pixels,
            imageWidth: narrow5.image.width,
            imageHeight: narrow5.image.height,
            rect: CGRect(x: 40, y: 140, width: 700, height: 1250)
        )
        let narrowOverlayInspector = analyzeRegion(
            pixels: narrow5.pixels,
            imageWidth: narrow5.image.width,
            imageHeight: narrow5.image.height,
            rect: CGRect(x: 820, y: 140, width: 450, height: 1250)
        )
        XCTAssertGreaterThan(narrowLeftCanvas.luminanceStdDev, 0.12, "Narrow window Metal canvas behind overlay must be non-blank")
        XCTAssertGreaterThan(narrowOverlayInspector.luminanceStdDev, 0.05, "Narrow floating Format Inspector overlay must render above Metal canvas")

        // 5. Verify `swift-6-print-preview.png` (`2200x1560`) renders dimmed backdrop + `#888` stage + crisp white vector PDF paper
        let preview6 = try XCTUnwrap(decodedImages["swift-6-print-preview.png"])
        let dimmedToolbar = analyzeRegion(
            pixels: preview6.pixels,
            imageWidth: preview6.image.width,
            imageHeight: preview6.image.height,
            rect: CGRect(x: 400, y: 12, width: 400, height: 68)
        )
        let centeredPaper = analyzeRegion(
            pixels: preview6.pixels,
            imageWidth: preview6.image.width,
            imageHeight: preview6.image.height,
            rect: CGRect(x: 760, y: 260, width: 680, height: 1100)
        )
        XCTAssertLessThan(
            dimmedToolbar.meanLuminance,
            lightToolbarChrome.meanLuminance - 0.20,
            "Print Preview #0005 modal backdrop must dim underlying toolbar chrome"
        )
        XCTAssertGreaterThan(centeredPaper.meanLuminance, 0.72, "Print Preview centered white paper must be bright")
        XCTAssertGreaterThan(centeredPaper.distinctColorBuckets, 60, "Print Preview vector PDF paper must render full-color document content")
    }
}
