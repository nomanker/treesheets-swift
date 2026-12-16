import Foundation
import CoreGraphics

/// Row-major cell index path from the document root (`[]` refers to `Sheet.root`).
public typealias CellPath = [Int]

public enum TreeSheetsConstants {
    public static let ctsVersion: UInt8 = 31
    public static let maxCells: Int = 4 * 1024 * 1024
    public static let maxDepth: Int = 500
    /// Original C++ image scale bounds (`upstream/src/main.cpp:22-23`, `system.h:900`).
    public static let minImageScale: Double = 1.0 / 16.0
    public static let maxImageScale: Double = 100.0
    public static let defaultRootBackground: UInt32 = 0xccdce2
    public static let defaultCellBackground: UInt32 = 0xffffff
    public static let defaultGridBorder: UInt32 = 0xa0a0a0
    /// Original C++ `Options > Colors…` defaults (`upstream/src/system.h:104-114`, `0xBBGGRR` native color format).
    public static let defaultCursorColor: UInt32 = 0x00ff00
    public static let defaultHoverShadowColor: UInt32 = 0x808080
    public static let defaultSearchColor: UInt32 = 0x0000ff
    public static let defaultLinkColor: UInt32 = 0xcc6600
    public static let defaultOperationColor: UInt32 = 0x8080ff
    public static let defaultVarAssignColor: UInt32 = 0xff8080
    public static let defaultVarReadColor: UInt32 = 0xffa0a0
    public static let defaultViewColor: UInt32 = 0x80ff80
    public static let defaultCustomColor: UInt32 = 0xffffff
    /// Original C++ font size constants (`upstream/src/main.cpp:26-29, 48-51`).
    public static let minDefaultTextSize: Int = 10
    public static let maxDefaultTextSize: Int = 20
    public static let defaultTextSize: Int = 12
    public static let minTextSizeDelta: Int = 8
    public static let maxTextSizeDelta: Int = 32
}

public enum TreeSheetsError: LocalizedError, Equatable {
    case invalidMagic
    case newerVersion(UInt8)
    case unknownEncryptionMethod(UInt8)
    case passwordRequired
    case invalidEncryptionHeader
    case incorrectPasswordOrDamagedFile
    case corruptedFile(String)
    case invalidDimensions(String)
    case missingSelection
    case scriptError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidMagic:
            return "Not a TreeSheets file."
        case .newerVersion(let v):
            return "File of newer version (\(v))."
        case .unknownEncryptionMethod(let m):
            return "Unknown encryption method (\(m))."
        case .passwordRequired:
            return "Password required."
        case .invalidEncryptionHeader:
            return "Invalid encryption header."
        case .incorrectPasswordOrDamagedFile:
            return "Incorrect password or damaged file."
        case .corruptedFile(let detail):
            return detail
        case .invalidDimensions(let detail):
            return detail
        case .missingSelection:
            return "This operation requires a selection."
        case .scriptError(let detail):
            return detail
        }
    }
}

/// Text style bit flags matching upstream TreeSheets & CTS format.
public struct TextStyleFlags: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let bold          = TextStyleFlags(rawValue: 1 << 0) // 1
    public static let italic        = TextStyleFlags(rawValue: 1 << 1) // 2
    public static let fixed         = TextStyleFlags(rawValue: 1 << 2) // 4 (monospace / code)
    public static let underline     = TextStyleFlags(rawValue: 1 << 3) // 8
    public static let strikethrough = TextStyleFlags(rawValue: 1 << 4) // 16
}

/// Cell semantic type in TreeSheets (`0` = data, `1..5` = program operations, `6` = evaluated `=` formula).
public enum CellType: UInt8, Hashable, Codable, Sendable {
    case data = 0
    case code = 1
    case vardef = 2
    case varuse = 3
    case viewh = 4
    case viewv = 5
    case formula = 6
}

public struct GridSelection: Hashable, Codable, Sendable {
    public var grid: CellPath
    public var x: Int
    public var y: Int
    public var w: Int
    public var h: Int

    public init(grid: CellPath = [], x: Int = 0, y: Int = 0, w: Int = 1, h: Int = 1) {
        self.grid = grid
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    /// True when either `w == 0` or `h == 0` (thin insertion line between columns or rows).
    public var isThin: Bool {
        w == 0 || h == 0
    }
}

/// Unicode scalar (UTF-32 code point) span inside `Cell.text`, matching JS `[...text]` & CTS format.
public struct TextRun: Hashable, Codable, Sendable {
    public var start: Int
    public var length: Int
    public var style: UInt32
    public var color: UInt32?

    public init(start: Int, length: Int, style: UInt32, color: UInt32? = nil) {
        self.start = start
        self.length = length
        self.style = style
        self.color = color
    }
}

/// Hyperlink span in Unicode scalar offsets inside `Cell.text`.
public struct TextLink: Hashable, Codable, Sendable {
    public var start: Int
    public var length: Int
    public var internalLink: Bool
    public var target: String

