import Foundation
import CoreGraphics
import CoreVideo

/// Converts ScreenCaptureKit `SCStreamFrameInfo` dirty rectangles into `CVPixelBuffer` pixel coordinates.
///
/// According to `SCStream.h`, `SCStreamFrameInfoDirtyRects` elements are specified in pixels, while
/// `contentRect` is in surface points and `contentScale` / `scaleFactor` describe surface and display scaling.
/// Across macOS versions, callers have also observed dirty rects arriving in logical display points; when the
/// scale factor is ambiguous, we conservatively take the union of candidate pixel rects so small updates
/// (menu bar clock, single typed character, blinking cursor) are never missed.
public enum DirtyRectCoordinateMapper {
    /// Parses `SCStreamFrameInfo.dirtyRects` elements (`NSValue` or `CFDictionary` `CGRect` representations).
    /// Returns `nil` if any element cannot be decoded so the caller safely falls back to full-frame hashing.
    public static func parseDirtyRects(from rawArray: NSArray) -> [CGRect]? {
        var rects: [CGRect] = []
        rects.reserveCapacity(rawArray.count)
        for element in rawArray {
            if let rect = decodeRect(from: element) {
                rects.append(rect)
            } else {
                return nil
            }
        }
        return rects
    }

    public static func decodeRect(from rawValue: Any?) -> CGRect? {
        guard let rawValue = rawValue else { return nil }
        if let value = rawValue as? NSValue {
            return value.rectValue
        }
        if CFGetTypeID(rawValue as CFTypeRef) == CFDictionaryGetTypeID(),
           let rect = CGRect(dictionaryRepresentation: rawValue as! CFDictionary) {
            return rect
        }
        return nil
    }

    /// Maps ScreenCaptureKit dirty rects into pixel-space rects clamped to `[0, pixelWidth] x [0, pixelHeight]`.
    /// - Returns:
    ///   - `nil` when `rawDirtyRects` is `nil` (missing attachment) or when non-empty raw rects map completely
    ///     outside the frame bounds (unexpected coordinate origin), signalling a safe full-frame recompute.
    ///   - `[]` when `rawDirtyRects` is explicitly empty (nothing changed).
    ///   - Non-empty pixel-space rects otherwise.
    public static func mapToPixelRects(
        rawDirtyRects: [CGRect]?,
        contentRect: CGRect?,
        contentScale: CGFloat?,
        scaleFactor: CGFloat?,
        pixelWidth: Int,
        pixelHeight: Int
    ) -> [CGRect]? {
        guard let rawDirtyRects = rawDirtyRects else { return nil }
        if rawDirtyRects.isEmpty { return [] }
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }

        let frameBounds = CGRect(x: 0, y: 0, width: CGFloat(pixelWidth), height: CGFloat(pixelHeight))
        let effectiveContentScale = (contentScale ?? 1.0) > 0.01 ? (contentScale ?? 1.0) : 1.0
        let effectiveScaleFactor = (scaleFactor ?? 1.0) > 0.01 ? (scaleFactor ?? 1.0) : 1.0

        let contentOriginOffset: CGPoint
        if let cr = contentRect, cr.origin != .zero, cr.origin.x.isFinite, cr.origin.y.isFinite {
            let isAlreadyPixels = cr.width > 0 && abs(cr.width - CGFloat(pixelWidth)) < 2.0
            let originScale: CGFloat = isAlreadyPixels ? 1.0 : effectiveScaleFactor
            contentOriginOffset = CGPoint(x: cr.origin.x * originScale, y: cr.origin.y * originScale)
        } else {
            contentOriginOffset = .zero
        }

        // Collect unique candidate scale multipliers:
        // - 1.0: rawDirtyRects are already in surface pixels (official SCStream.h contract).
        // - contentScale: rawDirtyRects are in original content coordinates scaled to surface pixels.
        // - scaleFactor / (contentScale * scaleFactor): defensive union if rawDirtyRects arrived in display points.
        var candidateScales: [CGFloat] = [1.0]
        func appendScaleIfDistinct(_ scale: CGFloat) {
            guard scale.isFinite, scale > 0.01 else { return }
            if !candidateScales.contains(where: { abs($0 - scale) < 0.01 }) {
                candidateScales.append(scale)
            }
        }
        appendScaleIfDistinct(effectiveContentScale)
        appendScaleIfDistinct(effectiveScaleFactor)
        if effectiveContentScale < 0.99 && effectiveScaleFactor > 1.01 {
            appendScaleIfDistinct(effectiveContentScale * effectiveScaleFactor)
        }

