import Foundation
import CoreGraphics
import ImageIO
import Metal
import TreeSheetsCore

/// Content-hash (`TreeSheetsPictures.pictureName`) keyed `MTLTexture` & `CGImage` cache with EXIF orientation (`R072`) and hardware trilinear mipmaps.
public final class TreeSheetsImageTextureCache {
    private static let maxCachedTextures: Int = 256
    private static let maxTextureDimension: Int = 8192

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var textures: [String: MTLTexture] = [:]
    private var insertionOrder: [String] = []
    private let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    public init(device: MTLDevice, commandQueue: MTLCommandQueue) {
        self.device = device
        self.commandQueue = commandQueue
    }

    public func removeAll() {
        textures.removeAll()
        insertionOrder.removeAll()
    }

    /// Decodes `Picture.bytes` into an upright EXIF-oriented `CGImage` (`R072`), shared by Metal texture upload and `VectorPDFRenderer`.
    public static func decodeOrientedCGImage(from picture: Picture) -> CGImage? {
        guard !picture.bytes.isEmpty,
              let source = CGImageSourceCreateWithData(picture.bytes as CFData, nil),
              CGImageSourceGetCount(source) > 0 else {
            return nil
        }

        let (parsedW, parsedH) = TreeSheetsPictures.pixels(picture)
        var rawMaxDim = max(parsedW, parsedH)
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            let pw = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let ph = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            rawMaxDim = max(rawMaxDim, max(pw, ph))
        }
        let maxPixelSize = min(Self.maxTextureDimension, max(1, rawMaxDim > 0 ? rawMaxDim : 4096))

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        if let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            return oriented
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Returns a mipmapped premultiplied `bgra8Unorm` `MTLTexture` for `picture`, generating hardware mipmaps on cache miss.
    public func texture(for picture: Picture) -> MTLTexture? {
        let key = TreeSheetsPictures.pictureName(picture)
        if let cached = textures[key] {
            return cached
        }

        guard let cgImage = Self.decodeOrientedCGImage(from: picture) else {
            return nil
        }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else {
            return nil
        }

        let stride = width * 4
        var pixelBytes = Array<UInt8>(repeating: 0, count: stride * height)
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let drawn: Bool = pixelBytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: stride,
                      space: srgbColorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        let useMipmaps = (width > 1 || height > 1)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: useMipmaps
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else {
            return nil
        }
        texture.label = "TreeSheets.Photo.\(key)"
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: pixelBytes,
            bytesPerRow: stride
        )

        if texture.mipmapLevelCount > 1,
           let cmdBuf = commandQueue.makeCommandBuffer(),
           let blit = cmdBuf.makeBlitCommandEncoder() {
            blit.label = "TreeSheets.PhotoMipmaps.\(key)"
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            cmdBuf.commit()
        }

        if insertionOrder.count >= Self.maxCachedTextures, let oldest = insertionOrder.first {
            insertionOrder.removeFirst()
            textures.removeValue(forKey: oldest)
        }
        textures[key] = texture
        insertionOrder.append(key)
        return texture
    }
}
