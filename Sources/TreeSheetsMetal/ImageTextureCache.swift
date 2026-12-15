import Foundation
import CoreGraphics
import ImageIO
import Metal
import TreeSheetsCore

/// Content-hash (`TreeSheetsPictures.pictureName`) keyed `MTLTexture` & `CGImage` cache with EXIF orientation (`R072`),
/// hardware trilinear mipmaps, and thread-safe O(1) LRU eviction bounded by both texture count and VRAM byte budget.
public final class TreeSheetsImageTextureCache {
    public static let defaultMaxCachedTextures: Int = 256
    public static let defaultMaxMemoryBytes: Int = 256 * 1024 * 1024 // 256 MiB unified VRAM cap
    private static let maxTextureDimension: Int = 8192

    private final class LRUNode {
        let key: String
        let texture: MTLTexture
        let byteSize: Int
        weak var prev: LRUNode?
        var next: LRUNode?

        init(key: String, texture: MTLTexture, byteSize: Int) {
            self.key = key
            self.texture = texture
            self.byteSize = byteSize
        }
    }

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    public let maxCachedTextures: Int
    public let maxMemoryBytes: Int

    private let lock = NSLock()
    private var nodesByKey: [String: LRUNode] = [:]
    /// Most-recently-used node (`head`) to least-recently-used node (`tail`).
    private var head: LRUNode? = nil
    private var tail: LRUNode? = nil
    private var totalBytes: Int = 0
    private var totalEvictions: Int = 0
    private let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    public init(
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        maxCachedTextures: Int = TreeSheetsImageTextureCache.defaultMaxCachedTextures,
        maxMemoryBytes: Int = TreeSheetsImageTextureCache.defaultMaxMemoryBytes
    ) {
        self.device = device
        self.commandQueue = commandQueue
        self.maxCachedTextures = max(1, maxCachedTextures)
        self.maxMemoryBytes = max(1, maxMemoryBytes)
    }

    public var cachedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return nodesByKey.count
    }

    public var cachedByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalBytes
    }

    public var evictionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalEvictions
    }

    public func contains(key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return nodesByKey[key] != nil
    }

    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        nodesByKey.removeAll()
        head = nil
        tail = nil
        totalBytes = 0
    }

    /// Removes a single texture by its `TreeSheetsPictures.pictureName` key.
    @discardableResult
    public func removeTexture(forKey key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let node = nodesByKey.removeValue(forKey: key) else { return false }
        unlinkLocked(node)
        totalBytes = max(0, totalBytes - node.byteSize)
        return true
    }

    /// Evicts all cached textures whose keys are NOT in `activeKeys` (e.g. after closing a document
    /// or compacting removed images, matching `upstream/src/system.h:925-938` `PurgeUnusedImages`).
    @discardableResult
    public func prune(retaining activeKeys: Set<String>) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let staleKeys = nodesByKey.keys.filter { !activeKeys.contains($0) }
        for key in staleKeys {
            if let node = nodesByKey.removeValue(forKey: key) {
                unlinkLocked(node)
                totalBytes = max(0, totalBytes - node.byteSize)
                totalEvictions += 1
            }
        }
        return staleKeys.count
    }

    /// Evicts least-recently-used textures until `cachedByteCount <= maxBytes`.
    @discardableResult
    public func trim(toByteLimit maxBytes: Int) -> Int {
        let clampedLimit = max(0, maxBytes)
        lock.lock()
        defer { lock.unlock() }
        var evicted = 0
        while totalBytes > clampedLimit, let victim = tail {
            evictNodeLocked(victim)
            evicted += 1
        }
        return evicted
    }

    /// Estimates GPU memory footprint of `texture` including all mipmap levels.
    public static func estimatedByteCount(for texture: MTLTexture) -> Int {
        let allocated = texture.allocatedSize
        if allocated > 0 {
            return allocated
        }
        var total = 0
        var w = max(1, texture.width)
        var h = max(1, texture.height)
        for _ in 0..<max(1, texture.mipmapLevelCount) {
            total += w * h * 4
            w = max(1, w >> 1)
            h = max(1, h >> 1)
        }
        return max(4, total)
    }

    private func insertAtHeadLocked(_ node: LRUNode) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil {
            tail = node
        }
    }

    private func unlinkLocked(_ node: LRUNode) {
        let prevNode = node.prev
        let nextNode = node.next
        if let prevNode {
            prevNode.next = nextNode
        } else if head === node {
            head = nextNode
        }
        if let nextNode {
            nextNode.prev = prevNode
        } else if tail === node {
            tail = prevNode
        }
        node.prev = nil
        node.next = nil
    }

    private func moveToHeadLocked(_ node: LRUNode) {
        guard head !== node else { return }
        unlinkLocked(node)
        insertAtHeadLocked(node)
    }

    private func evictNodeLocked(_ node: LRUNode) {
        nodesByKey.removeValue(forKey: node.key)
        unlinkLocked(node)
        totalBytes = max(0, totalBytes - node.byteSize)
        totalEvictions += 1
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

    /// Returns a mipmapped premultiplied `bgra8Unorm` `MTLTexture` for `picture`, generating hardware mipmaps on cache miss
    /// and promoting hits in the LRU cache.
    public func texture(for picture: Picture) -> MTLTexture? {
        let key = TreeSheetsPictures.pictureName(picture)

        lock.lock()
        if let existing = nodesByKey[key] {
            moveToHeadLocked(existing)
            let tex = existing.texture
            lock.unlock()
            return tex
        }
        lock.unlock()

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

        let newBytes = Self.estimatedByteCount(for: texture)

        lock.lock()
        defer { lock.unlock() }
        if let raceExisting = nodesByKey[key] {
            moveToHeadLocked(raceExisting)
            return raceExisting.texture
        }
        while !nodesByKey.isEmpty,
              (nodesByKey.count >= maxCachedTextures || (totalBytes + newBytes > maxMemoryBytes)),
              let victim = tail {
            evictNodeLocked(victim)
        }
        let node = LRUNode(key: key, texture: texture, byteSize: newBytes)
        nodesByKey[key] = node
        insertAtHeadLocked(node)
        totalBytes += newBytes
        return texture
    }
}
