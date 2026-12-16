import Foundation

public enum TreeSheetsPictures {
    /// FNV-1a 64-bit content hash filename matching `pictureName` in `pictures.ts`.
    public static func pictureName(_ picture: Picture) -> String {
        pictureName(format: picture.format, bytes: picture.bytes)
    }

    public static func pictureName(format: PictureFormat, bytes: Data) -> String {
        var value: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x100000001b3
        for byte in bytes {
            value ^= UInt64(byte)
            value = value &* prime
        }
        return "\(value).\(format.fileExtension)"
    }

    public static func pictureIndex(in sheet: inout Sheet, picture: Picture) -> Int {
        // `upstream/src/system.h:898-912` (`AddImageToList`): always clamp display scale before deduplicating/storing.
        var normalized = picture
        normalized.scale = imageScale(picture.scale)
        let candidateName = pictureName(normalized)
        if let idx = sheet.images.firstIndex(where: { existing in
            existing.format == normalized.format
                && imageScale(existing.scale) == normalized.scale
                && existing.levels == normalized.levels
                && (existing.bytes == normalized.bytes || pictureName(existing) == candidateName)
        }) {
            return idx
        }
        sheet.images.append(normalized)
        return sheet.images.count - 1
    }

    /// Compacts `sheet.images` by dropping images unreferenced by any cell in `sheet.root`
    /// and remapping surviving `cell.image` indices in original order (`upstream/src/document.h:307-318, 2096-2099`,
    /// `upstream/src/system.h:925-938`). Returns the number of dropped image slots (and resets any out-of-range
    /// cell image indices to `-1`).
    @discardableResult
    public static func compactUnusedImages(in sheet: inout Sheet) -> Int {
        var usedIndices = Set<Int>()
        var hasOutOfRange = false
        sheet.root.walk { cell, _ in
            if cell.image >= 0 {
                if cell.image < sheet.images.count {
                    usedIndices.insert(cell.image)
                } else {
                    hasOutOfRange = true
                }
            }
        }

        let removedCount = sheet.images.count - usedIndices.count
        guard removedCount > 0 || hasOutOfRange else { return 0 }

        var compacted: [Picture] = []
        compacted.reserveCapacity(usedIndices.count)
        var remap: [Int: Int] = [:]
        remap.reserveCapacity(usedIndices.count)
        for (idx, pic) in sheet.images.enumerated() where usedIndices.contains(idx) {
            remap[idx] = compacted.count
            compacted.append(pic)
        }

        func remapCell(_ cell: inout Cell) {
            if cell.image >= 0 {
                cell.image = remap[cell.image] ?? -1
            }
            if cell.grid != nil {
                for i in cell.grid!.cells.indices {
                    remapCell(&cell.grid!.cells[i])
                }
            }
        }
        remapCell(&sheet.root)
        sheet.images = compacted
        return removedCount
    }

    public static func imageScale(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        return min(TreeSheetsConstants.maxImageScale, max(TreeSheetsConstants.minImageScale, value))
    }

    public static func scaledPicture(_ pic: Picture, percent: Double) -> Picture {
        let nextScale = imageScale(pic.scale / (percent / 100.0))
        guard let levels = pic.levels else {
            return Picture(format: pic.format, scale: nextScale, bytes: pic.bytes, levels: nil)
        }
        let ratio = nextScale / pic.scale
        var nextScales: [Int: Double] = [:]
        for (level, s) in levels.scales {
            nextScales[level] = s * ratio
        }
        return Picture(
            format: pic.format,
            scale: nextScale,
            bytes: pic.bytes,
            levels: PictureLevels(base: imageScale(levels.base * ratio), scales: nextScales)
        )
    }

