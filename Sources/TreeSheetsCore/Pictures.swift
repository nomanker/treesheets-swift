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
        let candidateName = pictureName(picture)
        if let idx = sheet.images.firstIndex(where: { existing in
            existing.format == picture.format
                && existing.scale == picture.scale
                && existing.levels == picture.levels
                && (existing.bytes == picture.bytes || pictureName(existing) == candidateName)
        }) {
            return idx
        }
        sheet.images.append(picture)
        return sheet.images.count - 1
    }

    public static func imageScale(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        return min(100.0, max(1.0 / 16.0, value))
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
        if let chosen = pic.levels?.scales[level] {
            return chosen
        }
        let base = pic.levels?.base ?? pic.scale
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

    /// Reads PNG IHDR or JPEG SOF + EXIF orientation (`0x0112` values `5...8` swap axes) matching `pixels()` in `pictures.ts`.
    public static func pixels(_ pic: Picture) -> (width: Int, height: Int) {
        let bytes = [UInt8](pic.bytes)
        func u16BE(_ offset: Int) -> Int {
            (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
        }
        func u16(_ offset: Int, littleEndian: Bool) -> Int {
            littleEndian
                ? (Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8))
                : u16BE(offset)
        }
        func u32BE(_ offset: Int) -> Int {
            (Int(bytes[offset]) << 24)
                | (Int(bytes[offset + 1]) << 16)
                | (Int(bytes[offset + 2]) << 8)
                | Int(bytes[offset + 3])
        }
        func u32(_ offset: Int, littleEndian: Bool) -> Int {
            littleEndian
                ? (Int(bytes[offset])
                    | (Int(bytes[offset + 1]) << 8)
                    | (Int(bytes[offset + 2]) << 16)
                    | (Int(bytes[offset + 3]) << 24))
                : u32BE(offset)
        }
        func swapsExifAxes(start: Int, end: Int) -> Bool {
            guard end <= bytes.count, end - start >= 14 else { return false }
            guard u32BE(start) == 0x45786966, u16BE(start + 4) == 0 else { return false }
            let tiff = start + 6
            let order = u16BE(tiff)
            guard order == 0x4949 || order == 0x4d4d else { return false }
            let le = (order == 0x4949)
            guard u16(tiff + 2, littleEndian: le) == 42 else { return false }
            let dirOffset = u32(tiff + 4, littleEndian: le)
            guard dirOffset >= 0 else { return false }
            let dir = tiff + dirOffset
            guard dir + 2 <= end else { return false }
            let count = u16(dir, littleEndian: le)
            var entry = dir + 2
            var i = 0
            while i < count && entry + 12 <= end {
                defer {
                    i += 1
                    entry += 12
                }
                guard u16(entry, littleEndian: le) == 0x0112,
                      u16(entry + 2, littleEndian: le) == 3,
                      u32(entry + 4, littleEndian: le) == 1 else {
                    continue
                }
                let orientation = u16(entry + 8, littleEndian: le)
                return orientation >= 5 && orientation <= 8
            }
            return false
        }

        if pic.format == .png {
            guard bytes.count >= 24 else { return (0, 0) }
            return (u32BE(16), u32BE(20))
        }

        var width = 0
        var height = 0
        var rotated = false
        var i = 2
        while i + 9 <= bytes.count {
            if bytes[i] != 0xff {
                i += 1
                continue
            }
            i += 1
            let marker = bytes[i]
            i += 1
            if marker == 0xff {
                i -= 1
                continue
            }
            if marker == 0xda || marker == 0xd9 {
                break
            }
            guard i + 2 <= bytes.count else { break }
            let length = u16BE(i)
            if length < 2 { break }
            if marker == 0xe1 {
                rotated = rotated || swapsExifAxes(start: i + 2, end: min(bytes.count, i + length))
            }
            if marker >= 0xc0 && marker <= 0xcf && marker != 0xc4 && marker != 0xc8 && marker != 0xcc {
                guard i + 7 <= bytes.count else { break }
                height = u16BE(i + 3)
                width = u16BE(i + 5)
                break
            }
            i += length
        }
        return rotated ? (height, width) : (width, height)
    }
}