    public init(start: Int, length: Int, internalLink: Bool, target: String) {
        self.start = start
        self.length = length
        self.internalLink = internalLink
        self.target = target
    }
}

public struct Grid: Hashable, Codable, Sendable {
    public var cols: Int
    public var rows: Int
    public var widths: [Int]
    public var border: UInt32
    public var spacing: Int
    public var folded: Bool
    /// Runtime grid orientation matching `Grid::horiz` / `Grid::SetOrient()` (`upstream/src/grid.h:37, 140-143`).
    /// Updated when `cols > rows` (`true`) or `rows > cols` (`false`), and preserved when `cols == rows`.
    public var horizontal: Bool
    public var cells: [Cell]

    private enum CodingKeys: String, CodingKey {
        case cols, rows, widths, border, spacing, folded, horizontal, cells
    }

    public init(
        cols: Int,
        rows: Int,
        styleCell: Cell? = nil,
        defaultWidth: Int = 80,
        border: UInt32 = TreeSheetsConstants.defaultGridBorder,
        spacing: Int = 3,
        folded: Bool = false,
        horizontal: Bool? = nil,
        cells: [Cell]? = nil
    ) throws {
        let (cellCount, countOverflow) = cols.multipliedReportingOverflow(by: rows)
        guard cols >= 1, rows >= 1, !countOverflow, cellCount <= TreeSheetsConstants.maxCells else {
            throw TreeSheetsError.invalidDimensions("Invalid grid dimensions (\(cols)x\(rows)).")
        }
        self.cols = cols
        self.rows = rows
        self.widths = Array(repeating: max(5, defaultWidth), count: cols)
        self.border = border & 0xffffff
        self.spacing = max(0, min(spacing, 32))
        self.folded = folded
        self.horizontal = horizontal ?? false
        if let cells {
            guard cells.count == cellCount else {
                throw TreeSheetsError.invalidDimensions("Grid cells count mismatch.")
            }
            self.cells = cells
        } else {
            self.cells = (0..<cellCount).map { _ in Cell(inheritingStyleFrom: styleCell) }
        }
        if horizontal == nil {
            self.setOrient()
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.cols = try container.decode(Int.self, forKey: .cols)
        self.rows = try container.decode(Int.self, forKey: .rows)
        self.widths = try container.decode([Int].self, forKey: .widths)
        self.border = try container.decode(UInt32.self, forKey: .border)
        self.spacing = try container.decode(Int.self, forKey: .spacing)
        self.folded = try container.decode(Bool.self, forKey: .folded)
        self.cells = try container.decode([Cell].self, forKey: .cells)
        self.horizontal = try container.decodeIfPresent(Bool.self, forKey: .horizontal) ?? (self.cols > self.rows)
    }

    /// Mirrors `Grid::SetOrient()` (`upstream/src/grid.h:140-143`):
    /// sets `horizontal = true` when `cols > rows`, `false` when `rows > cols`,
    /// and preserves the existing value when `cols == rows`.
    public mutating func setOrient() {
        if cols > rows {
            horizontal = true
        }
        if rows > cols {
            horizontal = false
        }
    }

    public subscript(col: Int, row: Int) -> Cell {
        get { cells[row * cols + col] }
        set { cells[row * cols + col] = newValue }
    }
}

public struct Cell: Hashable, Codable, Sendable {
    public var nodeId: String?
    public var markdown: String?
    public var text: String
    public var type: UInt8
    public var background: UInt32
    public var color: UInt32
    public var draw: UInt8
    public var align: UInt8
    public var valign: UInt8
    public var vertical: Bool
    public var note: String
    public var size: Int32
    public var style: UInt32
    public var image: Int
    public var edited: Int64
    public var runs: [TextRun]
    public var links: [TextLink]
    public var grid: Grid?

    public init(
        inheritingStyleFrom template: Cell? = nil,
        text: String = "",
        type: UInt8 = 0,
        note: String = "",
        image: Int = -1,
        edited: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        runs: [TextRun] = [],
        links: [TextLink] = [],
        grid: Grid? = nil
    ) {
        self.nodeId = nil
        self.markdown = nil
        self.text = text
        self.type = type
        self.background = template?.background ?? TreeSheetsConstants.defaultCellBackground
        self.color = template?.color ?? 0x000000
        self.draw = template?.draw ?? 0
        self.align = template?.align ?? 0
        self.valign = template?.valign ?? 0
        self.vertical = template?.vertical ?? true
        self.note = note
        self.size = template?.size ?? 0
        self.style = template?.style ?? 0
        self.image = image
        self.edited = edited
        self.runs = runs
        self.links = links
        self.grid = grid
    }

    public var isVacant: Bool {
        text.isEmpty && note.isEmpty && grid == nil && image < 0 && markdown == nil && nodeId == nil
    }
}

public enum PictureFormat: Character, Hashable, Codable, Sendable {
    case png = "I"
    case jpeg = "J"

