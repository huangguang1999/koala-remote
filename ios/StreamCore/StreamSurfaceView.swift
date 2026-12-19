import UIKit
import SwiftUI
import CoreImage
import CoreVideo
import CoreMedia
import AVFoundation
import IOSurface
import OSLog
import KoalaShared

internal enum StreamSampleBufferFactory {
    internal static func makeDisplayImmediatelySampleBuffer(
        pixelBuffer: CVPixelBuffer
    ) -> CMSampleBuffer? {
        var formatDescription: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        ) == noErr, let formatDescription else {
            return nil
        }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else {
            return nil
        }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dictionary = unsafeBitCast(
                CFArrayGetValueAtIndex(attachments, 0),
                to: CFMutableDictionary.self
            )
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sampleBuffer
    }
}

public final class StreamSurfaceUIView: UIView {
    private static let logger = Logger(subsystem: KoalaIdentifiers.logSubsystem, category: "StreamSurface")

    private let canvasLayer = CALayer()
    private let videoLayer = CALayer()
    internal let sampleBufferDisplayLayer = AVSampleBufferDisplayLayer()
    private let cursorLayer = CALayer()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private var currentZoomTransform: ViewportZoomTransform = .identity
    private var currentDisplayConfig: DisplayConfigurationPayload?
    private var currentPointerRemotePoint: CGPoint = .zero
    private var currentCursorHotspotPoints: CGPoint = CGPoint(x: 2, y: 2)
    private var currentCursorSizePoints: CGSize = CGSize(width: 22, height: 22)
    private var isCursorVisible: Bool = true
    private lazy var fallbackArrowCGImage: CGImage? = Self.makeDefaultMacArrowCursorImage()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        configureLayers()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayers()
    }

    internal var videoLayerFrameForTesting: CGRect { videoLayer.frame }
    internal var videoContentsGravityForTesting: CALayerContentsGravity { videoLayer.contentsGravity }
    internal var videoContentsForTesting: Any? { videoLayer.contents }
    internal var cursorLayerFrameForTesting: CGRect { cursorLayer.frame }
    internal var sampleBufferSinkForTesting: ((CMSampleBuffer) -> Void)?

    private func configureLayers() {
        let canvasBlack = UIColor(DesignSystem.Colors.streamCanvasBlack)
        backgroundColor = canvasBlack
        clipsToBounds = true
        isMultipleTouchEnabled = true

        canvasLayer.masksToBounds = true
        canvasLayer.backgroundColor = canvasBlack.cgColor
        layer.addSublayer(canvasLayer)

        sampleBufferDisplayLayer.backgroundColor = canvasBlack.cgColor
        sampleBufferDisplayLayer.videoGravity = .resize
        canvasLayer.addSublayer(sampleBufferDisplayLayer)

        videoLayer.contentsGravity = .resize // Edge-to-edge on normal aspect-matched paths; switches to .resizeAspect only when widened past cap
        videoLayer.magnificationFilter = .trilinear
        videoLayer.minificationFilter = .trilinear
        canvasLayer.addSublayer(videoLayer)

        cursorLayer.contents = fallbackArrowCGImage
        cursorLayer.contentsGravity = .resizeAspect
        cursorLayer.zPosition = 100
        layer.addSublayer(cursorLayer)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        canvasLayer.bounds = bounds
        canvasLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        updateVideoLayerLayout()
        applyZoomTransformToCanvas()
        updateCursorLayerPosition()
        CATransaction.commit()
    }

    public func displayPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        let sampleBuffer = StreamSampleBufferFactory.makeDisplayImmediatelySampleBuffer(pixelBuffer: pixelBuffer)
        if let ioSurface = CVPixelBufferGetIOSurface(pixelBuffer) {
            let surfaceObject = unsafeBitCast(ioSurface, to: AnyObject.self)
            presentOnMain(surfaceObject, sampleBuffer: sampleBuffer)
            return
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: CGRect(x: 0, y: 0, width: width, height: height)) else {
            return
        }
        presentOnMain(cgImage, sampleBuffer: sampleBuffer)
    }

    /// 会话解码回调已经位于主线程时必须同步发布，否则额外一次队列跳转可能让旧帧越过显示源清理。
    private func presentOnMain(_ contents: Any?, sampleBuffer: CMSampleBuffer?) {
        let presentation = { [weak self] in
            guard let self else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.videoLayer.contents = contents
            CATransaction.commit()
            if let sampleBuffer {
                if let sink = self.sampleBufferSinkForTesting {
                    sink(sampleBuffer)
                } else {
                    self.enqueueSampleBufferForPictureInPicture(sampleBuffer)
                }
            }
        }
        if Thread.isMainThread {
            presentation()
        } else {
            DispatchQueue.main.async(execute: presentation)
        }
    }

    private func enqueueSampleBufferForPictureInPicture(_ sampleBuffer: CMSampleBuffer) {
        let renderer = sampleBufferDisplayLayer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            if let error = renderer.error {
                let errorCode = (error as NSError).code
                Self.logger.notice("rendererFlush code=\(errorCode, privacy: .public)")
            }
            renderer.flush(removingDisplayedImage: false, completionHandler: nil)
        }
        renderer.enqueue(sampleBuffer)
    }

    public func updateDisplayConfiguration(_ config: DisplayConfigurationPayload?) {
        currentDisplayConfig = config
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateVideoLayerLayout()
        updateCursorLayerPosition()
        CATransaction.commit()
    }

    public func clearForDisplaySourceChange() {
        currentDisplayConfig = nil
        currentPointerRemotePoint = .zero
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contents = nil
        sampleBufferDisplayLayer.sampleBufferRenderer.flush(
            removingDisplayedImage: true,
            completionHandler: nil
        )
        cursorLayer.isHidden = true
        updateVideoLayerLayout()
        CATransaction.commit()
    }

    public func updateZoomTransform(_ transform: ViewportZoomTransform) {
        guard currentZoomTransform != transform else { return }
        currentZoomTransform = transform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyZoomTransformToCanvas()
        updateCursorLayerPosition()
        CATransaction.commit()
    }

    public func updatePointerPosition(_ remotePoint: CGPoint, isVisible: Bool = true) {
        currentPointerRemotePoint = remotePoint
        isCursorVisible = isVisible
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.isHidden = !isVisible
        updateCursorLayerPosition()
        CATransaction.commit()
    }

    public func updateCursorShape(_ shape: CursorShapePayload?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let shape = shape,
           let uiImage = UIImage(data: shape.pngData),
           let cgImage = uiImage.cgImage {
            cursorLayer.contents = cgImage
            currentCursorSizePoints = CGSize(
                width: max(12, shape.widthPoints),
                height: max(12, shape.heightPoints)
            )
            currentCursorHotspotPoints = CGPoint(x: shape.hotspotX, y: shape.hotspotY)
            isCursorVisible = shape.isVisible
            cursorLayer.isHidden = !shape.isVisible
        } else {
            cursorLayer.contents = fallbackArrowCGImage
            currentCursorSizePoints = CGSize(width: 22, height: 22)
            currentCursorHotspotPoints = CGPoint(x: 2, y: 2)
        }
        updateCursorLayerPosition()
        CATransaction.commit()
    }

    private func updateVideoLayerLayout() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let contentRect = ViewportZoomTransform.videoContentRect(
            in: bounds.size,
            displayConfig: currentDisplayConfig
        )
        videoLayer.frame = contentRect
        sampleBufferDisplayLayer.frame = contentRect
        let letterboxed = ViewportZoomTransform.isLetterboxed(
            in: bounds.size,
            displayConfig: currentDisplayConfig
        )
        videoLayer.contentsGravity = letterboxed ? .resizeAspect : .resize
        sampleBufferDisplayLayer.videoGravity = letterboxed ? .resizeAspect : .resize
    }

    private func applyZoomTransformToCanvas() {
        var transform = CGAffineTransform.identity
        transform = transform.translatedBy(x: currentZoomTransform.offset.x, y: currentZoomTransform.offset.y)
        transform = transform.scaledBy(x: currentZoomTransform.scale, y: currentZoomTransform.scale)
        canvasLayer.setAffineTransform(transform)
    }

    private func updateCursorLayerPosition() {
        guard let config = currentDisplayConfig,
              bounds.width > 1,
              bounds.height > 1,
              config.logicalWidth > 1 else {
            cursorLayer.isHidden = true
            return
        }
        cursorLayer.isHidden = !isCursorVisible
        let viewPt = currentZoomTransform.mapRemoteDisplayPointToView(
            currentPointerRemotePoint,
            viewSize: bounds.size,
            displayConfig: config
        )
        let contentRect = ViewportZoomTransform.videoContentRect(in: bounds.size, displayConfig: config)
        let cursorScale = (contentRect.width / CGFloat(config.logicalWidth)) * currentZoomTransform.scale
        let renderW = currentCursorSizePoints.width * cursorScale
        let renderH = currentCursorSizePoints.height * cursorScale
        let hotX = currentCursorHotspotPoints.x * cursorScale
        let hotY = currentCursorHotspotPoints.y * cursorScale

        cursorLayer.frame = CGRect(
            x: viewPt.x - hotX,
            y: viewPt.y - hotY,
            width: renderW,
            height: renderH
        )
    }

    private static func makeDefaultMacArrowCursorImage() -> CGImage? {
        let size = CGSize(width: 44, height: 44)
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { ctx in
            let path = UIBezierPath()
            path.move(to: CGPoint(x: 4, y: 4))
            path.addLine(to: CGPoint(x: 4, y: 34))
            path.addLine(to: CGPoint(x: 12, y: 27))
            path.addLine(to: CGPoint(x: 18, y: 39))
            path.addLine(to: CGPoint(x: 23, y: 37))
            path.addLine(to: CGPoint(x: 17, y: 25))
            path.addLine(to: CGPoint(x: 27, y: 25))
            path.close()

            ctx.cgContext.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 2.5, color: UIColor.black.withAlphaComponent(0.45).cgColor)
            UIColor.black.setFill()
            path.fill()
            ctx.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
            UIColor.white.setStroke()
            path.lineWidth = 2.2
            path.stroke()
        }
        return image.cgImage
    }
}

