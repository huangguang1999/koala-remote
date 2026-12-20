import Foundation
import CoreGraphics
import KoalaShared

public enum TouchInteractionMode: String, Codable, CaseIterable, Sendable {
    case trackpad = "trackpad"
    case directTouch = "directTouch"

    /// Segment title in the settings sheet, looked up in the String Catalog in the view's locale.
    public var localizedTitle: LocalizedStringResource {
        switch self {
        case .trackpad: return "触控板"
        case .directTouch: return "直接触控"
        }
    }
}

public struct ViewportZoomTransform: Equatable, Sendable {
    public static let identity = ViewportZoomTransform(scale: 1.0, offset: .zero)
    public static let minimumScale: CGFloat = 1.0
    public static let maximumScale: CGFloat = 4.0
    /// Aspect-ratio difference threshold below which the remote display fills the entire view
    /// edge-to-edge (preserving pixel-identical behavior on normal & aspect-preserving widened paths).
    public static let aspectRatioMatchTolerance: CGFloat = 0.01

    public var scale: CGFloat
    public var offset: CGPoint

    public init(scale: CGFloat = 1.0, offset: CGPoint = .zero) {
        self.scale = min(Self.maximumScale, max(Self.minimumScale, scale))
        self.offset = (self.scale <= 1.001) ? .zero : offset
    }

    public var isZoomed: Bool {
        scale > 1.01
    }

    /// Computes the unzoomed video content rectangle inside `viewSize`.
    /// - When the remote display aspect ratio matches `viewSize` within 1%, returns the exact full
    ///   `CGRect(origin: .zero, size: viewSize)` so normal paths remain pixel-identical.
    /// - When the remote display relaxed its aspect ratio (e.g., wide window widened past the 2840px
    ///   long-edge cap), returns the centered aspect-fit rectangle inside `viewSize`.
    public static func videoContentRect(
        in viewSize: CGSize,
        displayConfig: DisplayConfigurationPayload?
    ) -> CGRect {
        let fullRect = CGRect(origin: .zero, size: viewSize)
        guard viewSize.width > 1, viewSize.height > 1,
              let config = displayConfig,
              config.logicalWidth > 1, config.logicalHeight > 1 else {
            return fullRect
        }

        let viewAspect = viewSize.width / viewSize.height
        let remoteAspect = CGFloat(config.logicalWidth / config.logicalHeight)
        let relativeDiff = abs(viewAspect - remoteAspect) / max(viewAspect, remoteAspect)
        if relativeDiff < aspectRatioMatchTolerance {
            return fullRect
        }

        if remoteAspect > viewAspect {
            let contentHeight = viewSize.width / remoteAspect
            let originY = (viewSize.height - contentHeight) / 2.0
            return CGRect(x: 0, y: originY, width: viewSize.width, height: contentHeight)
        } else {
            let contentWidth = viewSize.height * remoteAspect
            let originX = (viewSize.width - contentWidth) / 2.0
            return CGRect(x: originX, y: 0, width: contentWidth, height: viewSize.height)
        }
    }

    /// True only when aspect ratio was relaxed enough to show letterbox/pillarbox bars.
    public static func isLetterboxed(
        in viewSize: CGSize,
        displayConfig: DisplayConfigurationPayload?
    ) -> Bool {
        guard viewSize.width > 1, viewSize.height > 1 else { return false }
        let contentRect = videoContentRect(in: viewSize, displayConfig: displayConfig)
        return abs(contentRect.minX) > 0.5
            || abs(contentRect.minY) > 0.5
            || abs(contentRect.width - viewSize.width) > 0.5
            || abs(contentRect.height - viewSize.height) > 0.5
    }

    /// Returns whether `viewPoint` lands inside the visible video content rect (accounting for local zoom/pan).
    /// Always returns true when no letterboxing is active so normal-path edge touches remain unchanged.
    public func isViewPointInsideVideoContent(
        _ viewPoint: CGPoint,
        viewSize: CGSize,
        displayConfig: DisplayConfigurationPayload
    ) -> Bool {
        guard viewSize.width > 1, viewSize.height > 1,
              displayConfig.logicalWidth > 1, displayConfig.logicalHeight > 1 else {
            return false
        }
        guard Self.isLetterboxed(in: viewSize, displayConfig: displayConfig) else {
            return true
        }
        let contentRect = Self.videoContentRect(in: viewSize, displayConfig: displayConfig)
        guard contentRect.width > 1, contentRect.height > 1 else { return false }

        let center = CGPoint(x: viewSize.width / 2.0, y: viewSize.height / 2.0)
        let unzoomedX = center.x + (viewPoint.x - center.x - offset.x) / max(1.0, scale)
        let unzoomedY = center.y + (viewPoint.y - center.y - offset.y) / max(1.0, scale)

        let eps: CGFloat = 0.001
        return unzoomedX >= contentRect.minX - eps
            && unzoomedX <= contentRect.maxX + eps
            && unzoomedY >= contentRect.minY - eps
            && unzoomedY <= contentRect.maxY + eps
    }

