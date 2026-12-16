import CoreGraphics
import Foundation
import Metal
import XCTest
import TreeSheetsCore
import TreeSheetsMetal

/// Wave 63 Cross-Renderer Verification for Extended Unicode / Mixed CJK + RTL BiDi + ZWJ Color Emoji:
/// Constructs a realistic multi-level sheet combining:
/// - Simplified & Traditional Chinese (`欢迎使用 TreeSheets！繁體測試`)
/// - Arabic & Hebrew RTL BiDi mixed with Latin/numbers (`مرحبا Hello 123 שלום עולם`)
/// - Multi-scalar ZWJ Color Emojis & Regional Flags (`👨‍👩‍👧‍👦 🚀 🇨🇳 🇺🇸 ✨`)
/// - Rich-text styled runs (`bold` + `italic` + colored run + internal/external links) across mixed scripts
/// and renders it across ALL THREE native renderers:
/// 1. 120Hz Metal GPU (`TreeSheetsMetalRenderer` + `TreeSheetsGlyphAtlas`) at 2× Retina
/// 2. Vector PDF (`TreeSheetsVectorPDFRenderer`)
/// 3. Vector SVG (`TreeSheetsVectorSVGRenderer`)
final class Wave63UnicodeBiDiEmoji3RendererTests: XCTestCase {

    private static let cjkText = "欢迎使用 TreeSheets！繁體測試"
    private static let bidiText = "مرحبا Hello 123 שלום עולם"
    private static let emojiText = "👨‍👩‍👧‍👦 🚀 🇨🇳 🇺🇸 ✨"
    private static let richMixedText = "笔记 Notes & مرحبا 🚀 <Go>"
    private static let internalTargetText = "Target 目标 🎯"

    private final class StrictXMLValidator: NSObject, XMLParserDelegate {
        var rootElementName: String?
        var parseError: Error?
        var collectedText: String = ""
        var textElementDirections: [String] = []
        var anchorHrefs: [String] = []
        var hasBoldTspan = false
        var hasItalicTspan = false

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            if rootElementName == nil {
                rootElementName = elementName
            }
            if elementName == "text", let dir = attributeDict["direction"] {
                textElementDirections.append(dir)
            }
            if elementName == "a", let href = attributeDict["href"] {
                anchorHrefs.append(href)
            }
            if elementName == "tspan" {
                if attributeDict["font-weight"] == "bold" {
                    hasBoldTspan = true
                }
                if attributeDict["font-style"] == "italic" {
                    hasItalicTspan = true
                }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            collectedText += string
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            self.parseError = parseError
        }
    }

    private func scalarRange(of needle: String, in haystack: String) -> (start: Int, length: Int)? {
        guard let strRange = haystack.range(of: needle) else { return nil }
        let start = haystack.unicodeScalars.distance(
            from: haystack.unicodeScalars.startIndex,
            to: strRange.lowerBound
        )
        let length = haystack.unicodeScalars.distance(
            from: strRange.lowerBound,
            to: strRange.upperBound
        )
        return (start, length)
    }

    private func makeMultilingualMultiLevelSheet() throws -> Sheet {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 3)

        // Cell [0]: Simplified & Traditional Chinese with note
        sheet.root.modifyCell(at: [0]) { cell in
            cell.text = Self.cjkText
            cell.note = "中文备注 / 繁體註解 ✨"
        }

        // Cell [1]: Arabic & Hebrew RTL BiDi mixed with Latin/numbers
        sheet.root.modifyCell(at: [1]) { cell in
            cell.text = Self.bidiText
        }

        // Cell [2]: Multi-scalar ZWJ Color Emojis & Regional Flags
        sheet.root.modifyCell(at: [2]) { cell in
            cell.text = Self.emojiText
        }