    /// Computes effective image display scale divisor at `pathDepth` relative to `viewDepth` (`displayedSize = pixels / scale`).
    public static func pictureViewScale(_ pic: Picture, pathDepth: Int, viewDepth: Int) -> Double {
        let level = max(0, pathDepth - viewDepth)
        if let chosen = pic.levels?.scales[level], chosen.isFinite, chosen > 0 {
            return max(TreeSheetsConstants.minImageScale, chosen)
        }
        let base = imageScale(pic.levels?.base ?? pic.scale)
        if pathDepth <= 1 && viewDepth == 0 {
            return base
        }
        let (width, height) = pixels(pic)
        let w = Double(width)
        let h = Double(height)
        let longest = max(w, h)
        let limit: Double = level > 1 ? max(32.0, 160.0 / pow(2.0, Double(level - 2))) : 640.0
        let detail: Double = (longest > 160.0 && base > 1.0) ? max(1.0, base / pow(2.0, Double(viewDepth))) : base
        let thumbnail = min(longest / limit, min(w, h))
        return max(detail, thumbnail)
    }

    public static func resizePictureInView(_ pic: Picture, pathDepth: Int, viewDepth: Int, next: Double) -> Picture {
        if pathDepth <= 1 && viewDepth == 0 && pic.levels == nil {
            return Picture(format: pic.format, scale: imageScale(next), bytes: pic.bytes, levels: nil)
        }
        let level = max(0, pathDepth - viewDepth)
        let base = pic.levels?.base ?? pic.scale
        let original = Picture(format: pic.format, scale: base, bytes: pic.bytes, levels: nil)
        var scales = pic.levels?.scales ?? [:]
        if next == pictureViewScale(original, pathDepth: pathDepth, viewDepth: viewDepth) {
            scales.removeValue(forKey: level)
        } else {
            scales[level] = next
        }
        if scales.isEmpty {
            return original
        }
        return Picture(
            format: pic.format,
            scale: imageScale(next),
            bytes: pic.bytes,
            levels: PictureLevels(base: base, scales: scales)
        )
    }

    public static func maximumPictureScale(_ pic: Picture, pathDepth: Int, viewDepth: Int) -> Double {
        let (w, h) = pixels(pic)
        let shortest = Double(max(1, min(w, h)))
        return (pathDepth <= 1 && viewDepth == 0 && pic.levels == nil) ? imageScale(shortest) : shortest
    }

    /// Reads the EXIF `0x0112` orientation tag (`1...8`) from a JPEG APP1 segment, returning `nil` if absent or non-JPEG.
    public static func jpegExifOrientation(_ data: Data) -> Int? {
        TreeSheetsImageResampler.jpegExifOrientation(data)
    }