    public var asciiByte: UInt8 {
        switch self {
        case .png: return 73  // 'I'
        case .jpeg: return 74 // 'J'
        }
    }

    public var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        }
    }

    public var mimeType: String {
        switch self {
        case .png: return "image/png"
        case .jpeg: return "image/jpeg"
        }
    }
}

public struct PictureLevels: Hashable, Codable, Sendable {
    public var base: Double {
        didSet {
            let clamped = TreeSheetsPictures.imageScale(base)
            if base != clamped || !base.isFinite {
                base = clamped
            }
        }
    }
    public var scales: [Int: Double]

    public init(base: Double, scales: [Int: Double] = [:]) {
        self.base = TreeSheetsPictures.imageScale(base)
        self.scales = scales
    }

    private enum CodingKeys: String, CodingKey {
        case base
        case scales
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawBase = try container.decode(Double.self, forKey: .base)
        self.base = TreeSheetsPictures.imageScale(rawBase)
        self.scales = try container.decode([Int: Double].self, forKey: .scales)
    }
}

public struct Picture: Hashable, Codable, Sendable {
    public var format: PictureFormat
    public var scale: Double {
        didSet {
            let clamped = TreeSheetsPictures.imageScale(scale)
            if scale != clamped || !scale.isFinite {
                scale = clamped
            }
        }
    }
    public var bytes: Data
    public var levels: PictureLevels?

    public init(format: PictureFormat, scale: Double = 1.0, bytes: Data, levels: PictureLevels? = nil) {
        self.format = format
        self.scale = TreeSheetsPictures.imageScale(scale)
        self.bytes = bytes
        self.levels = levels
    }

    private enum CodingKeys: String, CodingKey {
        case format
        case scale
        case bytes
        case levels
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.format = try container.decode(PictureFormat.self, forKey: .format)
        let rawScale = try container.decode(Double.self, forKey: .scale)
        self.scale = TreeSheetsPictures.imageScale(rawScale)
        self.bytes = try container.decode(Data.self, forKey: .bytes)
        self.levels = try container.decodeIfPresent(PictureLevels.self, forKey: .levels)
    }
}

public struct TagEntry: Hashable, Codable, Sendable {
    public var name: String
    public var background: UInt32
    public var foreground: UInt32

    public init(name: String, background: UInt32 = 0xffffff, foreground: UInt32 = 0xff0000) {
        self.name = name
        self.background = background
        self.foreground = foreground
    }
}

public struct Sheet: Hashable, Codable, Sendable {
    public var root: Cell
    public var images: [Picture]
    public var tags: [TagEntry]
    public var selection: GridSelection?
    public var view: CellPath
    public var autoExport: UInt8

    public init(
        root: Cell,
        images: [Picture] = [],
        tags: [TagEntry] = [],
        selection: GridSelection? = GridSelection(),
        view: CellPath = [],
        autoExport: UInt8 = 0
    ) {
        self.root = root
        self.images = images
        self.tags = tags
        self.selection = selection
        self.view = view
        self.autoExport = autoExport
    }

    public static func makeEmpty(cols: Int = 10, rows: Int? = nil, defaultWidth: Int = 80) -> Sheet {
        var root = Cell()
        root.grid = try! Grid(cols: cols, rows: rows ?? cols, styleCell: root, defaultWidth: defaultWidth)
        root.background = TreeSheetsConstants.defaultRootBackground
        return Sheet(root: root, images: [], tags: [], selection: GridSelection(), view: [], autoExport: 0)
    }

    public func tagColors(for name: String) -> (background: UInt32, foreground: UInt32)? {
        guard let found = tags.first(where: { $0.name == name }) else { return nil }
        return (found.background, found.foreground)
    }

    public mutating func setTag(_ name: String, background: UInt32 = 0xffffff, foreground: UInt32 = 0xff0000) {
        if let idx = tags.firstIndex(where: { $0.name == name }) {
            tags[idx].background = background
            tags[idx].foreground = foreground
        } else {
            tags.append(TagEntry(name: name, background: background, foreground: foreground))
        }
    }
}

// MARK: - Encryption Protection State

public struct CTSProtection: Hashable, Sendable {
    public var key: Data
    public var salt: Data
    public var memory: UInt32
    public var passes: UInt32

    public init(key: Data, salt: Data, memory: UInt32 = 65536, passes: UInt32 = 3) {
        self.key = key
        self.salt = salt
        self.memory = memory
        self.passes = passes
    }
}

// MARK: - Text Caret & Print Settings

/// UTF-16 or Unicode-scalar caret state for inline cell editing (`start` <= `end`, `backward` tracks focus side).
/// `leading` matches `Selection::leadingcursor` (`upstream/src/selection.h:9-11`, `text.h:791-817`): when true at a BiDi
/// direction boundary, the caret is positioned on the leading edge of the character at `start` rather than trailing `start - 1`.
public struct Caret: Hashable, Codable, Sendable {
    public var start: Int
    public var end: Int
    public var backward: Bool
    public var leading: Bool