        // Cell [3]: Rich-text styled runs (bold + italic + colored run + external & internal links) across mixed scripts
        sheet.root.modifyCell(at: [3]) { cell in
            let text = Self.richMixedText
            cell.text = text
            var runs: [TextRun] = []
            if let r1 = scalarRange(of: "笔记", in: text) {
                runs.append(TextRun(start: r1.start, length: r1.length, style: TextStyleFlags.bold.rawValue, color: 0xcc2222))
            }
            if let r2 = scalarRange(of: "Notes", in: text) {
                runs.append(TextRun(start: r2.start, length: r2.length, style: TextStyleFlags.italic.rawValue, color: 0x2266cc))
            }
            if let r3 = scalarRange(of: "مرحبا", in: text) {
                runs.append(TextRun(start: r3.start, length: r3.length, style: TextStyleFlags.bold.rawValue | TextStyleFlags.italic.rawValue, color: 0x118844))
            }
            if let r4 = scalarRange(of: "<Go>", in: text) {
                runs.append(TextRun(start: r4.start, length: r4.length, style: TextStyleFlags.underline.rawValue, color: 0xcc6600))
            }
            cell.runs = runs

            var links: [TextLink] = []
            if let extRange = scalarRange(of: "Notes", in: text) {
                links.append(TextLink(start: extRange.start, length: extRange.length, internalLink: false, target: "https://example.org/treesheets"))
            }
            if let intRange = scalarRange(of: "<Go>", in: text) {
                links.append(TextLink(start: intRange.start, length: intRange.length, internalLink: true, target: Self.internalTargetText))
            }
            cell.links = links
        }

        // Cell [4]: Parent cell with nested child subgrid containing target + mixed-script children
        let childGrid = try Grid(cols: 2, rows: 2, defaultWidth: 64)
        sheet.root.modifyCell(at: [4]) { cell in
            cell.text = "Nested 层级 🗂️"
            cell.grid = childGrid
        }
        sheet.root.modifyCell(at: [4, 0]) { cell in
            cell.text = Self.internalTargetText
        }
        sheet.root.modifyCell(at: [4, 1]) { cell in
            cell.text = "שלום 2026 🇨🇳"
        }
        sheet.root.modifyCell(at: [4, 2]) { cell in
            cell.text = "繁體中文 + العَرَبِيَّة"
        }
        sheet.root.modifyCell(at: [4, 3]) { cell in
            cell.text = "👨‍👩‍👧‍👦 Family & Code"
            cell.style = TextStyleFlags.fixed.rawValue
        }

        // Cell [5]: Mixed script with bold+italic cell style and color
        sheet.root.modifyCell(at: [5]) { cell in
            cell.text = "TreeSheets 🇺🇸 ✨ مرحبا"
            cell.style = TextStyleFlags.bold.rawValue | TextStyleFlags.italic.rawValue
            cell.color = 0x993300
        }

