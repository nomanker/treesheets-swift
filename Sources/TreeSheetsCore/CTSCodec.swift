import Foundation

/// Native `.cts` binary format reader and writer (versions `1...31`), porting `cts.ts`.
public enum TreeSheetsCTS {
    public static let ctsVersion: UInt8 = TreeSheetsConstants.ctsVersion

    private static let magic: [UInt8] = [84, 83, 70, 70] // "TSFF"
    private static let pngSignature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
    private static let pngIEND: [UInt8] = [73, 69, 78, 68] // "IEND"
    private static let pictureLevelsMarker: [UInt8] = Array("TS-PICS1".utf8)
    private static let viewStateMarker: [UInt8] = Array("TS-VIEW1".utf8)

    /// Parses and validates the `.cts` magic header, version, and encryption flag.
    public static func header(_ data: Data) throws -> (version: UInt8, encrypted: Bool) {
        guard data.count >= 5 else {
            throw TreeSheetsError.invalidMagic
        }
        let s = data.startIndex
        guard data[s] == magic[0],
              data[s + 1] == magic[1],
              data[s + 2] == magic[2],
              data[s + 3] == magic[3] else {
            throw TreeSheetsError.invalidMagic
        }
        let version = data[s + 4]
        if version < 1 {
            throw TreeSheetsError.corruptedFile("Invalid CTS version (0).")
        }
        if version > ctsVersion {
            throw TreeSheetsError.newerVersion(version)
        }
        if version >= 30 {
            guard data.count >= 6 else {
                throw TreeSheetsError.corruptedFile("File corrupted!")
            }
            let encByte = data[s + 5]
            if encByte != 0 && encByte != 1 {
                throw TreeSheetsError.unknownEncryptionMethod(encByte)
            }
            return (version: version, encrypted: encByte == 1)
        }
        return (version: version, encrypted: false)
    }

    private static func readLegacyImage(_ r: CTSReader, format: PictureFormat) throws -> Data {
        let start = r.pos
        switch format {
        case .png:
            guard r.remaining >= 8 else {
                throw TreeSheetsError.corruptedFile("Corrupt PNG header.")
            }
            for i in 0..<8 {
                if r.bytes[start + i] != pngSignature[i] {
                    throw TreeSheetsError.corruptedFile("Corrupt PNG header.")
                }
            }
            try r.take(8)
            var isEnd = false
            while !isEnd {
                let rawLength = try r.u32(bigEndian: true)
                let name = try r.take(4)
                guard let length = Int(exactly: rawLength),
                      length >= 0,
                      r.remaining >= 4,
                      length <= r.remaining - 4 else {
                    throw TreeSheetsError.corruptedFile("File corrupted!")
                }
                let (payloadAndCRC, overflow) = length.addingReportingOverflow(4)
                guard !overflow else {
                    throw TreeSheetsError.corruptedFile("File corrupted!")
                }
                try r.take(payloadAndCRC)
                isEnd = name.elementsEqual(pngIEND)
            }

        case .jpeg:
            let b0 = try r.u8()
            let b1 = try r.u8()
            guard b0 == 255, b1 == 216 else {
                throw TreeSheetsError.corruptedFile("JPEG file is corrupted!")
            }
            while true {
                if try r.u8() != 255 {
                    continue
                }
                var marker = try r.u8()
                while marker == 255 {
                    marker = try r.u8()
                }
                if marker == 217 { // 0xD9 EOI
                    break
                }
                if marker == 0 || marker == 1 || (marker >= 208 && marker <= 215) {
                    continue
                }
                let hi = Int(try r.u8())
                let lo = Int(try r.u8())
                let len = 256 * hi + lo
                guard len >= 2 else {
                    throw TreeSheetsError.corruptedFile("JPEG file is corrupted!")
                }
                try r.take(len - 2)
            }
        }
        return Data(r.bytes[start..<r.pos])
    }