    public init(start: Int = 0, end: Int? = nil, backward: Bool = false, leading: Bool = false) {
        self.start = start
        self.end = end ?? start
        self.backward = backward
        self.leading = leading
    }

    private enum CodingKeys: String, CodingKey {
        case start, end, backward, leading
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.start = try c.decode(Int.self, forKey: .start)
        self.end = try c.decode(Int.self, forKey: .end)
        self.backward = try c.decodeIfPresent(Bool.self, forKey: .backward) ?? false
        self.leading = try c.decodeIfPresent(Bool.self, forKey: .leading) ?? false
    }
}

public enum PrintPaperSize: String, CaseIterable, Hashable, Codable, Sendable {
    case a3 = "A3"
    case a4 = "A4"
    case a5 = "A5"
    case letter = "Letter"
    case legal = "Legal"
    case tabloid = "Tabloid"

    public var sizeInPoints: CGSize {
        switch self {
        case .a3: return CGSize(width: 841.89, height: 1190.55)
        case .a4: return CGSize(width: 595.28, height: 841.89)
        case .a5: return CGSize(width: 419.53, height: 595.28)
        case .letter: return CGSize(width: 612, height: 792)
        case .legal: return CGSize(width: 612, height: 1008)
        case .tabloid: return CGSize(width: 792, height: 1224)
        }
    }
}

public struct PrintSettings: Hashable, Codable, Sendable {
    public var paper: PrintPaperSize
    public var landscape: Bool
    public var marginMM: Double
    public var marginTopMM: Double?
    public var marginBottomMM: Double?
    public var marginLeftMM: Double?
    public var marginRightMM: Double?
    public var scaleWidthPixels: Double
    public var printHorizontalPages: Int
    public var printVerticalPages: Int

    public init(
        paper: PrintPaperSize? = nil,
        landscape: Bool = false,
        marginMM: Double = 0,
        marginTopMM: Double? = nil,
        marginBottomMM: Double? = nil,
        marginLeftMM: Double? = nil,
        marginRightMM: Double? = nil,
        scaleWidthPixels: Double = 0,
        printHorizontalPages: Int = 1,
        printVerticalPages: Int = 1
    ) {
        if let paper {
            self.paper = paper
        } else {
            let region = Locale.current.region?.identifier ?? ""
            self.paper = (region == "US" || region == "CA") ? .letter : .a4
        }
        self.landscape = landscape
        self.marginMM = marginMM
        self.marginTopMM = marginTopMM
        self.marginBottomMM = marginBottomMM
        self.marginLeftMM = marginLeftMM
        self.marginRightMM = marginRightMM
        self.scaleWidthPixels = scaleWidthPixels
        self.printHorizontalPages = max(1, printHorizontalPages)
        self.printVerticalPages = max(1, printVerticalPages)
    }

    public var effectiveMarginTopMM: Double { marginTopMM ?? marginMM }
    public var effectiveMarginBottomMM: Double { marginBottomMM ?? marginMM }
    public var effectiveMarginLeftMM: Double { marginLeftMM ?? marginMM }
    public var effectiveMarginRightMM: Double { marginRightMM ?? marginMM }
    public var effectiveHorizontalPages: Int { max(1, printHorizontalPages) }
    public var effectiveVerticalPages: Int { max(1, printVerticalPages) }

    private enum CodingKeys: String, CodingKey {
        case paper
        case landscape
        case marginMM
        case marginTopMM
        case marginBottomMM
        case marginLeftMM
        case marginRightMM
        case scaleWidthPixels
        case printHorizontalPages
        case printVerticalPages
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.paper = try c.decodeIfPresent(PrintPaperSize.self, forKey: .paper) ?? .a4
        self.landscape = try c.decodeIfPresent(Bool.self, forKey: .landscape) ?? false
        self.marginMM = try c.decodeIfPresent(Double.self, forKey: .marginMM) ?? 0
        self.marginTopMM = try c.decodeIfPresent(Double.self, forKey: .marginTopMM)
        self.marginBottomMM = try c.decodeIfPresent(Double.self, forKey: .marginBottomMM)
        self.marginLeftMM = try c.decodeIfPresent(Double.self, forKey: .marginLeftMM)
        self.marginRightMM = try c.decodeIfPresent(Double.self, forKey: .marginRightMM)
        self.scaleWidthPixels = try c.decodeIfPresent(Double.self, forKey: .scaleWidthPixels) ?? 0
        self.printHorizontalPages = max(1, try c.decodeIfPresent(Int.self, forKey: .printHorizontalPages) ?? 1)
        self.printVerticalPages = max(1, try c.decodeIfPresent(Int.self, forKey: .printVerticalPages) ?? 1)
    }
}

public struct PrintPage: Hashable, Codable, Sendable {
    public var width: Double
    public var height: Double
    public var svg: String

