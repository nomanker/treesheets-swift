import Foundation
import CoreGraphics
private import ImageIO
private import Accelerate

/// Straight-alpha 8-bit RGBA pixel buffer (`data.count == width * height * 4`).
public struct RGBAPixelBuffer: Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var data: [UInt8]

    public static let maxDimension: Int = 32_768
    public static let maxPixelBytes: Int = 256 * 1024 * 1024

    public static func checkedRGBAByteCount(width: Int, height: Int) throws -> Int {
        guard width >= 1, height >= 1, width <= maxDimension, height <= maxDimension else {
            throw TreeSheetsError.invalidDimensions("Invalid RGBA dimensions (\(width)x\(height)).")
        }
        let (pixelCount, pOverflow) = width.multipliedReportingOverflow(by: height)
        let (byteCount, bOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        guard !pOverflow, !bOverflow, byteCount <= maxPixelBytes else {
            throw TreeSheetsError.invalidDimensions("RGBA image dimensions exceed maximum supported pixel buffer (\(width)x\(height)).")
        }
        return byteCount
    }

    public init(width: Int, height: Int, data: [UInt8]) throws {
        let expectedBytes = try Self.checkedRGBAByteCount(width: width, height: height)
        guard data.count == expectedBytes else {
            throw TreeSheetsError.invalidDimensions("Invalid RGBA pixel buffer (\(width)x\(height), \(data.count) bytes).")
        }
        self.width = width
        self.height = height
        self.data = data
    }
}

/// High-quality RGBA image resampler and codec porting `resample.ts` and `image-commands.ts`.
public enum TreeSheetsImageResampler {
    private struct InterpolationStep {
        let first: Int
        let next: Int
        let fraction: Double
    }

    private static func interpolation(source: Int, target: Int) -> [InterpolationStep] {
        let last = source - 1
        let step: Double = target > 1 ? Double(last) / Double(target - 1) : 0.0
        var result: [InterpolationStep] = []
        result.reserveCapacity(target)
        for index in 0..<target {
            let position: Double = (target == 1) ? (Double(last) / 2.0) : (Double(index) * step)
            let first = Int(floor(position))
            let next = min(last, first + 1)
            result.append(InterpolationStep(first: first, next: next, fraction: position - Double(first)))
        }
        return result
    }

    private static func bilinear(_ source: RGBAPixelBuffer, width: Int, height: Int) throws -> RGBAPixelBuffer {
        if source.width == width && source.height == height {
            return source
        }
        let byteCount = try RGBAPixelBuffer.checkedRGBAByteCount(width: width, height: height)
        var out = [UInt8](repeating: 0, count: byteCount)
        let columns = interpolation(source: source.width, target: width)
        let rows = interpolation(source: source.height, target: height)
        var write = 0

        source.data.withUnsafeBufferPointer { srcBuf in
            for row in rows {
                let rowFirstOffset = row.first * source.width
                let rowNextOffset = row.next * source.width
                let oneMinusRow = 1.0 - row.fraction
                for col in columns {
                    let top = 4 * (rowFirstOffset + col.first)
                    let bottom = 4 * (rowNextOffset + col.first)
                    let right = 4 * (col.next - col.first)
                    let oneMinusCol = 1.0 - col.fraction
                    for channel in 0..<4 {
                        let above = Double(srcBuf[top + channel]) * oneMinusCol
                            + Double(srcBuf[top + right + channel]) * col.fraction
                        let below = Double(srcBuf[bottom + channel]) * oneMinusCol
                            + Double(srcBuf[bottom + right + channel]) * col.fraction
                        let mixed = above * oneMinusRow + below * row.fraction
                        out[write] = UInt8(clamping: Int(floor(mixed + 0.5)))
                        write += 1
                    }
                }
            }
        }

        return try RGBAPixelBuffer(width: width, height: height, data: out)
    }