public final class StreamSurfaceContainerUIView: UIView {
    internal weak var mountedSurfaceView: StreamSurfaceUIView?

    public override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0,
              bounds.height > 0,
              let mountedSurfaceView,
              mountedSurfaceView.superview === self else {
            return
        }
        mountedSurfaceView.frame = bounds
    }
}

public struct StreamSurfaceRepresentable: UIViewRepresentable {
    @ObservedObject public var session: KoalaSessionClient
    public var showLocalCursor: Bool

    public init(session: KoalaSessionClient, showLocalCursor: Bool = true) {
        self.session = session
        self.showLocalCursor = showLocalCursor
    }

    public func makeUIView(context: Context) -> StreamSurfaceContainerUIView {
        let container = StreamSurfaceContainerUIView(frame: .zero)
        container.backgroundColor = .clear
        session.mountStreamSurfaceView(in: container)
        updateSurfaceState()
        return container
    }

    public func updateUIView(_ uiView: StreamSurfaceContainerUIView, context: Context) {
        session.mountStreamSurfaceView(in: uiView)
        updateSurfaceState()
    }

    public static func dismantleUIView(_ uiView: StreamSurfaceContainerUIView, coordinator: Void) {
        // session 强持有视频视图；SwiftUI 只销毁临时容器，不销毁视频层或画中画内容源。
    }

    private func updateSurfaceState() {
        let view = session.streamSurfaceView
        view.updateDisplayConfiguration(session.displayConfiguration)
        view.updateZoomTransform(session.zoomTransform)
        view.updateCursorShape(session.cursorShape)
        view.updatePointerPosition(
            session.pointerPositionInDisplay,
            isVisible: showLocalCursor && (session.displayConfiguration != nil)
        )
    }
}