        var mapped: [CGRect] = []
        mapped.reserveCapacity(rawDirtyRects.count * candidateScales.count)
        var hadValidRawRect = false

        for raw in rawDirtyRects {
            guard !raw.isNull, !raw.isInfinite,
                  raw.origin.x.isFinite, raw.origin.y.isFinite,
                  raw.width.isFinite, raw.height.isFinite,
                  raw.width > 0, raw.height > 0 else {
                continue
            }
            hadValidRawRect = true

            for scale in candidateScales {
                let padding: CGFloat = abs(scale - round(scale)) > 0.001 ? 1.0 : 0.0
                let scaled = CGRect(
                    x: contentOriginOffset.x + raw.origin.x * scale - padding,
                    y: contentOriginOffset.y + raw.origin.y * scale - padding,
                    width: raw.width * scale + padding * 2.0,
                    height: raw.height * scale + padding * 2.0
                )
                let clipped = scaled.intersection(frameBounds)
                if !clipped.isNull && !clipped.isEmpty {
                    mapped.append(clipped)
                }
            }
        }

        if hadValidRawRect && mapped.isEmpty {
            // Non-empty dirty rects did not intersect frame bounds under any expected coordinate mapping:
            // conservatively fall back to full-frame hashing rather than dropping a real update.
            return nil
        }
        return mapped
    }
}

/// Detects pixel-level screen changes by hashing every pixel inside 64x64-pixel tiles intersecting the dirty regions.
///
/// Unlike a sparse 32x32 whole-frame sampling grid (which skips pixels between ~32-66px strides and misses menu bar
/// clocks, single typed characters, or carets), tile hashing examines 100% of pixels inside each affected tile while
/// keeping idle overhead near zero and full-frame recompute under ~1-2 ms in Release builds.
public struct DirtyTileHashDetector: Sendable {
    public let tileSize: Int
    public private(set) var cachedWidth: Int = 0
    public private(set) var cachedHeight: Int = 0
    public private(set) var tilesX: Int = 0
    public private(set) var tilesY: Int = 0
    /// Number of tiles recomputed during the most recent `detectChanges` call (for diagnostics and unit tests).
    public private(set) var lastRecomputedTileCount: Int = 0

    private var tileHashes: [UInt64] = []
    private var visitedStamp: [UInt32] = []
    private var currentStamp: UInt32 = 0

    public init(tileSize: Int = 64) {
        self.tileSize = max(8, tileSize)
    }

    public mutating func reset() {
        cachedWidth = 0
        cachedHeight = 0
        tilesX = 0
        tilesY = 0
        lastRecomputedTileCount = 0
        tileHashes.removeAll(keepingCapacity: true)
        visitedStamp.removeAll(keepingCapacity: true)
        currentStamp = 0
    }