    public init(width: Double, height: Double, svg: String) {
        self.width = width
        self.height = height
        self.svg = svg
    }
}

public enum TreeSheetsPrinting {
    private static func formatNumber(_ value: Double) -> String {
        if value.rounded(.towardZero) == value, abs(value) < 1e15 {
            return String(Int64(value))
        }
        return String(value)
    }

    /// Computes page geometry and centered `<svg>` wrapper matching `printPage()` in `printing.ts`.
    public static func printPage(
        svg: String,
        width w: Double,
        height h: Double,
        settings: PrintSettings? = nil
    ) throws -> PrintPage {
        var width = w
        var height = h
        var scale = 1.0
        var offsetX = 0.0
        var offsetY = 0.0
        if let settings {
            let paper = settings.paper.sizeInPoints
            width = settings.landscape ? Double(paper.height) : Double(paper.width)
            height = settings.landscape ? Double(paper.width) : Double(paper.height)
            let mTop = (settings.effectiveMarginTopMM * 72.0) / 25.4
            let mBottom = (settings.effectiveMarginBottomMM * 72.0) / 25.4
            let mLeft = (settings.effectiveMarginLeftMM * 72.0) / 25.4
            let mRight = (settings.effectiveMarginRightMM * 72.0) / 25.4
            guard mTop.isFinite, mBottom.isFinite, mLeft.isFinite, mRight.isFinite,
                  mTop >= 0, mBottom >= 0, mLeft >= 0, mRight >= 0,
                  mLeft + mRight < width, mTop + mBottom < height else {
                throw TreeSheetsError.invalidDimensions("The margins must leave space on the page.")
            }
            let printableW = width - mLeft - mRight
            let printableH = height - mTop - mBottom
            scale = settings.scaleWidthPixels != 0
                ? printableW / settings.scaleWidthPixels
                : min(printableW / w, printableH / h)
            offsetX = mLeft + (printableW - scale * w) / 2.0
            offsetY = mTop + (printableH - scale * h) / 2.0
        } else {
            offsetX = (width - scale * w) / 2.0
            offsetY = (height - scale * h) / 2.0
        }
        let drawing = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 \(formatNumber(width)) \(formatNumber(height))\"><g transform=\"translate(\(formatNumber(offsetX)) \(formatNumber(offsetY))) scale(\(formatNumber(scale)))\">\(svg)</g></svg>"
        return PrintPage(width: width, height: height, svg: drawing)
    }

    /// Wraps a `PrintPage` in the self-contained print document HTML matching `printHTML()` in `printing.ts`.
    public static func printHTML(_ page: PrintPage) throws -> String {
        guard page.width.isFinite, page.height.isFinite, page.width > 0, page.height > 0 else {
            throw TreeSheetsError.invalidDimensions("Invalid page dimensions.")
        }
        let wStr = formatNumber(page.width)
        let hStr = formatNumber(page.height)
        return "<!doctype html><html><head><meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"default-src &apos;none&apos;; img-src data: https: http:; style-src &apos;unsafe-inline&apos;; base-uri &apos;none&apos;; form-action &apos;none&apos;\"><style>@page{size:\(wStr)pt \(hStr)pt;margin:0}html,body{margin:0;width:100%;height:100%;overflow:hidden;background:white}body>svg{display:block;width:100%;height:100%}*{-webkit-print-color-adjust:exact;print-color-adjust:exact}@media print{html,body{width:\(wStr)pt;height:\(hStr)pt}}</style></head><body>\(page.svg)</body></html>"
    }
}

// MARK: - Layout Types (Shared Contract between LayoutEngine, MetalRenderer, VectorPDFRenderer & Canvas)

public struct ViewOptions: Hashable, Codable, Sendable {
    public var pdf: Bool
    public var font: String
    public var fixedFont: String
    public var baseSize: Double
    public var shrink: Bool
    public var roundness: Double
    public var centered: Bool
    public var fast: Bool
    public var innerBorder: Bool
    public var thin: Bool
    public var scaled: Bool
    public var darken: Bool
    public var caseSensitive: Bool
    public var search: String
    public var hoverShadow: Bool
    /// Customizable rendering colors matching `System::ColorSettings()` (`upstream/src/system.h:104-114`, `0xBBGGRR`).
    public var cursorColor: UInt32
    public var hoverShadowColor: UInt32
    public var searchColor: UInt32
    public var linkColor: UInt32
    public var operationColor: UInt32
    public var varAssignColor: UInt32
    public var varReadColor: UInt32
    public var viewColor: UInt32