    /// Reads an unencrypted `.cts` binary buffer (versions `1...31`) into a `Sheet`.
    public static func readCTS(_ data: Data) throws -> Sheet {
        let (v, encrypted) = try header(data)
        if encrypted {
            throw TreeSheetsError.passwordRequired
        }

        let r = CTSReader(data)
        try r.take(v >= 30 ? 6 : 5)

        let selW = v >= 21 ? Int(try r.u8()) : 1
        let selH = v >= 21 ? Int(try r.u8()) : 1
        let zoom = v >= 23 ? Int(try r.u8()) : 0
        let autoExport = v >= 30 ? try r.u8() : 0

        var images: [Picture] = []
        while true {
            let typeByte = try r.u8()
            if typeByte == 68 { // 'D'
                break
            }
            let format: PictureFormat
            if typeByte == 73 { // 'I'
                format = .png
            } else if typeByte == 74 { // 'J'
                format = .jpeg
            } else {
                throw TreeSheetsError.corruptedFile("Invalid image block.")
            }

            if v < 9 {
                _ = try r.text()
            }
            let scale = v >= 19 ? TreeSheetsPictures.imageScale(try r.extended()) : 1.0
            let imageBytes: Data
            if v >= 22 {
                let rawLen = try r.i64()
                guard rawLen >= 0,
                      let byteLen = Int(exactly: rawLen),
                      byteLen <= r.remaining else {
                    throw TreeSheetsError.corruptedFile("File corrupted!")
                }
                imageBytes = try r.takeData(byteLen)
            } else {
                imageBytes = try readLegacyImage(r, format: format)
            }
            images.append(Picture(format: format, scale: scale, bytes: imageBytes))
        }

        let compressedSlice = try r.take(r.remaining)
        let uncompressedData = try CTSZlib.inflate(Data(compressedSlice))
        let b = CTSReader(uncompressedData)

        var marked: CellPath = []
        var legacyDate = Int64(Date().timeIntervalSince1970 * 1000)

        func readCell(path: CellPath, parentSize: Int32, parentVertical: Bool) throws -> Cell {
            var c = Cell(edited: legacyDate)
            c.size = parentSize
            c.vertical = parentVertical
            c.type = try b.u8()

            if v >= 8 {
                c.background = try b.u32() & 0xffffff
                c.color = try b.u32() & 0xffffff
            }
            if v >= 15 {
                c.draw = try b.u8()
            }
            if v >= 25 {
                TreeSheetsNodeContent.decodeNote(into: &c, rawNote: try b.text())
            }
            if v >= 28 {
                c.align = try b.u8()
                if c.align > 3 { c.align = 0 }
            }
            if v >= 29 {
                c.valign = try b.u8()
                if c.valign > 3 { c.valign = 0 }
            }

            let flags = try b.u8()
            let content = flags & 127
            if content > 3 {
                throw TreeSheetsError.corruptedFile("Invalid cell contents.")
            }
            if (flags & 128) != 0 {
                marked = path
            }

            if content == 0 || content == 2 {
                c.text = cleanTreeSheetsText(try b.text())
                if v <= 11 {
                    _ = try b.u32()
                }
                let rawSize = Int(try b.i32())
                c.size = Int32(max(-512, min(512, rawSize)))
                let img = Int(try b.i32())
                c.image = (img >= 0 && img < images.count) ? img : -1
                c.style = v >= 7 ? try b.u32() : 0
                if v >= 14 {
                    c.edited = try b.i64()
                } else {
                    c.edited = legacyDate
                    legacyDate &+= -1
                }

                let maxScalars = c.text.unicodeScalars.count
                if v >= 27 {
                    guard let count = Int(exactly: try b.u32()), count >= 0, count <= maxScalars else {
                        throw TreeSheetsError.corruptedFile("Invalid text runs.")
                    }
                    var end = 0
                    for _ in 0..<count {
                        let rawStart = Int(try b.u32())
                        let rawLength = Int(try b.u32())
                        let style = try b.u32()
                        let rawColor = try b.u32()
                        let start = min(maxScalars, max(rawStart, end))
                        let length = max(0, min(rawLength, maxScalars - start))
                        if length > 0 {
                            let runColor: UInt32? = (rawColor & 0x1000000) != 0 ? (rawColor & 0xffffff) : nil
                            c.runs.append(TextRun(start: start, length: length, style: style, color: runColor))
                            end = start + length
                        }
                    }
                }
                if v >= 31 {
                    guard let count = Int(exactly: try b.u32()), count >= 0, count <= maxScalars else {
                        throw TreeSheetsError.corruptedFile("Invalid text links.")
                    }
                    var end = 0
                    for _ in 0..<count {
                        let rawStart = Int(try b.u32())
                        let rawLength = Int(try b.u32())
                        let internalLink = (try b.u8()) != 0
                        let target = try b.text()
                        let start = min(maxScalars, max(rawStart, end))
                        let length = max(0, min(rawLength, maxScalars - start))
                        if length > 0 && !target.isEmpty {
                            c.links.append(TextLink(start: start, length: length, internalLink: internalLink, target: target))
                            end = start + length
                        }
                    }
                }
            }

            if content == 1 || content == 2 {
                let cols = Int(try b.i32())
                let rows = Int(try b.i32())
                let (cellCount, overflow) = cols.multipliedReportingOverflow(by: rows)
                if cols < 1
                    || rows < 1
                    || overflow
                    || cellCount > TreeSheetsConstants.maxCells
                    || path.count >= TreeSheetsConstants.maxDepth
                    || cellCount > b.remaining / 2
                {
                    throw TreeSheetsError.invalidDimensions("Invalid grid dimensions.")
                }

                var border: UInt32 = TreeSheetsConstants.defaultGridBorder
                var spacing: Int = 3
                if v >= 10 {
                    border = try b.u32() & 0xffffff
                    spacing = max(0, min(Int(try b.i32()), 32))
                }
                if v >= 11 {
                    c.vertical = (try b.u8()) != 0
                }
                var folded = false
                if v >= 16 {
                    folded = (try b.u8()) != 0
                    if v <= 17 && folded {
                        c.image = -1
                    }
                }
                var widths: [Int]
                if v >= 13 {
                    widths = []
                    widths.reserveCapacity(cols)
                    for _ in 0..<cols {
                        widths.append(max(5, min(100_000, Int(try b.i32()))))
                    }
                } else {
                    widths = Array(repeating: 80, count: cols)
                }

                var cells: [Cell] = []
                cells.reserveCapacity(cellCount)
                for i in 0..<cellCount {
                    var childPath = path
                    childPath.append(i)
                    cells.append(try readCell(path: childPath, parentSize: c.size, parentVertical: c.vertical))
                }

                var g = try Grid(
                    cols: cols,
                    rows: rows,
                    border: border,
                    spacing: spacing,
                    folded: folded,
                    cells: cells
                )
                g.widths = widths
                c.grid = g
            }

            return c
        }

        let root = try readCell(path: [], parentSize: 0, parentVertical: true)
        guard root.grid != nil else {
            throw TreeSheetsError.corruptedFile("Missing root grid.")
        }

        var tags: [TagEntry] = []
        var tagIndexByName: [String: Int] = [:]
        if v >= 11 {
            while b.remaining >= 4 {
                let rawTag = try b.text()
                if rawTag.isEmpty {
                    break
                }
                let cleanedTag = cleanTreeSheetsText(rawTag)
                let bg: UInt32
                let fg: UInt32
                if v >= 24 {
                    bg = try b.u32()
                    fg = try b.u32()
                } else {
                    bg = 0xffffff
                    fg = 0xff0000
                }
                guard !cleanedTag.isEmpty else { continue }
                if let existing = tagIndexByName[cleanedTag] {
                    tags[existing].background = bg
                    tags[existing].foreground = fg
                } else {
                    tagIndexByName[cleanedTag] = tags.count
                    tags.append(TagEntry(name: cleanedTag, background: bg, foreground: fg))
                }
            }
        }

        if b.hasPrefix(pictureLevelsMarker) {
            try b.take(pictureLevelsMarker.count)
            guard let count = Int(exactly: try b.u32()), count >= 0, count <= images.count else {
                throw TreeSheetsError.corruptedFile("Invalid picture sizes.")
            }
            for _ in 0..<count {
                let rawImgIndex = try b.u32()
                let base = try b.extended()
                let rawLength = try b.u32()
                guard let imgIndex = Int(exactly: rawImgIndex),
                      let length = Int(exactly: rawLength),
                      imgIndex >= 0,
                      imgIndex < images.count,
                      base.isFinite,
                      base >= Double.leastNormalMagnitude,
                      length >= 0,
                      length <= TreeSheetsConstants.maxDepth + 1 else {
                    throw TreeSheetsError.corruptedFile("Invalid picture sizes.")
                }
                var scales: [Int: Double] = [:]
                for _ in 0..<length {
                    let rawLevel = try b.u32()
                    let scale = try b.extended()
                    guard let level = Int(exactly: rawLevel),
                          level >= 0,
                          level <= TreeSheetsConstants.maxDepth,
                          scale.isFinite,
                          scale >= Double.leastNormalMagnitude else {
                        throw TreeSheetsError.corruptedFile("Invalid picture size.")
                    }
                    scales[level] = scale
                }
                images[imgIndex].levels = PictureLevels(base: base, scales: scales)
            }
        }

        var selection: GridSelection
        if let last = marked.last {
            let parentPath = Array(marked.dropLast())
            guard let parentGrid = root.cell(at: parentPath)?.grid, parentGrid.cols > 0 else {
                throw TreeSheetsError.corruptedFile("Invalid selection path.")
            }
            let sx = last % parentGrid.cols
            let sy = last / parentGrid.cols
            let sw = max(1, min(selW, parentGrid.cols - sx))
            let sh = max(1, min(selH, parentGrid.rows - sy))
            selection = GridSelection(grid: parentPath, x: sx, y: sy, w: sw, h: sh)
        } else {
            selection = GridSelection()
        }

        var view = Array(selection.grid.prefix(max(0, zoom)))
        var restoredSelection: GridSelection? = selection

        if b.hasPrefix(viewStateMarker) {
            try b.take(viewStateMarker.count)
            let width = Int(exactly: try b.u32()) ?? Int.max
            let height = Int(exactly: try b.u32()) ?? Int.max
            guard let depth = Int(exactly: try b.u32()),
                  depth >= 0,
                  depth <= TreeSheetsConstants.maxDepth else {
                throw TreeSheetsError.corruptedFile("Invalid view depth.")
            }
            view = []
            view.reserveCapacity(depth)
            var owner = root
            for _ in 0..<depth {
                guard let index = Int(exactly: try b.u32()),
                      let ownerGrid = owner.grid,
                      index >= 0,
                      index < ownerGrid.cells.count else {
                    throw TreeSheetsError.corruptedFile("Invalid view path.")
                }
                let next = ownerGrid.cells[index]
                guard next.grid != nil else {
                    throw TreeSheetsError.corruptedFile("Invalid view path.")
                }
                view.append(index)
                owner = next
            }
            if width == 0 && height == 0 {
                restoredSelection = nil
            } else {
                guard let selGrid = root.cell(at: selection.grid)?.grid,
                      selection.x >= 0, selection.x < selGrid.cols,
                      selection.y >= 0, selection.y < selGrid.rows else {
                    throw TreeSheetsError.corruptedFile("Invalid selection grid.")
                }
                selection.w = max(1, min(width, selGrid.cols - selection.x))
                selection.h = max(1, min(height, selGrid.rows - selection.y))
                restoredSelection = selection
            }
        }

        return Sheet(
            root: root,
            images: images,
            tags: tags,
            selection: restoredSelection,
            view: view,
            autoExport: autoExport
        )
    }