    /// Reads PNG IHDR or JPEG SOF + EXIF orientation (`0x0112` values `5...8` swap axes) matching `pixels()` in `pictures.ts`.
    public static func pixels(_ pic: Picture) -> (width: Int, height: Int) {
        let bytes = [UInt8](pic.bytes)
        func u16BE(_ offset: Int) -> Int? {
            guard offset >= 0 else { return nil }
            let (end, overflow) = offset.addingReportingOverflow(2)
            guard !overflow, end <= bytes.count else { return nil }
            return (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
        }
        func u16(_ offset: Int, littleEndian: Bool) -> Int? {
            guard offset >= 0 else { return nil }
            let (end, overflow) = offset.addingReportingOverflow(2)
            guard !overflow, end <= bytes.count else { return nil }
            return littleEndian
                ? (Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8))
                : ((Int(bytes[offset]) << 8) | Int(bytes[offset + 1]))
        }
        func u32BE(_ offset: Int) -> UInt32? {
            guard offset >= 0 else { return nil }
            let (end, overflow) = offset.addingReportingOverflow(4)
            guard !overflow, end <= bytes.count else { return nil }
            return (UInt32(bytes[offset]) << 24)
                | (UInt32(bytes[offset + 1]) << 16)
                | (UInt32(bytes[offset + 2]) << 8)
                | UInt32(bytes[offset + 3])
        }
        func u32(_ offset: Int, littleEndian: Bool) -> UInt32? {
            guard offset >= 0 else { return nil }
            let (end, overflow) = offset.addingReportingOverflow(4)
            guard !overflow, end <= bytes.count else { return nil }
            return littleEndian
                ? (UInt32(bytes[offset])
                    | (UInt32(bytes[offset + 1]) << 8)
                    | (UInt32(bytes[offset + 2]) << 16)
                    | (UInt32(bytes[offset + 3]) << 24))
                : u32BE(offset)
        }
        func swapsExifAxes(start: Int, end: Int) -> Bool {
            guard start >= 0, end <= bytes.count, end >= start, end - start >= 14 else { return false }
            guard u32BE(start) == 0x45786966, u16BE(start + 4) == 0 else { return false }
            let tiff = start + 6
            guard let order = u16BE(tiff), (order == 0x4949 || order == 0x4d4d) else { return false }
            let le = (order == 0x4949)
            guard u16(tiff + 2, littleEndian: le) == 42,
                  let rawDirOffset = u32(tiff + 4, littleEndian: le),
                  let dirOffset = Int(exactly: rawDirOffset),
                  dirOffset >= 8 else {
                return false
            }
            let (dir, dirOverflow) = tiff.addingReportingOverflow(dirOffset)
            guard !dirOverflow else { return false }
            let (dirHeaderEnd, hdrOverflow) = dir.addingReportingOverflow(2)
            guard !hdrOverflow, dirHeaderEnd <= end,
                  let count = u16(dir, littleEndian: le) else {
                return false
            }
            var entry = dirHeaderEnd
            var i = 0
            while i < count {
                let (entryEnd, entryOverflow) = entry.addingReportingOverflow(12)
                guard !entryOverflow, entryEnd <= end else { break }
                defer {
                    i += 1
                    entry = entryEnd
                }
                guard u16(entry, littleEndian: le) == 0x0112,
                      u16(entry + 2, littleEndian: le) == 3,
                      u32(entry + 4, littleEndian: le) == 1,
                      let orientation = u16(entry + 8, littleEndian: le) else {
                    continue
                }
                return orientation >= 5 && orientation <= 8
            }
            return false
        }

        if pic.format == .png {
            guard bytes.count >= 24 else { return (0, 0) }
            let pngSig: [UInt8] = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
            let ihdrSig: [UInt8] = [0x49, 0x48, 0x44, 0x52]
            for k in 0..<8 where bytes[k] != pngSig[k] {
                return (0, 0)
            }
            for k in 0..<4 where bytes[12 + k] != ihdrSig[k] {
                return (0, 0)
            }
            guard let rawW = u32BE(16),
                  let rawH = u32BE(20),
                  rawW >= 1, rawW <= 65_535,
                  rawH >= 1, rawH <= 65_535 else {
                return (0, 0)
            }
            return (Int(rawW), Int(rawH))
        }

        guard bytes.count >= 4, bytes[0] == 0xff, bytes[1] == 0xd8 else {
            return (0, 0)
        }

        var width = 0
        var height = 0
        var rotated = false
        var i = 2
        while i + 4 <= bytes.count {
            if bytes[i] != 0xff {
                i += 1
                continue
            }
            i += 1
            guard i < bytes.count else { break }
            let marker = bytes[i]
            i += 1
            if marker == 0xff {
                i -= 1
                continue
            }
            if marker == 0xda || marker == 0xd9 {
                break
            }
            // Standalone markers without 2-byte length payloads (`0x00` stuffed byte, `0x01` TEM, `0xd0...0xd8` RST0..RST7/SOI)
            if marker == 0x00 || marker == 0x01 || (marker >= 0xd0 && marker <= 0xd8) {
                continue
            }
            guard let length = u16BE(i), length >= 2 else { break }
            let (nextPos, nextOverflow) = i.addingReportingOverflow(length)
            if marker == 0xe1 {
                let segEnd = nextOverflow ? bytes.count : min(bytes.count, nextPos)
                rotated = rotated || swapsExifAxes(start: i + 2, end: segEnd)
            }
            if marker >= 0xc0 && marker <= 0xcf && marker != 0xc4 && marker != 0xc8 && marker != 0xcc {
                guard let hVal = u16BE(i + 3), let wVal = u16BE(i + 5) else { break }
                height = hVal
                width = wVal
                break
            }
            guard !nextOverflow, nextPos <= bytes.count else { break }
            i = nextPos
        }
        return rotated ? (height, width) : (width, height)
    }
}