    public init(
        pdf: Bool = false,
        font: String = "Verdana",
        fixedFont: String = "Courier New",
        baseSize: Double = 12,
        shrink: Bool = true,
        roundness: Double = 3,
        centered: Bool = true,
        fast: Bool = true,
        innerBorder: Bool = false,
        thin: Bool = true,
        scaled: Bool = false,
        darken: Bool = false,
        caseSensitive: Bool = true,
        search: String = "",
        hoverShadow: Bool = false,
        cursorColor: UInt32 = TreeSheetsConstants.defaultCursorColor,
        hoverShadowColor: UInt32 = TreeSheetsConstants.defaultHoverShadowColor,
        searchColor: UInt32 = TreeSheetsConstants.defaultSearchColor,
        linkColor: UInt32 = TreeSheetsConstants.defaultLinkColor,
        operationColor: UInt32 = TreeSheetsConstants.defaultOperationColor,
        varAssignColor: UInt32 = TreeSheetsConstants.defaultVarAssignColor,
        varReadColor: UInt32 = TreeSheetsConstants.defaultVarReadColor,
        viewColor: UInt32 = TreeSheetsConstants.defaultViewColor
    ) {
        self.pdf = pdf
        self.font = font
        self.fixedFont = fixedFont
        self.baseSize = baseSize
        self.shrink = shrink
        self.roundness = roundness
        self.centered = centered
        self.fast = fast
        self.innerBorder = innerBorder
        self.thin = thin
        self.scaled = scaled
        self.darken = darken
        self.caseSensitive = caseSensitive
        self.search = search
        self.hoverShadow = hoverShadow
        self.cursorColor = cursorColor & 0xffffff
        self.hoverShadowColor = hoverShadowColor & 0xffffff
        self.searchColor = searchColor & 0xffffff
        self.linkColor = linkColor & 0xffffff
        self.operationColor = operationColor & 0xffffff
        self.varAssignColor = varAssignColor & 0xffffff
        self.varReadColor = varReadColor & 0xffffff
        self.viewColor = viewColor & 0xffffff
    }

    private enum CodingKeys: String, CodingKey {
        case pdf, font, fixedFont, baseSize, shrink, roundness, centered, fast
        case innerBorder, thin, scaled, darken, caseSensitive, search, hoverShadow
        case cursorColor, hoverShadowColor, searchColor, linkColor
        case operationColor, varAssignColor, varReadColor, viewColor
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.pdf = try c.decodeIfPresent(Bool.self, forKey: .pdf) ?? false
        self.font = try c.decodeIfPresent(String.self, forKey: .font) ?? "Verdana"
        self.fixedFont = try c.decodeIfPresent(String.self, forKey: .fixedFont) ?? "Courier New"
        self.baseSize = try c.decodeIfPresent(Double.self, forKey: .baseSize) ?? 12
        self.shrink = try c.decodeIfPresent(Bool.self, forKey: .shrink) ?? true
        self.roundness = try c.decodeIfPresent(Double.self, forKey: .roundness) ?? 3
        self.centered = try c.decodeIfPresent(Bool.self, forKey: .centered) ?? true
        self.fast = try c.decodeIfPresent(Bool.self, forKey: .fast) ?? true
        self.innerBorder = try c.decodeIfPresent(Bool.self, forKey: .innerBorder) ?? false
        self.thin = try c.decodeIfPresent(Bool.self, forKey: .thin) ?? true
        self.scaled = try c.decodeIfPresent(Bool.self, forKey: .scaled) ?? false
        self.darken = try c.decodeIfPresent(Bool.self, forKey: .darken) ?? false
        self.caseSensitive = try c.decodeIfPresent(Bool.self, forKey: .caseSensitive) ?? true
        self.search = try c.decodeIfPresent(String.self, forKey: .search) ?? ""
        self.hoverShadow = try c.decodeIfPresent(Bool.self, forKey: .hoverShadow) ?? false
        self.cursorColor = (try c.decodeIfPresent(UInt32.self, forKey: .cursorColor) ?? TreeSheetsConstants.defaultCursorColor) & 0xffffff
        self.hoverShadowColor = (try c.decodeIfPresent(UInt32.self, forKey: .hoverShadowColor) ?? TreeSheetsConstants.defaultHoverShadowColor) & 0xffffff
        self.searchColor = (try c.decodeIfPresent(UInt32.self, forKey: .searchColor) ?? TreeSheetsConstants.defaultSearchColor) & 0xffffff
        self.linkColor = (try c.decodeIfPresent(UInt32.self, forKey: .linkColor) ?? TreeSheetsConstants.defaultLinkColor) & 0xffffff
        self.operationColor = (try c.decodeIfPresent(UInt32.self, forKey: .operationColor) ?? TreeSheetsConstants.defaultOperationColor) & 0xffffff
        self.varAssignColor = (try c.decodeIfPresent(UInt32.self, forKey: .varAssignColor) ?? TreeSheetsConstants.defaultVarAssignColor) & 0xffffff
        self.varReadColor = (try c.decodeIfPresent(UInt32.self, forKey: .varReadColor) ?? TreeSheetsConstants.defaultVarReadColor) & 0xffffff
        self.viewColor = (try c.decodeIfPresent(UInt32.self, forKey: .viewColor) ?? TreeSheetsConstants.defaultViewColor) & 0xffffff
    }
}