    /// Resamples a straight-alpha RGBA pixel buffer to `(width, height)`, matching `wxImage::Scale` and `resample.ts` byte-for-byte.
    public static func resampleRGBA(_ source: RGBAPixelBuffer, width: Int, height: Int) throws -> RGBAPixelBuffer {
        _ = try RGBAPixelBuffer.checkedRGBAByteCount(width: width, height: height)
        if source.width == width && source.height == height {
            return source
        }

        var working = source
        if width <= working.width && height <= working.height {
            let factor = Int(floor(min(Double(working.width) / Double(width), Double(working.height) / Double(height))))
            if factor >= 1 {
                working = try bilinear(working, width: width * factor, height: height * factor)
                if factor == 1 {
                    return working
                }
            }
        }

        let outBytes = try RGBAPixelBuffer.checkedRGBAByteCount(width: width, height: height)
        var out = [UInt8](repeating: 0, count: outBytes)
        let columns: [(start: Int, end: Int)] = (0..<width).map { x in
            let start = Int(floor(Double(x * working.width) / Double(width)))
            let end = Int(ceil(Double((x + 1) * working.width) / Double(width)))
            return (start, end)
        }

        var write = 0
        working.data.withUnsafeBufferPointer { srcBuf in
            for y in 0..<height {
                let top = Int(floor(Double(y * working.height) / Double(height)))
                let bottom = Int(ceil(Double((y + 1) * working.height) / Double(height)))
                let spanY = bottom - top
                for col in columns {
                    var red = 0
                    var green = 0
                    var blue = 0
                    var alpha = 0
                    for sy in top..<bottom {
                        let rowBase = sy * working.width
                        for x in col.start..<col.end {
                            let i = (rowBase + x) * 4
                            let a = Int(srcBuf[i + 3])
                            red += Int(srcBuf[i]) * a
                            green += Int(srcBuf[i + 1]) * a
                            blue += Int(srcBuf[i + 2]) * a
                            alpha += a
                        }
                    }
                    let divisor = alpha != 0 ? alpha : 1
                    let area = max(1, (col.end - col.start) * spanY)
                    out[write] = UInt8(clamping: red / divisor)
                    out[write + 1] = UInt8(clamping: green / divisor)
                    out[write + 2] = UInt8(clamping: blue / divisor)
                    out[write + 3] = UInt8(clamping: alpha / area)
                    write += 4
                }
            }
        }

        return try RGBAPixelBuffer(width: width, height: height, data: out)
    }

    // MARK: - Target Dimension Calculations (R082, R083)

    /// Computes exact output dimensions when scaling an image to `targetWidth` pixels (`IMAGESCW`, `R083`).
    public static func targetDimensions(
        currentWidth: Int,
        currentHeight: Int,
        targetWidth: Int
    ) throws -> (width: Int, height: Int) {
        guard currentWidth >= 1,
              currentHeight >= 1,
              targetWidth >= 1,
              targetWidth <= RGBAPixelBuffer.maxDimension else {
            throw TreeSheetsError.invalidDimensions("Invalid image dimensions.")
        }
        if targetWidth == currentWidth {
            guard currentHeight <= RGBAPixelBuffer.maxDimension else {
                throw TreeSheetsError.invalidDimensions("Invalid image dimensions.")
            }
            return (width: currentWidth, height: currentHeight)
        }
        let factor = Double(targetWidth) / Double(currentWidth)
        let scaledH = (Double(currentHeight) * factor).rounded(.towardZero)
        guard scaledH.isFinite, scaledH <= Double(RGBAPixelBuffer.maxDimension) else {
            throw TreeSheetsError.invalidDimensions("Target image height exceeds maximum dimensions.")
        }
        let nextHeight = max(1, Int(max(0.0, scaledH)))
        _ = try RGBAPixelBuffer.checkedRGBAByteCount(width: targetWidth, height: nextHeight)
        return (width: targetWidth, height: nextHeight)
    }

    /// Computes output dimensions when scaling an image by `percent` (`IMAGESCP`).
    public static func targetDimensions(
        currentWidth: Int,
        currentHeight: Int,
        percent: Double
    ) throws -> (width: Int, height: Int) {
        guard currentWidth >= 1, currentHeight >= 1, percent.isFinite, percent > 0 else {
            throw TreeSheetsError.invalidDimensions("Invalid image scaling percentage.")
        }
        let factor = percent / 100.0
        let scaledW = (Double(currentWidth) * factor).rounded(.towardZero)
        let scaledH = (Double(currentHeight) * factor).rounded(.towardZero)
        guard scaledW.isFinite, scaledH.isFinite,
              scaledW <= Double(RGBAPixelBuffer.maxDimension),
              scaledH <= Double(RGBAPixelBuffer.maxDimension) else {
            throw TreeSheetsError.invalidDimensions("Scaled image dimensions exceed maximum supported size.")
        }
        let nextWidth = max(1, Int(max(0.0, scaledW)))
        let nextHeight = max(1, Int(max(0.0, scaledH)))
        _ = try RGBAPixelBuffer.checkedRGBAByteCount(width: nextWidth, height: nextHeight)
        return (width: nextWidth, height: nextHeight)
    }