    /// Serializes a `Sheet` into `.cts` version 31 binary format.
    public static func writeCTS(_ doc: Sheet) throws -> Data {
        guard doc.root.grid != nil else {
            throw TreeSheetsError.corruptedFile("Missing root grid.")
        }

        let out = CTSWriter()
        let body = CTSWriter()

        out.raw(magic)
        out.u8(ctsVersion)
        out.u8(0) // unencrypted flag

        let s = doc.selection
        let selectedGrid = s.flatMap { doc.root.cell(at: $0.grid)?.grid }
        let markedPath: CellPath?
        if let s, (s.w != 0 || s.h != 0), let selectedGrid {
            let clampedY = max(0, min(s.y, selectedGrid.rows - 1))
            let clampedX = max(0, min(s.x, selectedGrid.cols - 1))
            let idx = clampedY * selectedGrid.cols + clampedX
            if idx >= 0 && idx < selectedGrid.cells.count {
                markedPath = s.grid + [idx]
            } else {
                markedPath = nil
            }
        } else {
            markedPath = nil
        }

        out.u8(UInt8(clamping: max(0, min(255, s?.w ?? 0))))
        out.u8(UInt8(clamping: max(0, min(255, s?.h ?? 0))))
        out.u8(markedPath != nil ? UInt8(clamping: min(255, doc.view.count)) : 0)
        out.u8(doc.autoExport & 7)

        var usedImages = Set<Int>()
        doc.root.walk { c, _ in
            if c.image >= 0 && c.image < doc.images.count {
                usedImages.insert(c.image)
            }
        }

        var remappedImageIds: [Int: Int] = [:]
        var orderedImages: [(oldIndex: Int, newIndex: Int)] = []
        for (i, image) in doc.images.enumerated() {
            guard usedImages.contains(i) else { continue }
            let newIndex = remappedImageIds.count
            remappedImageIds[i] = newIndex
            orderedImages.append((i, newIndex))
            out.u8(image.format.asciiByte)
            try out.extended(TreeSheetsPictures.imageScale(image.scale))
            out.i64(Int64(image.bytes.count))
            out.raw(image.bytes)
        }
        out.u8(68) // 'D'

        func writeCell(_ c: Cell, path: CellPath) {
            body.u8(c.type)
            body.u32(c.background)
            body.u32(c.color)
            body.u8(c.draw)
            body.text(TreeSheetsNodeContent.encodeNote(c))
            body.u8(c.align)
            body.u8(c.valign)

            let savedImageIndex = remappedImageIds[c.image] ?? -1
            let hasText = !c.text.isEmpty
                || !c.note.isEmpty
                || c.style != 0
                || c.size != 0
                || savedImageIndex >= 0
                || c.type == 6
            let baseFlags: UInt8
            if hasText {
                baseFlags = (c.grid != nil) ? 2 : 0
            } else {
                baseFlags = (c.grid != nil) ? 1 : 3
            }
            let markedBit: UInt8 = (markedPath == path) ? 128 : 0
            body.u8(baseFlags | markedBit)

            if hasText {
                body.text(c.text)
                body.i32(c.size)
                body.i32(Int32(savedImageIndex))
                body.u32(c.style)
                body.i64(c.edited)

                let runs = (c.type == 6) ? [] : c.runs
                let links = (c.type == 6) ? [] : c.links

                body.u32(UInt32(runs.count))
                for r in runs {
                    body.u32(UInt32(max(0, r.start)))
                    body.u32(UInt32(max(0, r.length)))
                    body.u32(r.style)
                    if let color = r.color {
                        body.u32((color & 0xffffff) | 0x1000000)
                    } else {
                        body.u32(0)
                    }
                }

                body.u32(UInt32(links.count))
                for link in links {
                    body.u32(UInt32(max(0, link.start)))
                    body.u32(UInt32(max(0, link.length)))
                    body.u8(link.internalLink ? 1 : 0)
                    body.text(link.target)
                }
            }

            if let g = c.grid {
                body.i32(Int32(clamping: g.cols))
                body.i32(Int32(clamping: g.rows))
                body.u32(g.border)
                body.i32(Int32(clamping: g.spacing))
                body.u8(c.vertical ? 1 : 0)
                body.u8(g.folded ? 1 : 0)
                for width in g.widths {
                    body.i32(Int32(clamping: width))
                }
                for (idx, child) in g.cells.enumerated() {
                    var childPath = path
                    childPath.append(idx)
                    writeCell(child, path: childPath)
                }
            }
        }

        writeCell(doc.root, path: [])

        for tag in doc.tags where !tag.name.isEmpty {
            body.text(tag.name)
            body.u32(tag.background)
            body.u32(tag.foreground)
        }
        body.text("")

        let sizedImages = orderedImages.filter { doc.images[$0.oldIndex].levels != nil }
        if !sizedImages.isEmpty {
            body.raw(pictureLevelsMarker)
            body.u32(UInt32(sizedImages.count))
            for (oldIdx, newIdx) in sizedImages {
                let levels = doc.images[oldIdx].levels!
                body.u32(UInt32(newIdx))
                try body.extended(levels.base)
                let sortedScales = levels.scales.sorted { $0.key < $1.key }
                body.u32(UInt32(sortedScales.count))
                for (level, scale) in sortedScales {
                    body.u32(UInt32(level))
                    try body.extended(scale)
                }
            }
        }

        let needsViewState: Bool = {
            if let s, (s.w > 255 || s.h > 255) {
                return true
            }
            if doc.view.count > 255 {
                return true
            }
            if !doc.view.isEmpty {
                guard let s, markedPath != nil else {
                    return true
                }
                for (i, v) in doc.view.enumerated() {
                    if i >= s.grid.count || s.grid[i] != v {
                        return true
                    }
                }
            }
            return false
        }()

        if needsViewState {
            body.raw(viewStateMarker)
            body.u32(UInt32(max(0, s?.w ?? 0)))
            body.u32(UInt32(max(0, s?.h ?? 0)))
            body.u32(UInt32(doc.view.count))
            for index in doc.view {
                body.u32(UInt32(index))
            }
        }

        let compressedBody = try CTSZlib.deflate(body.data(), level: 9)
        out.raw(compressedBody)
        return out.data()
    }
}