public struct LayoutPiece: Hashable, Sendable {
    public var text: String
    public var style: UInt32
    public var color: UInt32
    public var link: String?
    public var internalLink: Bool

    public init(
        text: String,
        style: UInt32,
        color: UInt32,
        link: String? = nil,
        internalLink: Bool = false
    ) {
        self.text = text
        self.style = style
        self.color = color
        self.link = link
        self.internalLink = internalLink
    }
}

public struct LayoutLine: Hashable, Sendable {
    public var pieces: [LayoutPiece]
    public var start: Int
    public var text: String
    public var width: Double

    public init(pieces: [LayoutPiece], start: Int, text: String, width: Double) {
        self.pieces = pieces
        self.start = start
        self.text = text
        self.width = width
    }
}

public struct LayoutImageInfo: Hashable, Sendable {
    public var imageIndex: Int
    public var width: Double
    public var height: Double

    public init(imageIndex: Int, width: Double, height: Double) {
        self.imageIndex = imageIndex
        self.width = width
        self.height = height
    }
}

public struct LayoutBox: Hashable, Sendable {
    public var cell: Cell
    public var path: CellPath
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double
    public var minW: Double
    public var minH: Double
    public var tw: Double
    public var th: Double
    public var ascent: Double
    public var lineH: Double
    public var charH: Double
    public var fontSize: Double
    public var tiny: Bool
    public var vshift: Double
    public var image: LayoutImageInfo?
    public var lines: [LayoutLine]
    public var align: UInt8
    public var alignRoom: Double
    public var textWidth: Double?
    public var gridStart: Double
    public var gridEnd: Double
    public var gridMargin: Double
    public var spacing: Double
    public var gap: Double
    public var children: [LayoutBox]
    public var bg: UInt32
    public var parentBg: UInt32
    public var found: Bool
    public var filtered: Bool

    public init(
        cell: Cell,
        path: CellPath,
        x: Double = 0,
        y: Double = 0,
        w: Double = 0,
        h: Double = 0,
        minW: Double = 0,
        minH: Double = 0,
        tw: Double = 0,
        th: Double = 0,
        ascent: Double = 0,
        lineH: Double = 0,
        charH: Double = 0,
        fontSize: Double = 12,
        tiny: Bool = false,
        vshift: Double = 0,
        image: LayoutImageInfo? = nil,
        lines: [LayoutLine] = [],
        align: UInt8 = 0,
        alignRoom: Double = 0,
        textWidth: Double? = nil,
        gridStart: Double = 0,
        gridEnd: Double = 0,
        gridMargin: Double = 0,
        spacing: Double = 0,
        gap: Double = 0,
        children: [LayoutBox] = [],
        bg: UInt32 = 0xffffff,
        parentBg: UInt32 = 0xffffff,
        found: Bool = false,
        filtered: Bool = false
    ) {
        self.cell = cell
        self.path = path
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.minW = minW
        self.minH = minH
        self.tw = tw
        self.th = th
        self.ascent = ascent
        self.lineH = lineH
        self.charH = charH
        self.fontSize = fontSize
        self.tiny = tiny
        self.vshift = vshift
        self.image = image
        self.lines = lines
        self.align = align
        self.alignRoom = alignRoom
        self.textWidth = textWidth
        self.gridStart = gridStart
        self.gridEnd = gridEnd
        self.gridMargin = gridMargin
        self.spacing = spacing
        self.gap = gap
        self.children = children
        self.bg = bg
        self.parentBg = parentBg
        self.found = found
        self.filtered = filtered
    }

    public var frame: CGRect {
        CGRect(x: x, y: y, width: w, height: h)
    }
}

// MARK: - Color & Tree Navigation Utilities

public enum TreeSheetsColor {
    /// TreeSheets stores RGB in little-endian integer bytes: `R = n & 0xff`, `G = (n >> 8) & 0xff`, `B = (n >> 16) & 0xff`.
    @inline(__always)
    public static func components(_ native: UInt32) -> (r: UInt8, g: UInt8, b: UInt8) {
        (
            UInt8(native & 0xff),
            UInt8((native >> 8) & 0xff),
            UInt8((native >> 16) & 0xff)
        )
    }

    @inline(__always)
    public static func normalizedComponents(_ native: UInt32) -> (r: Float, g: Float, b: Float) {
        let (r, g, b) = components(native)
        return (Float(r) / 255.0, Float(g) / 255.0, Float(b) / 255.0)
    }

    @inline(__always)
    public static func make(r: UInt8, g: UInt8, b: UInt8) -> UInt32 {
        UInt32(r) | (UInt32(g) << 8) | (UInt32(b) << 16)
    }

    public static func cssHex(_ native: UInt32) -> String {
        let (r, g, b) = components(native)
        return String(format: "#%02x%02x%02x", r, g, b)
    }

