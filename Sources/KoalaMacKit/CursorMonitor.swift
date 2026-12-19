import Foundation
import AppKit
import CoreGraphics
import KoalaShared

public final class CursorMonitor {
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: KoalaIdentifiers.queueLabel("cursor"), qos: .userInteractive)
    private var lastSentShapeHash: UInt64 = 0
    private var lastSentPosition: CGPoint = CGPoint(x: -99999, y: -99999)
    private var lastWasInside: Bool = false
    private let remoteSuppressLock = NSLock()
    private var suppressPositionEchoUntilNanoseconds: UInt64 = 0

    public var boundsProvider: (() -> CGRect?)?
    public var onCursorShapeChanged: ((CursorShapePayload) -> Void)?
    public var onCursorPositionChanged: ((CursorPositionPayload) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public func noteRemotePointerActivity() {
        remoteSuppressLock.lock()
        suppressPositionEchoUntilNanoseconds = DispatchTime.now().uptimeNanoseconds + 150_000_000 // 150ms
        remoteSuppressLock.unlock()
    }

    public func resetCachedState() {
        lastSentShapeHash = 0
        lastSentPosition = CGPoint(x: -99999, y: -99999)
        lastWasInside = false
    }

    public func start() {
        stop()
        resetCachedState()
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(33))
        source.setEventHandler { [weak self] in
            self?.pollCursorState()
        }
        timer = source
        source.resume()
    }

    public func stop() {
        timer?.cancel()
        timer = nil
    }

    private func pollCursorState() {
        // 1. Poll cursor shape on main thread if needed
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let cursor = NSCursor.currentSystem ?? NSCursor.arrow
            let image = cursor.image
            let hotSpot = cursor.hotSpot
            let size = image.size
            guard size.width > 0, size.height > 0,
                  let tiff = image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff),
                  let pngData = bitmap.representation(using: .png, properties: [:]) else {
                return
            }
            let hash = Self.fnv1a64(pngData, extraX: hotSpot.x, extraY: hotSpot.y)
            if hash != self.lastSentShapeHash {
                self.lastSentShapeHash = hash
                let payload = CursorShapePayload(
                    shapeIdentifier: hash,
                    pngData: pngData,
                    widthPoints: Double(size.width),
                    heightPoints: Double(size.height),
                    hotspotX: Double(hotSpot.x),
                    hotspotY: Double(hotSpot.y),
                    isVisible: true
                )
                self.onCursorShapeChanged?(payload)
            }
        }

        // 2. Poll Mac-side cursor movement (suppressed right after phone-initiated move)
        remoteSuppressLock.lock()
        let suppressUntil = suppressPositionEchoUntilNanoseconds
        remoteSuppressLock.unlock()
        if DispatchTime.now().uptimeNanoseconds < suppressUntil {
            return
        }

        guard let displayBounds = boundsProvider?(),
              displayBounds.width > 0,
              displayBounds.height > 0,
              let currentGlobal = CGEvent(source: nil)?.location else {
            return
        }

        let isInside = displayBounds.contains(currentGlobal)
        let localX = min(max(0, currentGlobal.x - displayBounds.minX), displayBounds.width)
        let localY = min(max(0, currentGlobal.y - displayBounds.minY), displayBounds.height)
        let localPoint = CGPoint(x: localX, y: localY)

        if isInside != lastWasInside ||
           (isInside && ( hypot(localPoint.x - lastSentPosition.x, localPoint.y - lastSentPosition.y) >= 0.5 )) {
            lastWasInside = isInside
            lastSentPosition = localPoint
            onCursorPositionChanged?(
                CursorPositionPayload(
                    x: Double(localPoint.x),
                    y: Double(localPoint.y),
                    isInsideVirtualDisplay: isInside
                )
            )
        }
    }

    private static func fnv1a64(_ data: Data, extraX: CGFloat, extraY: CGFloat) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        let prime: UInt64 = 1099511628211
        for byte in data {
            hash ^= UInt64(byte)
            hash &*= prime
        }
        let hx = UInt64(Int64(extraX * 100) & 0xFFFF)
        let hy = UInt64(Int64(extraY * 100) & 0xFFFF)
        hash ^= (hx << 16) ^ hy
        hash &*= prime
        return hash == 0 ? 1 : hash
    }
}