    public mutating func clampOffset(for viewSize: CGSize) {
        guard scale > 1.001, viewSize.width > 0, viewSize.height > 0 else {
            scale = 1.0
            offset = .zero
            return
        }
        let maxOffsetX = (viewSize.width * (scale - 1.0)) / 2.0
        let maxOffsetY = (viewSize.height * (scale - 1.0)) / 2.0
        offset.x = min(maxOffsetX, max(-maxOffsetX, offset.x))
        offset.y = min(maxOffsetY, max(-maxOffsetY, offset.y))
    }

    /// Converts a touch coordinate in `viewSize` (accounting for local zoom scale around center + pan offset
    /// and any aspect-fit letterboxing) into clamped virtual display logical points `(0...logicalWidth, 0...logicalHeight)`.
    public func mapViewPointToRemoteDisplay(
        _ viewPoint: CGPoint,
        viewSize: CGSize,
        displayConfig: DisplayConfigurationPayload
    ) -> CGPoint {
        guard viewSize.width > 1, viewSize.height > 1,
              displayConfig.logicalWidth > 1, displayConfig.logicalHeight > 1 else {
            return .zero
        }
        let contentRect = Self.videoContentRect(in: viewSize, displayConfig: displayConfig)
        guard contentRect.width > 1, contentRect.height > 1 else {
            return .zero
        }
        let center = CGPoint(x: viewSize.width / 2.0, y: viewSize.height / 2.0)
        // Forward transform of canvas point `u` is: v = center + (u - center) * scale + offset
        // Inverse transform: u = center + (v - center - offset) / scale
        let unzoomedX = center.x + (viewPoint.x - center.x - offset.x) / max(1.0, scale)
        let unzoomedY = center.y + (viewPoint.y - center.y - offset.y) / max(1.0, scale)

        let normX = min(1.0, max(0.0, (unzoomedX - contentRect.minX) / contentRect.width))
        let normY = min(1.0, max(0.0, (unzoomedY - contentRect.minY) / contentRect.height))

        return CGPoint(
            x: Double(normX) * displayConfig.logicalWidth,
            y: Double(normY) * displayConfig.logicalHeight
        )
    }

    /// Converts virtual display logical points `(0...logicalWidth, 0...logicalHeight)` to `viewSize` coordinates.
    public func mapRemoteDisplayPointToView(
        _ remotePoint: CGPoint,
        viewSize: CGSize,
        displayConfig: DisplayConfigurationPayload
    ) -> CGPoint {
        guard viewSize.width > 1, viewSize.height > 1,
              displayConfig.logicalWidth > 1, displayConfig.logicalHeight > 1 else {
            return .zero
        }
        let contentRect = Self.videoContentRect(in: viewSize, displayConfig: displayConfig)
        guard contentRect.width > 1, contentRect.height > 1 else {
            return .zero
        }
        let normX = CGFloat(min(1.0, max(0.0, Double(remotePoint.x) / displayConfig.logicalWidth)))
        let normY = CGFloat(min(1.0, max(0.0, Double(remotePoint.y) / displayConfig.logicalHeight)))

        let unzoomedX = contentRect.minX + normX * contentRect.width
        let unzoomedY = contentRect.minY + normY * contentRect.height
        let center = CGPoint(x: viewSize.width / 2.0, y: viewSize.height / 2.0)

        return CGPoint(
            x: center.x + (unzoomedX - center.x) * scale + offset.x,
            y: center.y + (unzoomedY - center.y) * scale + offset.y
        )
    }

    /// Applies a relative finger delta (trackpad mode) to the current virtual-display logical pointer position.
    public func applyTrackpadDelta(
        _ viewDelta: CGVector,
        from currentRemotePoint: CGPoint,
        viewSize: CGSize,
        displayConfig: DisplayConfigurationPayload,
        sensitivity: CGFloat = 1.25
    ) -> CGPoint {
        guard viewSize.width > 1, viewSize.height > 1,
              displayConfig.logicalWidth > 1, displayConfig.logicalHeight > 1 else {
            return currentRemotePoint
        }
        let contentRect = Self.videoContentRect(in: viewSize, displayConfig: displayConfig)
        guard contentRect.width > 1, contentRect.height > 1 else {
            return currentRemotePoint
        }
        let ratioX = CGFloat(displayConfig.logicalWidth) / (contentRect.width * max(1.0, scale))
        let ratioY = CGFloat(displayConfig.logicalHeight) / (contentRect.height * max(1.0, scale))

        let nextX = currentRemotePoint.x + viewDelta.dx * ratioX * sensitivity
        let nextY = currentRemotePoint.y + viewDelta.dy * ratioY * sensitivity

        return CGPoint(
            x: min(CGFloat(displayConfig.logicalWidth - 0.5), max(0.5, nextX)),
            y: min(CGFloat(displayConfig.logicalHeight - 0.5), max(0.5, nextY))
        )
    }
}