        return sheet
    }

    private func assertFinitePositiveLayoutBoxes(_ box: LayoutBox) {
        XCTAssertTrue(box.x.isFinite, "LayoutBox.x must be finite for path \(box.path)")
        XCTAssertTrue(box.y.isFinite, "LayoutBox.y must be finite for path \(box.path)")
        XCTAssertTrue(box.w.isFinite && box.w > 0.0, "LayoutBox.w must be finite and > 0 for path \(box.path)")
        XCTAssertTrue(box.h.isFinite && box.h > 0.0, "LayoutBox.h must be finite and > 0 for path \(box.path)")
        for line in box.lines {
            XCTAssertTrue(line.width.isFinite && line.width >= 0.0, "Line width must be finite for path \(box.path)")
        }
        for child in box.children {
            assertFinitePositiveLayoutBoxes(child)
        }
    }

    private func analyzeRenderedPixels(_ cgImage: CGImage) -> (nonWhiteCount: Int, chromaticCount: Int) {
        let w = cgImage.width
        let h = cgImage.height
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (0, 0)
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        var nonWhite = 0
        var chromatic = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Int(pixels[i])
            let g = Int(pixels[i + 1])
            let b = Int(pixels[i + 2])
            if r < 245 || g < 245 || b < 245 {
                nonWhite += 1
            }
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            if maxC - minC >= 35 {
                chromatic += 1
            }
        }
        return (nonWhite, chromatic)
    }

    func testExtendedUnicodeCJKBiDiZWJEmojiAcrossMetalPDFAndSVG() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU device available")
        }

        let sheet = try makeMultilingualMultiLevelSheet()
        let options = ViewOptions(font: "Helvetica Neue", fixedFont: "Menlo", baseSize: 13.0)
        let layoutRoot = TreeSheetsLayout.layout(sheet: sheet, options: options)
        let docSize = TreeSheetsLayout.documentSize(for: layoutRoot)

        // Verify finite positive geometry across the entire multi-level layout tree
        XCTAssertTrue(docSize.width.isFinite && docSize.width > 50.0)
        XCTAssertTrue(docSize.height.isFinite && docSize.height > 50.0)
        assertFinitePositiveLayoutBoxes(layoutRoot)

        // Verify RTL BiDi direction detection on Arabic/Hebrew cell
        let bidiBox = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: layoutRoot))
        XCTAssertTrue(TreeSheetsLayout.isRTL(Self.bidiText))
        XCTAssertEqual(bidiBox.align, 3, "Arabic/Hebrew BiDi cell should auto-align right (align == 3)")
        XCTAssertGreaterThan(bidiBox.tw, 40.0, "BiDi line text width must be positive and non-clipped")

        let cjkBox = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: layoutRoot))
        XCTAssertFalse(TreeSheetsLayout.isRTL(Self.cjkText))
        XCTAssertGreaterThan(cjkBox.tw, 60.0, "CJK line text width must be positive and non-clipped")

        let emojiBox = try XCTUnwrap(TreeSheetsLayout.box(for: [2], in: layoutRoot))
        XCTAssertGreaterThan(emojiBox.tw, 40.0, "ZWJ emoji + regional flags text width must be positive")

        // =========================================================================
        // 1. 120Hz Metal GPU Renderer + Glyph Atlas at 2× Retina
        // =========================================================================
        let renderer = try TreeSheetsMetalRenderer(device: device)
        let atlas = renderer.glyphAtlas

        let viewport = CGSize(width: ceil(docSize.width) + 24.0, height: ceil(docSize.height) + 24.0)
        let scene = CanvasRenderScene(
            sheet: sheet,
            layoutRoot: layoutRoot,
            options: options,
            viewportSize: viewport,
            contentsScale: 2.0,
            camera: CanvasCamera(panX: 0.0, panY: 0.0, zoom: 1.0)
        )
        let metalImage = try renderer.renderOffscreen(scene: scene)
        XCTAssertEqual(metalImage.width, Int(viewport.width * 2.0))
        XCTAssertEqual(metalImage.height, Int(viewport.height * 2.0))

        let pixelStats = analyzeRenderedPixels(metalImage)
        XCTAssertGreaterThan(pixelStats.nonWhiteCount, 500, "2× Retina Metal frame must render crisp non-blank text and grid pixels")
        XCTAssertGreaterThan(pixelStats.chromaticCount, 120, "2× Retina Metal frame must render chromatic color emoji & colored styled runs")

        // Verify multi-script glyph atlas populated both monochrome and color emoji quads
        XCTAssertGreaterThan(atlas.cachedGlyphCount, 20, "Glyph atlas must cache glyphs across Latin, CJK, Arabic, Hebrew, and Emoji")
        XCTAssertGreaterThan(atlas.cachedShapedLineCount, 6, "Glyph atlas must cache shaped lines across multi-level cells")

        var emojiQuads: [PositionedGlyphQuad] = []
        var emojiDecorations: [TextDecorationSegment] = []
        let emojiLine = try XCTUnwrap(emojiBox.lines.first)
        try atlas.layoutLineQuads(
            line: emojiLine,
            originX: emojiBox.x,
            baselineY: emojiBox.y + emojiBox.ascent,
            fontSize: emojiBox.fontSize,
            ascent: emojiBox.ascent,
            options: options,
            found: false,
            filtered: false,
            effectivePixelScale: 2.0,
            intoQuads: &emojiQuads,
            intoDecorations: &emojiDecorations
        )
        XCTAssertTrue(
            emojiQuads.contains(where: { $0.isColor }),
            "ZWJ family & flag emojis must populate color glyph atlas quads"
        )
        for quad in emojiQuads {
            XCTAssertTrue(quad.instance.rect.x.isFinite && quad.instance.rect.y.isFinite)
            XCTAssertTrue(quad.instance.rect.z.isFinite && quad.instance.rect.z > 0)
            XCTAssertTrue(quad.instance.rect.w.isFinite && quad.instance.rect.w > 0)
        }

        // =========================================================================
        // 2. Vector PDF Renderer (`TreeSheetsVectorPDFRenderer`)
        // =========================================================================
        let pdfData = try TreeSheetsVectorPDFRenderer.renderPDF(
            sheet: sheet,
            options: options
        )
        XCTAssertGreaterThan(pdfData.count, 512)
        let pdfHeader = String(data: pdfData.prefix(5), encoding: .ascii)
        XCTAssertEqual(pdfHeader, "%PDF-", "Vector PDF output must begin with %PDF- header")

        let dataProvider = try XCTUnwrap(CGDataProvider(data: pdfData as CFData))
        let pdfDoc = try XCTUnwrap(CGPDFDocument(dataProvider), "PDF output must parse cleanly with CGPDFDocument")
        XCTAssertEqual(pdfDoc.numberOfPages, 1, "Natural-size single-sheet PDF must have exactly 1 page")

        let pdfPage = try XCTUnwrap(pdfDoc.page(at: 1))
        let mediaBox = pdfPage.getBoxRect(.mediaBox)
        XCTAssertTrue(mediaBox.width.isFinite && mediaBox.width > 0.0)
        XCTAssertTrue(mediaBox.height.isFinite && mediaBox.height > 0.0)

        var pdfOptions = options
        pdfOptions.pdf = true
        let pdfLayoutSize = TreeSheetsLayout.documentSize(
            for: TreeSheetsLayout.layout(sheet: sheet, options: pdfOptions)
        )
        XCTAssertEqual(Double(mediaBox.width), max(1.0, Double(pdfLayoutSize.width)), accuracy: 1.0)
        XCTAssertEqual(Double(mediaBox.height), max(1.0, Double(pdfLayoutSize.height)), accuracy: 1.0)

        // =========================================================================
        // 3. Vector SVG Renderer (`TreeSheetsVectorSVGRenderer`)
        // =========================================================================
        let svgString = TreeSheetsVectorSVGRenderer.renderSVG(
            sheet: sheet,
            options: options,
            includeLinks: true
        )
        let svgData = Data(svgString.utf8)

        // Ensure zero invalid XML 1.0 control characters anywhere in SVG output
        for scalar in svgString.unicodeScalars {
            let v = scalar.value
            let validXML10 = (v == 0x09 || v == 0x0A || v == 0x0D
                || (v >= 0x20 && v <= 0xD7FF)
                || (v >= 0xE000 && v <= 0xFFFD)
                || (v >= 0x10000 && v <= 0x10FFFF))
            XCTAssertTrue(validXML10, "SVG must not contain invalid XML 1.0 scalar U+\(String(v, radix: 16))")
        }

        // Validate strict well-formed XML via Foundation XMLParser
        let validator = StrictXMLValidator()
        let parser = XMLParser(data: svgData)
        parser.delegate = validator
        XCTAssertTrue(parser.parse(), "SVG output must be strictly well-formed XML: \(validator.parseError?.localizedDescription ?? "unknown")")
        XCTAssertNil(validator.parseError)
        XCTAssertEqual(validator.rootElementName, "svg")

        // Verify UTF-8 CJK, Arabic/Hebrew BiDi, ZWJ Emoji, and regional flags survived round-trip cleanly
        XCTAssertTrue(validator.collectedText.contains("欢迎使用 TreeSheets！繁體測試"), "SVG must preserve Simplified & Traditional Chinese text")
        XCTAssertTrue(validator.collectedText.contains("مرحبا Hello 123 שלום עולם"), "SVG must preserve Arabic & Hebrew BiDi mixed text")
        XCTAssertTrue(validator.collectedText.contains("👨‍👩‍👧‍👦"), "SVG must preserve multi-scalar ZWJ family emoji")
        XCTAssertTrue(validator.collectedText.contains("🚀"), "SVG must preserve rocket emoji")
        XCTAssertTrue(validator.collectedText.contains("🇨🇳"), "SVG must preserve CN regional indicator flag")
        XCTAssertTrue(validator.collectedText.contains("🇺🇸"), "SVG must preserve US regional indicator flag")
        XCTAssertTrue(validator.collectedText.contains("✨"), "SVG must preserve sparkles emoji")
        XCTAssertTrue(validator.collectedText.contains("<Go>"), "SVG must properly escape and round-trip angle brackets")
        XCTAssertTrue(validator.collectedText.contains("Notes & "), "SVG must properly escape and round-trip ampersands")

        // Verify RTL direction, bold/italic styled runs, and internal + external links in SVG
        XCTAssertTrue(validator.textElementDirections.contains("rtl"), "SVG must emit direction=\"rtl\" for RTL BiDi lines")
        XCTAssertTrue(validator.textElementDirections.contains("ltr"), "SVG must emit direction=\"ltr\" for LTR lines")
        XCTAssertTrue(validator.hasBoldTspan, "SVG must emit bold styled tspan")
        XCTAssertTrue(validator.hasItalicTspan, "SVG must emit italic styled tspan")
        XCTAssertTrue(
            validator.anchorHrefs.contains("https://example.org/treesheets"),
            "SVG must preserve external hyperlink"
        )
        XCTAssertTrue(
            validator.anchorHrefs.contains(where: { $0.hasPrefix("#ts-cell-") }),
            "SVG must resolve internal hyperlink to #ts-cell-... anchor"
        )
    }
}
