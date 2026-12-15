import CoreGraphics
import Metal
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

/// Wave 20 Metal GPU `TreeSheetsImageTextureCache` LRU & VRAM byte-budget eviction hygiene tests.
final class Wave20ImageTextureCacheTests: XCTestCase {

    private func makeSolidPicture(width: Int, height: Int, seed: UInt8) throws -> TreeSheetsCore.Picture {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = seed
            pixels[i + 1] = seed &+ 37
            pixels[i + 2] = seed &+ 91
            pixels[i + 3] = 255
        }
        let png = try TreeSheetsImageResampler.encode(
            try RGBAPixelBuffer(width: width, height: height, data: pixels),
            format: .png
        )
        return TreeSheetsCore.Picture(format: .png, scale: 1.0, bytes: png)
    }

    func testLRUEvictionPromotesRecentHitsInsteadOfFIFO() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            throw XCTSkip("Metal device unavailable")
        }

        let cache = TreeSheetsImageTextureCache(
            device: device,
            commandQueue: queue,
            maxCachedTextures: 3,
            maxMemoryBytes: 64 * 1024 * 1024
        )

        let p1 = try makeSolidPicture(width: 16, height: 16, seed: 1)
        let p2 = try makeSolidPicture(width: 16, height: 16, seed: 2)
        let p3 = try makeSolidPicture(width: 16, height: 16, seed: 3)
        let p4 = try makeSolidPicture(width: 16, height: 16, seed: 4)

        let k1 = TreeSheetsPictures.pictureName(p1)
        let k2 = TreeSheetsPictures.pictureName(p2)
        let k3 = TreeSheetsPictures.pictureName(p3)
        let k4 = TreeSheetsPictures.pictureName(p4)

        let t1 = try XCTUnwrap(cache.texture(for: p1))
        XCTAssertNotNil(cache.texture(for: p2))
        XCTAssertNotNil(cache.texture(for: p3))
        XCTAssertEqual(cache.cachedCount, 3)

        // Touch p1 -> promotes p1 to MRU so p2 is now the true LRU victim!
        let t1Hit = try XCTUnwrap(cache.texture(for: p1))
        XCTAssertTrue(t1 === t1Hit, "Cache hit must return same MTLTexture instance")

        // Insert p4 -> must evict p2 (LRU), keeping p1, p3, p4!
        XCTAssertNotNil(cache.texture(for: p4))
        XCTAssertEqual(cache.cachedCount, 3)
        XCTAssertEqual(cache.evictionCount, 1)
        XCTAssertTrue(cache.contains(key: k1), "Recently hit texture p1 must NOT be evicted (true LRU, not FIFO)")
        XCTAssertFalse(cache.contains(key: k2), "Least-recently-used texture p2 must be evicted")
        XCTAssertTrue(cache.contains(key: k3))
        XCTAssertTrue(cache.contains(key: k4))
    }

    func testByteBudgetEvictsBeforeCountCapWhenResizingLargePhotosRepeatedly() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            throw XCTSkip("Metal device unavailable")
        }

        // Probe exact GPU footprint of one 128x128 mipmapped texture
        let probeCache = TreeSheetsImageTextureCache(device: device, commandQueue: queue)
        let sample = try makeSolidPicture(width: 128, height: 128, seed: 10)
        let sampleTex = try XCTUnwrap(probeCache.texture(for: sample))
        let oneTexBytes = TreeSheetsImageTextureCache.estimatedByteCount(for: sampleTex)
        XCTAssertGreaterThan(oneTexBytes, 0)

        // Set byte budget to fit at most 2 textures, while count cap is generous (256)
        let budget = oneTexBytes * 2 + (oneTexBytes / 2)
        let cache = TreeSheetsImageTextureCache(
            device: device,
            commandQueue: queue,
            maxCachedTextures: 256,
            maxMemoryBytes: budget
        )

        // Repeatedly upload 8 distinct 128x128 photos (simulating repeated resamples/resizes)
        for idx: UInt8 in 0..<8 {
            let pic = try makeSolidPicture(width: 128, height: 128, seed: 20 &+ idx)
            XCTAssertNotNil(cache.texture(for: pic))
            XCTAssertLessThanOrEqual(
                cache.cachedByteCount,
                budget,
                "VRAM byte footprint must never exceed configured maxMemoryBytes budget"
            )
            XCTAssertLessThanOrEqual(cache.cachedCount, 2)
        }
        XCTAssertGreaterThanOrEqual(cache.evictionCount, 6)
    }

    func testPruneRetainingAndTrimReleaseClosedDocumentTexturesCleanly() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }

        let renderer = try TreeSheetsMetalRenderer(device: device)
        let pKeep = try makeSolidPicture(width: 32, height: 32, seed: 101)
        let pDropA = try makeSolidPicture(width: 32, height: 32, seed: 102)
        let pDropB = try makeSolidPicture(width: 32, height: 32, seed: 103)

        XCTAssertNotNil(renderer.imageCache.texture(for: pKeep))
        XCTAssertNotNil(renderer.imageCache.texture(for: pDropA))
        XCTAssertNotNil(renderer.imageCache.texture(for: pDropB))
        XCTAssertEqual(renderer.imageCache.cachedCount, 3)

        let pruned = renderer.pruneImageCache(retaining: [pKeep])
        XCTAssertEqual(pruned, 2)
        XCTAssertEqual(renderer.imageCache.cachedCount, 1)
        XCTAssertTrue(renderer.imageCache.contains(key: TreeSheetsPictures.pictureName(pKeep)))
        XCTAssertFalse(renderer.imageCache.contains(key: TreeSheetsPictures.pictureName(pDropA)))
        XCTAssertFalse(renderer.imageCache.contains(key: TreeSheetsPictures.pictureName(pDropB)))

        // `trim(toByteLimit: 0)` drains remaining textures cleanly
        let trimmed = renderer.imageCache.trim(toByteLimit: 0)
        XCTAssertEqual(trimmed, 1)
        XCTAssertEqual(renderer.imageCache.cachedCount, 0)
        XCTAssertEqual(renderer.imageCache.cachedByteCount, 0)
    }
}
