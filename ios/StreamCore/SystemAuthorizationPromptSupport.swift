import CoreGraphics
import Foundation
import KoalaShared

/// What the phone shows about a macOS authorization prompt the Mac reported (protocol 10,
/// `systemAuthorizationPrompt`). The session publishes it as `KoalaSessionClient.systemAuthorizationPromptBanner`.
public struct SystemAuthorizationPromptBanner: Equatable, Identifiable, Sendable {
    public enum Action: Equatable, Sendable {
        /// No button: the phone already shows the prompt, is switching, or cannot switch to its display.
        case none
        /// Switch the display source to the one that shows the prompt.
        case showPrompt(DisplaySourceTarget)
        /// The prompt closed after the user switched to it from the banner: switch back to where they were.
        case returnToPreviousSource(DisplaySourceTarget)
    }

    /// Stays the same while the banner is about the same prompt on the same display.
    public let id: UUID
    public let message: String
    public let action: Action
    public let actionTitle: String?
}

/// What the session remembers about the prompt between messages. Main actor only, through
/// `KoalaSessionClient.systemAuthorizationPromptTracking`.
internal struct SystemAuthorizationPromptTracking {
    /// The last report from the Mac.
    var prompt = SystemAuthorizationPromptPayload.closed
    var bannerIdentifier = UUID()
    /// The user closed the banner for this prompt; it comes back when the prompt moves or appears again.
    var isWaitingBannerDismissed = false
    /// The display source the phone showed before the user switched to the prompt from the banner.
    var sourceBeforeSwitch: DisplaySourceTarget?
    /// The prompt closed and the banner offers to switch back to `sourceBeforeSwitch`.
    var isOfferingReturn = false
    /// The zoom the phone set to show the prompt, and the zoom before it, so that closing the prompt can
    /// put the zoom back unless the user has changed it since.
    var appliedZoom: ViewportZoomTransform?
    var zoomBeforePrompt: ViewportZoomTransform?
}

/// The local zoom that shows a prompt large enough to read and to tap into, using the same transform as
/// pinch and double-tap zoom (`ViewportZoomTransform`).
public enum SystemAuthorizationPromptZoom {
    public static let minimumScale: CGFloat = 2
    public static let maximumScale: CGFloat = ViewportZoomTransform.maximumScale
    /// The prompt fills at most this share of the canvas in its tighter direction.
    public static let fillFraction: CGFloat = 0.8

    /// The zoom that centers `promptFrame` (in the display's points) in a canvas of `viewSize`, scaled
    /// between `minimumScale` and `maximumScale`, with the offset clamped as for a pinch. Nil when a size is
    /// unknown or empty.
    public static func transform(
        focusing promptFrame: CGRect,
        displayConfig: DisplayConfigurationPayload,
        viewSize: CGSize
    ) -> ViewportZoomTransform? {
        guard viewSize.width > 1, viewSize.height > 1,
              displayConfig.logicalWidth > 1, displayConfig.logicalHeight > 1,
              promptFrame.width > 0, promptFrame.height > 0,
              promptFrame.minX.isFinite, promptFrame.minY.isFinite else {
            return nil
        }
        let content = ViewportZoomTransform.videoContentRect(in: viewSize, displayConfig: displayConfig)
        let pointsToViewX = content.width / CGFloat(displayConfig.logicalWidth)
        let pointsToViewY = content.height / CGFloat(displayConfig.logicalHeight)
        let promptInView = CGRect(
            x: content.minX + promptFrame.minX * pointsToViewX,
            y: content.minY + promptFrame.minY * pointsToViewY,
            width: promptFrame.width * pointsToViewX,
            height: promptFrame.height * pointsToViewY
        )
        let fittingScale = min(
            viewSize.width * fillFraction / promptInView.width,
            viewSize.height * fillFraction / promptInView.height
        )
        let scale = min(maximumScale, max(minimumScale, fittingScale))
        let center = CGPoint(x: viewSize.width / 2, y: viewSize.height / 2)
        // A canvas point u is drawn at center + (u - center) * scale + offset; put the prompt's center there.
        var transform = ViewportZoomTransform(
            scale: scale,
            offset: CGPoint(
                x: (center.x - promptInView.midX) * scale,
                y: (center.y - promptInView.midY) * scale
            )
        )
        transform.clampOffset(for: viewSize)
        return transform
    }
}
