import XCTest
import CoreGraphics
import CoreVideo
@testable import KoalaMacKit

final class DirtyTileHashDetectorTests: XCTestCase {

    private func makeBGRABuffer(width: Int, height: Int, bytesPerRow: Int? = nil, fillByte: UInt8 = 0x24) -> (Data, Int) {
        let stride = bytesPerRow ?? ((width * 4 + 63) & ~63)
        var data = Data(count: stride * height)
        data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            memset(ptr, Int32(fillByte), stride * height)
        }
        return (data, stride)
    }

    private func setPixel(in data: inout Data, bytesPerRow: Int, x: Int, y: Int, b: UInt8, g: UInt8, r: UInt8, a: UInt8 = 0xFF) {
        let offset = y * bytesPerRow + x * 4
        data[offset] = b
        data[offset + 1] = g
        data[offset + 2] = r
        data[offset + 3] = a
    }

    private func makeCVPixelBuffer(width: Int, height: Int, fillByte: UInt8 = 0x33) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
            memset(base, Int32(fillByte), bytesPerRow * height)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    func testSinglePixelChangeBetweenOld32x32SamplePointsIsDetected() {
        // Matches real-device resolution where old 32x32 grid used stepX=32 (starts x=16) and stepY=66 (starts y=33).
        let width = 1052
        let height = 2124
        var (frame, stride) = makeBGRABuffer(width: width, height: height, fillByte: 0x10)
        var detector = DirtyTileHashDetector(tileSize: 64)

        // Frame 1: builds baseline table.
        let initial = frame.withUnsafeBytes { raw in
            detector.detectChanges(
                baseAddress: raw.baseAddress!,
                width: width,
                height: height,
                bytesPerRow: stride,
                dirtyPixelRects: nil
            )
        }
        XCTAssertTrue(initial)

        // Modify 1 pixel inside menu bar clock area (x=992, y=18) — completely missed by old 32x32 grid.
        setPixel(in: &frame, bytesPerRow: stride, x: 992, y: 18, b: 0xFF, g: 0xFF, r: 0xFF)
        let clockDirty = [CGRect(x: 960, y: 0, width: 92, height: 48)]
        let clockChanged = frame.withUnsafeBytes { raw in
            detector.detectChanges(
                baseAddress: raw.baseAddress!,
                width: width,
                height: height,
                bytesPerRow: stride,
                dirtyPixelRects: clockDirty
            )
        }
        XCTAssertTrue(clockChanged)
        XCTAssertLessThanOrEqual(detector.lastRecomputedTileCount, 2)

        // Also verify 1-pixel change between sample points with missing dirtyRects (full-frame fallback).
        setPixel(in: &frame, bytesPerRow: stride, x: 32, y: 65, b: 0x11, g: 0x10, r: 0x10)
        let fullFallbackChanged = frame.withUnsafeBytes { raw in
            detector.detectChanges(
                baseAddress: raw.baseAddress!,
                width: width,
                height: height,
                bytesPerRow: stride,
                dirtyPixelRects: nil
            )
        }
        XCTAssertTrue(fullFallbackChanged)
    }

    func testIdenticalFramesReportUnchanged() {
        let width = 1052
        let height = 2136
        let (frame, stride) = makeBGRABuffer(width: width, height: height, fillByte: 0x42)
        var detector = DirtyTileHashDetector(tileSize: 64)

        let first = frame.withUnsafeBytes { raw in
            detector.detectChanges(
                baseAddress: raw.baseAddress!,
                width: width,
                height: height,
                bytesPerRow: stride,
                dirtyPixelRects: nil
            )
        }
        XCTAssertTrue(first)

        // Identical content with full-frame scan -> unchanged.
        let secondFull = frame.withUnsafeBytes { raw in
            detector.detectChanges(
                baseAddress: raw.baseAddress!,
                width: width,
                height: height,
                bytesPerRow: stride,
                dirtyPixelRects: nil
            )
        }
        XCTAssertFalse(secondFull)

        // Identical content with dirty rect -> unchanged.
        let secondDirty = frame.withUnsafeBytes { raw in
            detector.detectChanges(
                baseAddress: raw.baseAddress!,
                width: width,
                height: height,
                bytesPerRow: stride,
                dirtyPixelRects: [CGRect(x: 900, y: 0, width: 120, height: 50)]
            )
        }
        XCTAssertFalse(secondDirty)

        // Empty dirty rects -> unchanged and 0 tiles hashed.
        let secondEmpty = frame.withUnsafeBytes { raw in
            detector.detectChanges(
                baseAddress: raw.baseAddress!,
                width: width,
                height: height,
                bytesPerRow: stride,
                dirtyPixelRects: []
            )
        }
        XCTAssertFalse(secondEmpty)
        XCTAssertEqual(detector.lastRecomputedTileCount, 0)
    }

    func testChangesOutsideDirtyRectsAreIgnoredByDesign() {
        let width = 1052
        let height = 2136
        var (frame, stride) = makeBGRABuffer(width: width, height: height, fillByte: 0x20)
        var detector = DirtyTileHashDetector(tileSize: 64)

        _ = frame.withUnsafeBytes { raw in
            detector.detectChanges(
                baseAddress: raw.baseAddress!,
                width: width,
                height: height,
                bytesPerRow: stride,
                dirtyPixelRects: nil
            )
        }

        // Mutate a pixel at bottom-right (900, 1800) while dirty rect only covers top-left tile (10, 10, 40, 40).
        setPixel(in: &frame, bytesPerRow: stride, x: 900, y: 1800, b: 0xEE, g: 0xCC, r: 0xAA)
        let ignored = frame.withUnsafeBytes { raw in
            detector.detectChanges(
                baseAddress: raw.baseAddress!,
                width: width,
                height: height,
                bytesPerRow: stride,
                dirtyPixelRects: [CGRect(x: 10, y: 10, width: 40, height: 40)]
            )
        }
        XCTAssertFalse(ignored)
        XCTAssertEqual(detector.lastRecomputedTileCount, 1)

        // Once the dirty rect includes (900, 1800), the mutation is immediately detected.
        let detected = frame.withUnsafeBytes { raw in
            detector.detectChanges(
                baseAddress: raw.baseAddress!,
                width: width,
                height: height,
                bytesPerRow: stride,
                dirtyPixelRects: [CGRect(x: 890, y: 1790, width: 40, height: 40)]
            )
        }
        XCTAssertTrue(detected)
        XCTAssertGreaterThanOrEqual(detector.lastRecomputedTileCount, 1)
    }

    func testDimensionChangeRebuildsTileTable() {
        var detector = DirtyTileHashDetector(tileSize: 64)

        let (portrait, portraitStride) = makeBGRABuffer(width: 1052, height: 2136, fillByte: 0x55)
        let first = portrait.withUnsafeBytes { raw in
            detector.detectChanges(
                baseAddress: raw.baseAddress!,
                width: 1052,
                height: 2136,
                bytesPerRow: portraitStride,
                dirtyPixelRects: nil
            )
        }
        XCTAssertTrue(first)
        XCTAssertEqual(detector.cachedWidth, 1052)
        XCTAssertEqual(detector.cachedHeight, 2136)
        XCTAssertEqual(detector.tilesX, 17)
        XCTAssertEqual(detector.tilesY, 34)

        // Switch to landscape dimensions (1988x1052) even with a small dirty rect -> must rebuild full table.
        let (landscape, landscapeStride) = makeBGRABuffer(width: 1988, height: 1052, fillByte: 0x55)
        let rotated = landscape.withUnsafeBytes { raw in
            detector.detectChanges(
                baseAddress: raw.baseAddress!,
                width: 1988,
                height: 1052,
                bytesPerRow: landscapeStride,
                dirtyPixelRects: [CGRect(x: 0, y: 0, width: 40, height: 40)]
            )
        }
        XCTAssertTrue(rotated)
        XCTAssertEqual(detector.cachedWidth, 1988)
        XCTAssertEqual(detector.cachedHeight, 1052)
        XCTAssertEqual(detector.tilesX, 32)
        XCTAssertEqual(detector.tilesY, 17)
        XCTAssertEqual(detector.lastRecomputedTileCount, 32 * 17)

        // Subsequent identical landscape frame -> unchanged.
        let unchanged = landscape.withUnsafeBytes { raw in
            detector.detectChanges(
                baseAddress: raw.baseAddress!,
                width: 1988,
                height: 1052,
                bytesPerRow: landscapeStride,
                dirtyPixelRects: [CGRect(x: 0, y: 0, width: 40, height: 40)]
            )
        }
        XCTAssertFalse(unchanged)
    }

    func testDirtyRectCoordinateMapperHandlesPixelsPointsAndFallbacks() {
        // Missing attachment -> nil (full frame)
        XCTAssertNil(
            DirtyRectCoordinateMapper.mapToPixelRects(
                rawDirtyRects: nil,
                contentRect: nil,
                contentScale: 2.0,
                scaleFactor: 2.0,
                pixelWidth: 1052,
                pixelHeight: 2136
            )
        )

        // Empty array -> []
        XCTAssertEqual(
            DirtyRectCoordinateMapper.mapToPixelRects(
                rawDirtyRects: [],
                contentRect: CGRect(x: 0, y: 0, width: 526, height: 1068),
                contentScale: 2.0,
                scaleFactor: 2.0,
                pixelWidth: 1052,
                pixelHeight: 2136
            ),
            []
        )

        // Pixel-space clock rect (950, 0, 102, 48) with 2x scale -> preserves (950, 0, 102, 48) (2x scaled is outside bounds)
        let pixelMapped = DirtyRectCoordinateMapper.mapToPixelRects(
            rawDirtyRects: [CGRect(x: 950, y: 0, width: 102, height: 48)],
            contentRect: CGRect(x: 0, y: 0, width: 526, height: 1068),
            contentScale: 2.0,
            scaleFactor: 2.0,
            pixelWidth: 1052,
            pixelHeight: 2136
        )
        XCTAssertEqual(pixelMapped, [CGRect(x: 950, y: 0, width: 102, height: 48)])

        // Point-space clock rect (475, 0, 51, 24) with 2x scale -> union includes (950, 0, 102, 48)
        let pointMapped = DirtyRectCoordinateMapper.mapToPixelRects(
            rawDirtyRects: [CGRect(x: 475, y: 0, width: 51, height: 24)],
            contentRect: CGRect(x: 0, y: 0, width: 526, height: 1068),
            contentScale: 2.0,
            scaleFactor: 2.0,
            pixelWidth: 1052,
            pixelHeight: 2136
        )
        XCTAssertTrue(pointMapped?.contains(CGRect(x: 950, y: 0, width: 102, height: 48)) ?? false)

        // Completely out-of-bounds raw rect -> conservatively falls back to nil (full frame)
        XCTAssertNil(
            DirtyRectCoordinateMapper.mapToPixelRects(
                rawDirtyRects: [CGRect(x: 5000, y: 5000, width: 40, height: 40)],
                contentRect: nil,
                contentScale: 1.0,
                scaleFactor: 2.0,
                pixelWidth: 1052,
                pixelHeight: 2136
            )
        )

        // Parse both NSValue and CFDictionary representations
        let rectA = CGRect(x: 10, y: 20, width: 30, height: 40)
        let rectB = CGRect(x: 50, y: 60, width: 70, height: 80)
        let mixedArray: NSArray = [NSValue(rect: rectA), rectB.dictionaryRepresentation]
        XCTAssertEqual(DirtyRectCoordinateMapper.parseDirtyRects(from: mixedArray), [rectA, rectB])
        XCTAssertNil(DirtyRectCoordinateMapper.parseDirtyRects(from: ["unexpected-element"] as NSArray))
    }

    func testDirtyRectCoordinateMapperCoversIntegerAndFractionalScalesForSmallChanges() {
        let raw = CGRect(x: 100, y: 50, width: 20, height: 12)
        let cases: [(scale: CGFloat, expectedCenter: CGPoint)] = [
            (1.0, CGPoint(x: 110, y: 56)),
            (1.5, CGPoint(x: 165, y: 84)),
            (0.75, CGPoint(x: 82.5, y: 42)),
            (2.0, CGPoint(x: 220, y: 112))
        ]
        for testCase in cases {
            let mapped = DirtyRectCoordinateMapper.mapToPixelRects(
                rawDirtyRects: [raw],
                contentRect: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                contentScale: testCase.scale,
                scaleFactor: testCase.scale,
                pixelWidth: 2880,
                pixelHeight: 1620
            )
            XCTAssertTrue(
                mapped?.contains { $0.contains(testCase.expectedCenter) } ?? false,
                "比例 \(testCase.scale) 漏掉小区域中心 \(testCase.expectedCenter)"
            )
        }

        let singlePixel = DirtyRectCoordinateMapper.mapToPixelRects(
            rawDirtyRects: [CGRect(x: 40, y: 20, width: 1, height: 1)],
            contentRect: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            contentScale: 1.5,
            scaleFactor: 1.5,
            pixelWidth: 2880,
            pixelHeight: 1620
        )
        XCTAssertTrue(singlePixel?.contains { $0.contains(CGPoint(x: 60.5, y: 30.5)) } ?? false)
        XCTAssertNil(DirtyRectCoordinateMapper.mapToPixelRects(
            rawDirtyRects: [CGRect(x: 9000, y: 9000, width: 1, height: 1)],
            contentRect: nil,
            contentScale: 1.5,
            scaleFactor: 1.5,
            pixelWidth: 2880,
            pixelHeight: 1620
        ))
    }

    func testCVPixelBuffer1368x2780PerformanceBenchmark() throws {
        let width = 1368
        let height = 2780
        let pixelBuffer = try makeCVPixelBuffer(width: width, height: height, fillByte: 0x3A)
        var detector = DirtyTileHashDetector(tileSize: 64)

        // Warm-up & build baseline
        XCTAssertTrue(detector.detectChanges(in: pixelBuffer, dirtyPixelRects: nil))
        XCTAssertEqual(detector.tilesX, 22)
        XCTAssertEqual(detector.tilesY, 44)
        XCTAssertFalse(detector.detectChanges(in: pixelBuffer, dirtyPixelRects: nil))

        // 1. Measure full-frame recompute (all 968 tiles = 1368x2780 BGRA)
        let fullIterations = 30
        var fullTimingsMs: [Double] = []
        fullTimingsMs.reserveCapacity(fullIterations)
        for _ in 0..<fullIterations {
            let start = DispatchTime.now().uptimeNanoseconds
            let changed = detector.detectChanges(in: pixelBuffer, dirtyPixelRects: nil)
            let end = DispatchTime.now().uptimeNanoseconds
            XCTAssertFalse(changed)
            fullTimingsMs.append(Double(end - start) / 1_000_000.0)
        }
        fullTimingsMs.sort()
        let fullMedianMs = fullTimingsMs[fullIterations / 2]
        let fullP95Ms = fullTimingsMs[min(fullIterations - 1, Int(Double(fullIterations) * 0.95))]
        let fullMeanMs = fullTimingsMs.reduce(0, +) / Double(fullIterations)

        // 2. Measure single 40x40 pixel dirty rect (single tile & 4-tile boundary straddle)
        let singleTileRect = [CGRect(x: 960, y: 4, width: 40, height: 40)]
        let straddleRect = [CGRect(x: 620, y: 620, width: 40, height: 40)]
        let smallIterations = 500

        var singleTileUs: [Double] = []
        singleTileUs.reserveCapacity(smallIterations)
        for _ in 0..<smallIterations {
            let start = DispatchTime.now().uptimeNanoseconds
            let changed = detector.detectChanges(in: pixelBuffer, dirtyPixelRects: singleTileRect)
            let end = DispatchTime.now().uptimeNanoseconds
            XCTAssertFalse(changed)
            singleTileUs.append(Double(end - start) / 1_000.0)
        }
        singleTileUs.sort()
        let singleTileMedianUs = singleTileUs[smallIterations / 2]
        let singleTileP95Us = singleTileUs[min(smallIterations - 1, Int(Double(smallIterations) * 0.95))]

        var straddleUs: [Double] = []
        straddleUs.reserveCapacity(smallIterations)
        for _ in 0..<smallIterations {
            let start = DispatchTime.now().uptimeNanoseconds
            let changed = detector.detectChanges(in: pixelBuffer, dirtyPixelRects: straddleRect)
            let end = DispatchTime.now().uptimeNanoseconds
            XCTAssertFalse(changed)
            straddleUs.append(Double(end - start) / 1_000.0)
        }
        straddleUs.sort()
        let straddleMedianUs = straddleUs[smallIterations / 2]
        let straddleP95Us = straddleUs[min(smallIterations - 1, Int(Double(smallIterations) * 0.95))]

        let buildMode: String
        #if DEBUG
        buildMode = "Debug"
        #else
        buildMode = "Release"
        #endif
        print(
            String(
                format: "[BENCHMARK][%@] 1368x2780 full-frame (%d tiles): median=%.3f ms mean=%.3f ms p95=%.3f ms | 40x40 single-tile: median=%.2f us p95=%.2f us | 40x40 4-tile-straddle: median=%.2f us p95=%.2f us",
                buildMode,
                detector.tilesX * detector.tilesY,
                fullMedianMs,
                fullMeanMs,
                fullP95Ms,
                singleTileMedianUs,
                singleTileP95Us,
                straddleMedianUs,
                straddleP95Us
            )
        )

        #if !DEBUG
        XCTAssertLessThan(fullMedianMs, 3.0, "Release full-frame 1368x2780 tile hash should complete under 3 ms")
        #endif
    }
}