    // MARK: - EXIF Orientation & ImageIO / CoreGraphics / Accelerate Codec (R072)

    /// Extracts EXIF orientation (`1...8`) directly from JPEG APP1 segments as a fallback for synthetic JPEGs.
    public static func jpegExifOrientation(_ data: Data) -> Int? {
        let bytes = [UInt8](data)
        guard bytes.count >= 4, bytes[0] == 0xff, bytes[1] == 0xd8 else { return nil }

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
            if marker == 0x00 || marker == 0x01 || (marker >= 0xd0 && marker <= 0xd8) {
                continue
            }
            guard let length = u16BE(i), length >= 2 else { break }
            let (nextPos, nextOverflow) = i.addingReportingOverflow(length)

            if marker == 0xe1 {
                let start = i + 2
                let end = nextOverflow ? bytes.count : min(bytes.count, nextPos)
                if end >= start, end - start >= 14, u32BE(start) == 0x45786966, u16BE(start + 4) == 0 {
                    let tiff = start + 6
                    if let order = u16BE(tiff), (order == 0x4949 || order == 0x4d4d) {
                        let le = (order == 0x4949)
                        if u16(tiff + 2, littleEndian: le) == 42,
                           let rawDirOffset = u32(tiff + 4, littleEndian: le),
                           let dirOffset = Int(exactly: rawDirOffset),
                           dirOffset >= 8 {
                            let (dir, dirOverflow) = tiff.addingReportingOverflow(dirOffset)
                            let (dirHdrEnd, hdrOverflow) = dir.addingReportingOverflow(2)
                            if !dirOverflow, !hdrOverflow, dirHdrEnd <= end,
                               let count = u16(dir, littleEndian: le) {
                                var entry = dirHdrEnd
                                var idx = 0
                                while idx < count {
                                    let (entryEnd, entryOverflow) = entry.addingReportingOverflow(12)
                                    guard !entryOverflow, entryEnd <= end else { break }
                                    if u16(entry, littleEndian: le) == 0x0112,
                                       u16(entry + 2, littleEndian: le) == 3,
                                       u32(entry + 4, littleEndian: le) == 1,
                                       let val = u16(entry + 8, littleEndian: le),
                                       (1...8).contains(val) {
                                        return val
                                    }
                                    idx += 1
                                    entry = entryEnd
                                }
                            }
                        }
                    }
                }
            }
            guard !nextOverflow, nextPos <= bytes.count else { break }
            i = nextPos
        }
        return nil
    }

    /// Decodes PNG/JPEG/bitmap `Data` into an EXIF-oriented straight-alpha `RGBAPixelBuffer`.
    public static func decodeRGBA(_ imageData: Data) throws -> RGBAPixelBuffer {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw TreeSheetsError.corruptedFile("Unable to decode image.")
        }

        var orientation = 1
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let num = props[kCGImagePropertyOrientation] as? Int,
           (1...8).contains(num) {
            orientation = num
        }
        if orientation == 1, let parsed = jpegExifOrientation(imageData) {
            orientation = parsed
        }

        let rawW = cgImage.width
        let rawH = cgImage.height
        guard rawW >= 1, rawH >= 1 else {
            throw TreeSheetsError.invalidDimensions("Decoded image has empty dimensions.")
        }

        let swapsAxes = (5...8).contains(orientation)
        let outW = swapsAxes ? rawH : rawW
        let outH = swapsAxes ? rawW : rawH
        let totalBytes = try RGBAPixelBuffer.checkedRGBAByteCount(width: outW, height: outH)

        let bytesPerRow = outW * 4
        var premultiplied = [UInt8](repeating: 0, count: totalBytes)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let drew = premultiplied.withUnsafeMutableBytes { rawPtr -> Bool in
            guard let baseAddress = rawPtr.baseAddress,
                  let ctx = CGContext(
                      data: baseAddress,
                      width: outW,
                      height: outH,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }

            let transform: CGAffineTransform
            switch orientation {
            case 2: // Flip horizontal
                transform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: CGFloat(outW), ty: 0)
            case 3: // Rotate 180
                transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: CGFloat(outW), ty: CGFloat(outH))
            case 4: // Flip vertical
                transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(outH))
            case 5: // Transpose
                transform = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: CGFloat(outW), ty: CGFloat(outH))
            case 6: // Rotate 90 CW
                transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: CGFloat(outH))
            case 7: // Transverse
                transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
            case 8: // Rotate 270 CW (90 CCW)
                transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(outW), ty: 0)
            default:
                transform = .identity
            }

            ctx.concatenate(transform)
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: rawW, height: rawH))
            return true
        }

        guard drew else {
            throw TreeSheetsError.corruptedFile("Failed to render image into RGBA context.")
        }

        var straight = [UInt8](repeating: 0, count: totalBytes)
        let vErr = premultiplied.withUnsafeMutableBytes { srcPtr -> vImage_Error in
            straight.withUnsafeMutableBytes { dstPtr -> vImage_Error in
                var srcV = vImage_Buffer(
                    data: srcPtr.baseAddress!,
                    height: vImagePixelCount(outH),
                    width: vImagePixelCount(outW),
                    rowBytes: bytesPerRow
                )
                var dstV = vImage_Buffer(
                    data: dstPtr.baseAddress!,
                    height: vImagePixelCount(outH),
                    width: vImagePixelCount(outW),
                    rowBytes: bytesPerRow
                )
                return vImageUnpremultiplyData_RGBA8888(&srcV, &dstV, vImage_Flags(kvImageNoFlags))
            }
        }

        guard vErr == kvImageNoError else {
            throw TreeSheetsError.corruptedFile("Accelerate vImage unpremultiply failed (\(vErr)).")
        }

        return try RGBAPixelBuffer(width: outW, height: outH, data: straight)
    }

    /// Encodes a straight-alpha `RGBAPixelBuffer` as PNG or JPEG (compositing transparency over white for JPEG).
    public static func encode(
        _ buffer: RGBAPixelBuffer,
        format: PictureFormat,
        jpegQuality: Double = 0.75
    ) throws -> Data {
        let width = buffer.width
        let height = buffer.height
        let totalBytes = try RGBAPixelBuffer.checkedRGBAByteCount(width: width, height: height)
        let bytesPerRow = width * 4
        var premultiplied = [UInt8](repeating: 0, count: totalBytes)

        switch format {
        case .png:
            var srcCopy = buffer.data
            let vErr = srcCopy.withUnsafeMutableBytes { srcPtr -> vImage_Error in
                premultiplied.withUnsafeMutableBytes { dstPtr -> vImage_Error in
                    var srcV = vImage_Buffer(
                        data: srcPtr.baseAddress!,
                        height: vImagePixelCount(height),
                        width: vImagePixelCount(width),
                        rowBytes: bytesPerRow
                    )
                    var dstV = vImage_Buffer(
                        data: dstPtr.baseAddress!,
                        height: vImagePixelCount(height),
                        width: vImagePixelCount(width),
                        rowBytes: bytesPerRow
                    )
                    return vImagePremultiplyData_RGBA8888(&srcV, &dstV, vImage_Flags(kvImageNoFlags))
                }
            }
            guard vErr == kvImageNoError else {
                throw TreeSheetsError.corruptedFile("Accelerate vImage premultiply failed (\(vErr)).")
            }

        case .jpeg:
            // Composite straight-alpha RGBA over opaque white background matching `io.ts` (`destination-over` white).
            let pixelCount = width * height
            buffer.data.withUnsafeBufferPointer { src in
                for p in 0..<pixelCount {
                    let i = p * 4
                    let a = Int(src[i + 3])
                    let invA = 255 - a
                    premultiplied[i] = UInt8((Int(src[i]) * a + 255 * invA + 127) / 255)
                    premultiplied[i + 1] = UInt8((Int(src[i + 1]) * a + 255 * invA + 127) / 255)
                    premultiplied[i + 2] = UInt8((Int(src[i + 2]) * a + 255 * invA + 127) / 255)
                    premultiplied[i + 3] = 255
                }
            }
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let alphaInfo: CGImageAlphaInfo = (format == .jpeg) ? .noneSkipLast : .premultipliedLast
        let bitmapInfo = CGBitmapInfo(rawValue: alphaInfo.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)

        let providerData = Data(premultiplied) as CFData
        guard let provider = CGDataProvider(data: providerData),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: bitmapInfo,
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            throw TreeSheetsError.corruptedFile("Failed to construct CGImage for encoding.")
        }

        let encoded = NSMutableData()
        let uti: CFString = (format == .png) ? ("public.png" as CFString) : ("public.jpeg" as CFString)
        guard let dest = CGImageDestinationCreateWithData(encoded, uti, 1, nil) else {
            throw TreeSheetsError.corruptedFile("Failed to create CGImageDestination.")
        }

        var props: [CFString: Any] = [:]
        if format == .jpeg {
            props[kCGImageDestinationLossyCompressionQuality] = max(0.0, min(1.0, jpegQuality))
        }
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw TreeSheetsError.corruptedFile("Failed to finalize encoded image.")
        }

        return encoded as Data
    }

    // MARK: - High-Level Picture Resampling & Format Conversion (R072, R082, R083)

    /// Resamples a `Picture` to an exact target pixel width (`IMAGESCW`).
    /// Skips re-encoding (preserving byte-for-byte JPEG/PNG data, `R082`) when `targetWidth` equals the current displayed pixel width and format is unchanged.
    public static func resamplePicture(
        _ picture: Picture,
        targetWidth: Int,
        outputFormat: PictureFormat? = nil,
        jpegQuality: Double = 0.75
    ) throws -> Picture {
        guard targetWidth >= 1 else {
            throw TreeSheetsError.invalidDimensions("Target width must be at least 1 pixel.")
        }
        let targetFormat = outputFormat ?? picture.format
        var (w, h) = TreeSheetsPictures.pixels(picture)
        var decodedCache: RGBAPixelBuffer?
        if w <= 0 || h <= 0 {
            let decoded = try decodeRGBA(picture.bytes)
            w = decoded.width
            h = decoded.height
            decodedCache = decoded
        }

        let (newW, newH) = try targetDimensions(currentWidth: w, currentHeight: h, targetWidth: targetWidth)
        if newW == w && newH == h && targetFormat == picture.format {
            return picture
        }

        let sourceRGBA = try decodedCache ?? decodeRGBA(picture.bytes)
        let resampled = try resampleRGBA(sourceRGBA, width: newW, height: newH)
        let encodedBytes = try encode(resampled, format: targetFormat, jpegQuality: jpegQuality)
        return Picture(
            format: targetFormat,
            scale: picture.scale,
            bytes: encodedBytes,
            levels: picture.levels
        )
    }

    /// Resamples a `Picture` by percentage (`IMAGESCP`).
    /// Skips re-encoding when the resulting pixel dimensions equal the current dimensions and format is unchanged.
    public static func resamplePicture(
        _ picture: Picture,
        percent: Double,
        outputFormat: PictureFormat? = nil,
        jpegQuality: Double = 0.75
    ) throws -> Picture {
        guard percent.isFinite, percent > 0 else {
            throw TreeSheetsError.invalidDimensions("Percentage must be positive.")
        }
        let targetFormat = outputFormat ?? picture.format
        var (w, h) = TreeSheetsPictures.pixels(picture)
        var decodedCache: RGBAPixelBuffer?
        if w <= 0 || h <= 0 {
            let decoded = try decodeRGBA(picture.bytes)
            w = decoded.width
            h = decoded.height
            decodedCache = decoded
        }

        let (newW, newH) = try targetDimensions(currentWidth: w, currentHeight: h, percent: percent)
        if newW == w && newH == h && targetFormat == picture.format {
            return picture
        }

        let sourceRGBA = try decodedCache ?? decodeRGBA(picture.bytes)
        let resampled = try resampleRGBA(sourceRGBA, width: newW, height: newH)
        let encodedBytes = try encode(resampled, format: targetFormat, jpegQuality: jpegQuality)
        return Picture(
            format: targetFormat,
            scale: picture.scale,
            bytes: encodedBytes,
            levels: picture.levels
        )
    }

    /// Converts a `Picture` between PNG and JPEG without changing its displayed dimensions.
    public static func convertPicture(
        _ picture: Picture,
        to format: PictureFormat,
        jpegQuality: Double = 0.75
    ) throws -> Picture {
        if picture.format == format {
            return picture
        }
        let sourceRGBA = try decodeRGBA(picture.bytes)
        let encodedBytes = try encode(sourceRGBA, format: format, jpegQuality: jpegQuality)
        return Picture(
            format: format,
            scale: picture.scale,
            bytes: encodedBytes,
            levels: picture.levels
        )
    }
}
