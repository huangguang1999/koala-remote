import Foundation
import CoreGraphics
import KoalaShared

public struct ComputedVirtualDisplaySpec: Equatable, Sendable {
    public var logicalWidth: UInt32
    public var logicalHeight: UInt32
    public var pixelWidth: UInt32
    public var pixelHeight: UInt32
    public var hiDPI: Bool
    public var refreshRate: Double
    public var orientation: ScreenOrientation
    public var displaySizeTier: DisplaySizeTier
}

internal struct VirtualDisplayCreationParameters: Equatable, Sendable {
    var name: String
    var vendorID: UInt32
    var productID: UInt32
    var serialNumber: UInt32
    var maxPixelsWide: UInt32
    var maxPixelsHigh: UInt32
    var sizeInMillimeters: CGSize
}

internal struct VirtualDisplayModeSnapshot: Equatable, Sendable {
    var width: Int
    var height: Int
    var pixelWidth: Int
    var pixelHeight: Int
    var refreshRate: Double
}

internal struct VirtualDisplayTimingHooks {
    var now: () -> Date
    var waitAfterDestroyOnMainThread: () -> Void
    var waitAfterDestroyOnBackgroundThread: () -> Void
    var waitAfterFailedActivationOnMainThread: () -> Void
    var placementPollStepOnMainThread: () -> Void
    var placementPollStepOnBackgroundThread: () -> Void
    var scheduleOnMainAfter: (_ delay: TimeInterval, _ work: @escaping () -> Void) -> Void

    static let system = VirtualDisplayTimingHooks(
        now: { Date() },
        waitAfterDestroyOnMainThread: {
            VirtualDisplayManager.pumpMainThreadBriefly(0.06)
        },
        waitAfterDestroyOnBackgroundThread: {
            VirtualDisplayManager.wakeMainApplicationEventLoop()
            Thread.sleep(forTimeInterval: 0.06)
        },
        waitAfterFailedActivationOnMainThread: {
            VirtualDisplayManager.pumpMainThreadBriefly(0.05)
        },
        placementPollStepOnMainThread: {
            VirtualDisplayManager.wakeMainApplicationEventLoop()
            VirtualDisplayManager.pumpMainThreadBriefly(0.02)
        },
        placementPollStepOnBackgroundThread: {
            VirtualDisplayManager.wakeMainApplicationEventLoop()
            Thread.sleep(forTimeInterval: 0.02)
        },
        scheduleOnMainAfter: { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    )
}

extension VirtualDisplayManager {
    public static func roundToEven(_ value: Double, minimum: UInt32 = 2, maximum: UInt32 = 1420) -> UInt32 {
        let clamped = min(Double(maximum), max(Double(minimum), value))
        let rounded = UInt32((clamped / 2.0).rounded() * 2.0)
        return min(maximum, max(minimum, rounded))
    }

    /// - Parameter minimumLogicalWidth: Widen the display so that a window with a hard minimum width
    ///   (e.g. an Electron app at 550pt or System Settings at 740pt) still fits. Keeps the phone aspect
    ///   ratio while the long edge stays within `maximumFramebufferEdgePixels` (2840px / 1420pt @2x);
    ///   once the long edge reaches that cap, widens logical width up to 1420pt by relaxing aspect ratio.
    public static func computeDisplaySpec(
        for viewport: ViewportConfigurationPayload,
        minimumLogicalWidth: Double = 0
    ) -> ComputedVirtualDisplaySpec {
        let rawW = max(100.0, viewport.availableWidthPoints)
        let rawH = max(100.0, viewport.availableHeightPoints)
        let isLandscape = (viewport.orientation == .landscape) || (rawW > rawH)
        let widthInput = isLandscape ? max(rawW, rawH) : min(rawW, rawH)
        let heightInput = isLandscape ? min(rawW, rawH) : max(rawW, rawH)
        let aspectRatio = widthInput / heightInput

        let shortEdgeInput = min(widthInput, heightInput)
        let desiredShortEdge: Double
        switch viewport.displaySizeTier {
        case .largeText:
            desiredShortEdge = max(minimumHiDPILogicalDimension, shortEdgeInput * 1.0)
        case .standard:
            desiredShortEdge = max(minimumHiDPILogicalDimension * 1.15, shortEdgeInput * 1.25)
        case .moreSpace:
            desiredShortEdge = max(minimumHiDPILogicalDimension * 1.30, shortEdgeInput * 1.48)
        }

        let maxLogicalLongEdge = Double(maximumFramebufferEdgePixels / 2) // 1420 pt -> 2840 px @2x
        var logicalWDouble: Double
        var logicalHDouble: Double
        if isLandscape {
            logicalHDouble = desiredShortEdge
            logicalWDouble = logicalHDouble * aspectRatio
            if logicalWDouble > maxLogicalLongEdge {
                let scaleDown = maxLogicalLongEdge / logicalWDouble
                logicalWDouble *= scaleDown
                logicalHDouble *= scaleDown
            }
        } else {
            logicalWDouble = desiredShortEdge
            logicalHDouble = logicalWDouble / aspectRatio
            if logicalHDouble > maxLogicalLongEdge {
                let scaleDown = maxLogicalLongEdge / logicalHDouble
                logicalHDouble *= scaleDown
                logicalWDouble *= scaleDown
            }
        }

        if minimumLogicalWidth > logicalWDouble {
            let requiredWidth = min(maxLogicalLongEdge, ceil(minimumLogicalWidth / 2.0) * 2.0)
            if requiredWidth > logicalWDouble {
                let scaleUp = requiredWidth / logicalWDouble
                let longEdge = max(logicalWDouble, logicalHDouble)
                if longEdge * scaleUp <= maxLogicalLongEdge {
                    logicalWDouble *= scaleUp
                    logicalHDouble *= scaleUp
                } else {
                    let capScale = maxLogicalLongEdge / longEdge
                    logicalWDouble *= capScale
                    logicalHDouble *= capScale
                    if requiredWidth > logicalWDouble {
                        // Long edge reached the 2840px (1420pt @2x) framebuffer ceiling: relax aspect
                        // ratio to widen logical width up to 1420pt so fixed-min-width windows fit.
                        logicalWDouble = min(maxLogicalLongEdge, requiredWidth)
                    }
                }
            }
        }

        let logicalWidth = roundToEven(logicalWDouble, minimum: 526, maximum: 1420)
        let logicalHeight = roundToEven(logicalHDouble, minimum: 526, maximum: 1420)

        let refreshRate: Double = (viewport.preferredRefreshRate >= 119.0) ? 120.0 : 60.0

        return ComputedVirtualDisplaySpec(
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight,
            pixelWidth: logicalWidth * 2,
            pixelHeight: logicalHeight * 2,
            hiDPI: true,
            refreshRate: refreshRate,
            orientation: isLandscape ? .landscape : .portrait,
            displaySizeTier: viewport.displaySizeTier
        )
    }
}