    public static func fromCSSHex(_ hex: String) -> UInt32? {
        let trimmed = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard trimmed.count == 6, let rgb = UInt32(trimmed, radix: 16) else { return nil }
        let r = UInt8((rgb >> 16) & 0xff)
        let g = UInt8((rgb >> 8) & 0xff)
        let b = UInt8(rgb & 0xff)
        return make(r: r, g: g, b: b)
    }

    public static func dimmed(_ native: UInt32, factor: Double) -> UInt32 {
        let (r, g, b) = components(native)
        let clamp: (Double) -> UInt8 = { UInt8(max(0, min(255, floor($0)))) }
        return make(
            r: clamp(Double(r) * factor),
            g: clamp(Double(g) * factor),
            b: clamp(Double(b) * factor)
        )
    }
}

public extension Cell {
    func cell(at path: CellPath) -> Cell? {
        var current = self
        for index in path {
            guard let g = current.grid, index >= 0, index < g.cells.count else { return nil }
            current = g.cells[index]
        }
        return current
    }

    mutating func modifyCell(at path: CellPath, _ body: (inout Cell) throws -> Void) rethrows {
        if path.isEmpty {
            try body(&self)
            return
        }
        let head = path[0]
        guard grid != nil, head >= 0, head < grid!.cells.count else { return }
        try grid!.cells[head].modifyCell(at: Array(path.dropFirst()), body)
    }

    func walk(prefix: CellPath = [], visit: (Cell, CellPath) -> Void) {
        visit(self, prefix)
        if let g = grid {
            for (i, child) in g.cells.enumerated() {
                child.walk(prefix: prefix + [i], visit: visit)
            }
        }
    }
}

public extension Sheet {
    func cell(at path: CellPath) -> Cell? {
        root.cell(at: path)
    }

    func requireCell(at path: CellPath) -> Cell {
        root.cell(at: path)!
    }

    func within(_ path: CellPath, ancestor: CellPath) -> Bool {
        guard ancestor.count <= path.count else { return false }
        for (i, value) in ancestor.enumerated() where path[i] != value {
            return false
        }
        return true
    }

    func selectionFor(path: CellPath) -> GridSelection {
        guard let last = path.last else { return GridSelection() }
        let parentPath = Array(path.dropLast())
        guard let cols = root.cell(at: parentPath)?.grid?.cols, cols > 0 else {
            return GridSelection()
        }
        return GridSelection(grid: parentPath, x: last % cols, y: last / cols, w: 1, h: 1)
    }

    func selectedPath() throws -> CellPath {
        guard let s = selection else { throw TreeSheetsError.missingSelection }
        guard let g = root.cell(at: s.grid)?.grid else { throw TreeSheetsError.missingSelection }
        return s.grid + [s.y * g.cols + s.x]
    }

    func insideSelection(inner: GridSelection, outer: GridSelection?) -> Bool {
        guard let outer else { return false }
        guard within(inner.grid, ancestor: outer.grid) else { return false }
        var resolved = inner
        if inner.grid.count > outer.grid.count {
            resolved = selectionFor(path: Array(inner.grid.prefix(outer.grid.count + 1)))
        }
        return resolved.x >= outer.x
            && resolved.y >= outer.y
            && resolved.x + resolved.w <= outer.x + outer.w
            && resolved.y + resolved.h <= outer.y + outer.h
    }

    func selectedCells(recursive: Bool = false) -> [Cell] {
        guard let s = selection, let g = root.cell(at: s.grid)?.grid else { return [] }
        var direct: [Cell] = []
        let maxY = min(g.rows, s.y + s.h)
        let maxX = min(g.cols, s.x + s.w)
        if s.y < maxY && s.x < maxX {
            for y in max(0, s.y)..<maxY {
                for x in max(0, s.x)..<maxX {
                    direct.append(g.cells[y * g.cols + x])
                }
            }
        }
        if !recursive { return direct }
        var all: [Cell] = []
        for c in direct {
            c.walk { child, _ in all.append(child) }
        }
        return all
    }

    func viewSizeBias() -> Int32 {
        guard !view.isEmpty, let viewRoot = root.cell(at: view) else { return 0 }
        var minSize: Int32 = .max
        var found = false
        viewRoot.walk { c, _ in
            if c.grid == nil && !c.text.isEmpty {
                minSize = min(minSize, c.size)
                found = true
            }
        }
        return found ? max(0, minSize) : 0
    }
}

/// Replaces ASCII control bytes `0x00...0x1f` with spaces, matching `cleanText` in `model.ts`.
public func cleanTreeSheetsText(_ text: String) -> String {
    var scalars = String.UnicodeScalarView()
    scalars.reserveCapacity(text.unicodeScalars.count)
    for scalar in text.unicodeScalars {
        if scalar.value <= 0x1f {
            scalars.append(" ")
        } else {
            scalars.append(scalar)
        }
    }
    return String(scalars)
}