    /// Locks `pixelBuffer` for reading and checks whether any pixel inside the tiles covering `dirtyPixelRects`
    /// changed relative to the stored tile hashes. Passing `dirtyPixelRects == nil` hashes the entire frame.
    public mutating func detectChanges(
        in pixelBuffer: CVPixelBuffer,
        dirtyPixelRects: [CGRect]?
    ) -> Bool {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            lastRecomputedTileCount = 0
            return true
        }
        return detectChanges(
            baseAddress: UnsafeRawPointer(base),
            width: CVPixelBufferGetWidth(pixelBuffer),
            height: CVPixelBufferGetHeight(pixelBuffer),
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            dirtyPixelRects: dirtyPixelRects
        )
    }

    /// Raw BGRA32 buffer entry point used by both `CVPixelBuffer` capture and unit tests / benchmarks.
    public mutating func detectChanges(
        baseAddress: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        dirtyPixelRects: [CGRect]?
    ) -> Bool {
        guard width > 0, height > 0, bytesPerRow >= width * 4 else {
            lastRecomputedTileCount = 0
            return true
        }

        // Rebuild full baseline tile table whenever frame dimensions change (first frame, tier switch, or rotation).
        if width != cachedWidth || height != cachedHeight || tileHashes.isEmpty {
            rebuildTileTable(baseAddress: baseAddress, width: width, height: height, bytesPerRow: bytesPerRow)
            return true
        }

        guard let dirtyRects = dirtyPixelRects else {
            return recomputeAllTiles(baseAddress: baseAddress, width: width, height: height, bytesPerRow: bytesPerRow)
        }

        if dirtyRects.isEmpty {
            lastRecomputedTileCount = 0
            return false
        }

        currentStamp &+= 1
        if currentStamp == 0 {
            visitedStamp.withUnsafeMutableBufferPointer { buf in
                buf.initialize(repeating: 0)
            }
            currentStamp = 1
        }
        let stamp = currentStamp
        let tile = tileSize
        let maxTileX = tilesX
        let maxTileY = tilesY

        var changed = false
        var recomputed = 0

        for rect in dirtyRects {
            let minX = max(0, Int(floor(rect.minX)))
            let minY = max(0, Int(floor(rect.minY)))
            let maxX = min(width, Int(ceil(rect.maxX)))
            let maxY = min(height, Int(ceil(rect.maxY)))
            guard minX < maxX, minY < maxY else { continue }

            let txStart = minX / tile
            let txEnd = min(maxTileX, (maxX - 1) / tile + 1)
            let tyStart = minY / tile
            let tyEnd = min(maxTileY, (maxY - 1) / tile + 1)

            // Fast path: if a single dirty rect covers the entire frame and we haven't hashed any tiles yet.
            if recomputed == 0 && txStart == 0 && tyStart == 0 && txEnd == maxTileX && tyEnd == maxTileY {
                return recomputeAllTiles(baseAddress: baseAddress, width: width, height: height, bytesPerRow: bytesPerRow)
            }

            var ty = tyStart
            while ty < tyEnd {
                let yStart = ty &* tile
                let tileHeight = min(tile, height &- yStart)
                let rowIndexBase = ty &* maxTileX

                var tx = txStart
                while tx < txEnd {
                    let idx = rowIndexBase &+ tx
                    if visitedStamp[idx] != stamp {
                        visitedStamp[idx] = stamp
                        let xStart = tx &* tile
                        let tileWidth = min(tile, width &- xStart)
                        let hash = Self.hashTileBGRA(
                            baseAddress: baseAddress,
                            bytesPerRow: bytesPerRow,
                            xStart: xStart,
                            yStart: yStart,
                            tileWidth: tileWidth,
                            tileHeight: tileHeight
                        )
                        recomputed &+= 1
                        if tileHashes[idx] != hash {
                            tileHashes[idx] = hash
                            changed = true
                        }
                    }
                    tx &+= 1
                }
                ty &+= 1
            }
        }

        lastRecomputedTileCount = recomputed
        return changed
    }

    private mutating func rebuildTileTable(
        baseAddress: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) {
        cachedWidth = width
        cachedHeight = height
        tilesX = (width + tileSize - 1) / tileSize
        tilesY = (height + tileSize - 1) / tileSize
        let total = tilesX * tilesY
        tileHashes = Array(repeating: 0, count: total)
        visitedStamp = Array(repeating: 0, count: total)
        currentStamp = 0

        let tile = tileSize
        let cols = tilesX
        let rows = tilesY
        tileHashes.withUnsafeMutableBufferPointer { hashBuf in
            guard let hashPtr = hashBuf.baseAddress else { return }
            var ty = 0
            while ty < rows {
                let yStart = ty &* tile
                let tileHeight = min(tile, height &- yStart)
                let rowBase = ty &* cols
                var tx = 0
                while tx < cols {
                    let xStart = tx &* tile
                    let tileWidth = min(tile, width &- xStart)
                    hashPtr[rowBase &+ tx] = Self.hashTileBGRA(
                        baseAddress: baseAddress,
                        bytesPerRow: bytesPerRow,
                        xStart: xStart,
                        yStart: yStart,
                        tileWidth: tileWidth,
                        tileHeight: tileHeight
                    )
                    tx &+= 1
                }
                ty &+= 1
            }
        }
        lastRecomputedTileCount = total
    }

    private mutating func recomputeAllTiles(
        baseAddress: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> Bool {
        let tile = tileSize
        let cols = tilesX
        let rows = tilesY
        var changed = false

        tileHashes.withUnsafeMutableBufferPointer { hashBuf in
            guard let hashPtr = hashBuf.baseAddress else { return }
            var ty = 0
            while ty < rows {
                let yStart = ty &* tile
                let tileHeight = min(tile, height &- yStart)
                let rowBase = ty &* cols
                var tx = 0
                while tx < cols {
                    let xStart = tx &* tile
                    let tileWidth = min(tile, width &- xStart)
                    let hash = Self.hashTileBGRA(
                        baseAddress: baseAddress,
                        bytesPerRow: bytesPerRow,
                        xStart: xStart,
                        yStart: yStart,
                        tileWidth: tileWidth,
                        tileHeight: tileHeight
                    )
                    let idx = rowBase &+ tx
                    if hashPtr[idx] != hash {
                        hashPtr[idx] = hash
                        changed = true
                    }
                    tx &+= 1
                }
                ty &+= 1
            }
        }
        lastRecomputedTileCount = cols * rows
        return changed
    }

    /// 4-lane xxHash64-style full-pixel hash over a BGRA32 tile (every pixel contributes; 32 bytes / 8 pixels per loop).
    @inline(__always)
    private static func hashTileBGRA(
        baseAddress: UnsafeRawPointer,
        bytesPerRow: Int,
        xStart: Int,
        yStart: Int,
        tileWidth: Int,
        tileHeight: Int
    ) -> UInt64 {
        let p1: UInt64 = 11400714785074694791
        let p2: UInt64 = 14029467366897019727
        let p3: UInt64 = 1609587929392839161
        let p4: UInt64 = 9650029242287828579
        let p5: UInt64 = 2870177450012600261

        var h0: UInt64 = p1 &+ p2
        var h1: UInt64 = p2
        var h2: UInt64 = 0
        var h3: UInt64 = 0 &- p1

        let rowByteCount = tileWidth &* 4
        let xByteOffset = xStart &* 4
        var rowPtr = baseAddress.advanced(by: yStart &* bytesPerRow &+ xByteOffset)

        var row = 0
        while row < tileHeight {
            var offset = 0
            while offset &+ 32 <= rowByteCount {
                let w0 = rowPtr.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                let w1 = rowPtr.loadUnaligned(fromByteOffset: offset &+ 8, as: UInt64.self)
                let w2 = rowPtr.loadUnaligned(fromByteOffset: offset &+ 16, as: UInt64.self)
                let w3 = rowPtr.loadUnaligned(fromByteOffset: offset &+ 24, as: UInt64.self)

                h0 &+= w0 &* p2
                h0 = ((h0 &<< 31) | (h0 &>> 33)) &* p1

                h1 &+= w1 &* p2
                h1 = ((h1 &<< 31) | (h1 &>> 33)) &* p1

                h2 &+= w2 &* p2
                h2 = ((h2 &<< 31) | (h2 &>> 33)) &* p1

                h3 &+= w3 &* p2
                h3 = ((h3 &<< 31) | (h3 &>> 33)) &* p1

                offset &+= 32
            }
            while offset &+ 8 <= rowByteCount {
                let w = rowPtr.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                h0 &+= w &* p2
                h0 = ((h0 &<< 31) | (h0 &>> 33)) &* p1
                offset &+= 8
            }
            if offset &+ 4 <= rowByteCount {
                let w32 = UInt64(rowPtr.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                h1 &+= w32 &* p3
                h1 = ((h1 &<< 23) | (h1 &>> 41)) &* p4
            }
            rowPtr = rowPtr.advanced(by: bytesPerRow)
            row &+= 1
        }

        var hash = ((h0 &<< 1) | (h0 &>> 63))
            &+ ((h1 &<< 7) | (h1 &>> 57))
            &+ ((h2 &<< 12) | (h2 &>> 52))
            &+ ((h3 &<< 18) | (h3 &>> 46))
        hash ^= UInt64(tileWidth) &* p5
        hash ^= UInt64(tileHeight) &* p3
        hash ^= hash &>> 33
        hash &*= p2
        hash ^= hash &>> 29
        hash &*= p3
        hash ^= hash &>> 32
        return hash
    }
}
