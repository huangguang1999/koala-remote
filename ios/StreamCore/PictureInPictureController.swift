import AVFoundation
@preconcurrency import AVKit
import OSLog
import UIKit
import KoalaShared

internal enum PictureInPictureStopReason: String {
    case restore
    case returnedToApp
    case closed
    case system
    case userDisconnect
    case reconnectFailed
    case settingDisabled
}

@MainActor
internal protocol PictureInPictureSessionControlling: AnyObject {
    var isActive: Bool { get }
    var isAutomaticStartAllowed: Bool { get }
    var canStartAutomatically: Bool { get }
    var onWillStart: (() -> Void)? { get set }
    var onDidStart: (() -> Void)? { get set }
    var onDidStop: ((PictureInPictureStopReason) -> Void)? { get set }
    var onRestore: (() -> Void)? { get set }
    var onStartFailure: (() -> Void)? { get set }

    func attach(sampleBufferDisplayLayer: AVSampleBufferDisplayLayer)
    func setAutomaticStartAllowed(_ isAllowed: Bool, stopReason: PictureInPictureStopReason)
    func stop(reason: PictureInPictureStopReason)
}

@MainActor
internal final class StreamPictureInPictureController: NSObject, PictureInPictureSessionControlling {
    private static let logger = Logger(subsystem: KoalaIdentifiers.logSubsystem, category: "PictureInPicture")
    private static var nextControllerSequence = 0

    private var controller: AVPictureInPictureController?
    private weak var sampleBufferDisplayLayer: AVSampleBufferDisplayLayer?
    private var activeObservation: NSKeyValueObservation?
    private var observedStopFallbackTask: Task<Void, Never>?
    private var stopRetryTask: Task<Void, Never>?
    private var controllerSequence = 0
    private var pendingStopReason: PictureInPictureStopReason?
    private var isRestoring = false
    private var isStarting = false
    private var isCreatingController = false
    private var hasFinishedCurrentLifecycle = false
    private var shouldReleaseAfterStop = false

    internal private(set) var isActive = false
    internal private(set) var staleControllerRejectionCountForTesting = 0
    internal private(set) var isAutomaticStartAllowed = false
    internal var canStartAutomatically: Bool {
        isAutomaticStartAllowed && (controller?.isPictureInPicturePossible ?? false)
    }
    internal var onWillStart: (() -> Void)?
    internal var onDidStart: (() -> Void)?
    internal var onDidStop: ((PictureInPictureStopReason) -> Void)?
    internal var onRestore: (() -> Void)?
    internal var onStartFailure: (() -> Void)?

    internal func attach(sampleBufferDisplayLayer: AVSampleBufferDisplayLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if self.sampleBufferDisplayLayer === sampleBufferDisplayLayer {
            createControllerIfNeeded()
            return
        }
        self.sampleBufferDisplayLayer = sampleBufferDisplayLayer
        if let controller,
           controller.contentSource?.sampleBufferDisplayLayer !== sampleBufferDisplayLayer {
            shouldReleaseAfterStop = true
            if isActive || isStarting {
                stop(reason: .system)
                return
            }
            releaseCurrentController()
        }
        createControllerIfNeeded()
    }

    internal func setAutomaticStartAllowed(
        _ isAllowed: Bool,
        stopReason: PictureInPictureStopReason
    ) {
        guard isAutomaticStartAllowed != isAllowed else {
            if isAllowed {
                createControllerIfNeeded()
            } else if (isActive || isStarting), !shouldReleaseAfterStop {
                shouldReleaseAfterStop = true
                stop(reason: stopReason)
            }
            return
        }
        isAutomaticStartAllowed = isAllowed
        Self.logger.notice(
            "auto id=\(self.controllerSequence, privacy: .public) value=\(isAllowed, privacy: .public)"
        )
        if isAllowed {
            createControllerIfNeeded()
            return
        }
        guard let controller else { return }
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        if isActive || isStarting {
            shouldReleaseAfterStop = true
            stop(reason: stopReason)
        } else {
            releaseCurrentController()
        }
    }

    internal func stop(reason: PictureInPictureStopReason) {
        guard let controller, isActive || isStarting else { return }
        if isActive {
            pendingStopReason = reason
        }
        controller.stopPictureInPicture()
        guard isActive else { return }
        scheduleStopRetry(reason: reason, controller: controller)
    }

    private func scheduleStopRetry(
        reason: PictureInPictureStopReason,
        controller: AVPictureInPictureController
    ) {
        stopRetryTask?.cancel()
        stopRetryTask = Task { @MainActor [weak self, weak controller] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled,
                  let self,
                  let controller,
                  self.controller === controller,
                  self.isActive else {
                return
            }
            Self.logger.notice("stopRetry id=\(self.controllerSequence, privacy: .public)")
            self.pendingStopReason = reason
            controller.stopPictureInPicture()
        }
    }

    private func createControllerIfNeeded() {
        guard isAutomaticStartAllowed,
              controller == nil,
              let sampleBufferDisplayLayer,
              AVPictureInPictureController.isPictureInPictureSupported() else {
            return
        }
        Self.nextControllerSequence += 1
        let sequence = Self.nextControllerSequence
        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: sampleBufferDisplayLayer,
            playbackDelegate: self
        )
        isCreatingController = true
        let controller = AVPictureInPictureController(contentSource: contentSource)
        self.controller = controller
        controllerSequence = sequence
        hasFinishedCurrentLifecycle = false
        shouldReleaseAfterStop = false
        pendingStopReason = nil
        isRestoring = false
        isCreatingController = false
        controller.delegate = self
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        Self.logger.notice(
            "create id=\(sequence, privacy: .public) auto=\(self.isAutomaticStartAllowed, privacy: .public)"
        )
        activeObservation = controller.observe(\.isPictureInPictureActive, options: [.old, .new]) {
            [weak self, weak controller] observedController, _ in
            let active = observedController.isPictureInPictureActive
            Task { @MainActor [weak self, weak controller] in
                guard let self, let controller else { return }
                self.handleObservedActiveChange(active, controller: controller)
            }
        }
        controller.invalidatePlaybackState()
    }

    private func releaseCurrentController() {
        guard let controller else { return }
        let sequence = controllerSequence
        observedStopFallbackTask?.cancel()
        observedStopFallbackTask = nil
        stopRetryTask?.cancel()
        stopRetryTask = nil
        activeObservation?.invalidate()
        activeObservation = nil
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        controller.delegate = nil
        self.controller = nil
        controllerSequence = 0
        isActive = false
        isStarting = false
        hasFinishedCurrentLifecycle = true
        shouldReleaseAfterStop = false
        pendingStopReason = nil
        isRestoring = false
        Self.logger.notice(
            "release id=\(sequence, privacy: .public) auto=\(self.isAutomaticStartAllowed, privacy: .public)"
        )
        createControllerIfNeeded()
    }

    private func handleObservedActiveChange(
        _ active: Bool,
        controller: AVPictureInPictureController
    ) {
        guard self.controller === controller else { return }
        Self.logger.notice(
            "kvo id=\(self.controllerSequence, privacy: .public) active=\(active, privacy: .public)"
        )
        guard !active,
              !hasFinishedCurrentLifecycle,
              isActive || isStarting else {
            return
        }
        observedStopFallbackTask?.cancel()
        observedStopFallbackTask = Task { @MainActor [weak self, weak controller] in
            await Task.yield()
            guard !Task.isCancelled,
                  let self,
                  let controller,
                  self.controller === controller,
                  !self.hasFinishedCurrentLifecycle,
                  self.isActive || self.isStarting else {
                return
            }
            let reason = self.pendingStopReason ?? (self.isRestoring ? .restore : .system)
            self.finish(reason: reason, controller: controller)
        }
    }

    private func finish(
        reason: PictureInPictureStopReason,
        controller: AVPictureInPictureController
    ) {
        guard self.controller === controller, !hasFinishedCurrentLifecycle else { return }
        hasFinishedCurrentLifecycle = true
        isActive = false
        isStarting = false
        isRestoring = false
        pendingStopReason = nil
        observedStopFallbackTask?.cancel()
        observedStopFallbackTask = nil
        stopRetryTask?.cancel()
        stopRetryTask = nil
        Self.logger.notice("end id=\(self.controllerSequence, privacy: .public) reason=\(reason.rawValue, privacy: .public)")
        onDidStop?(reason)
        if shouldReleaseAfterStop, self.controller === controller {
            releaseCurrentController()
        }
    }

    private func applicationStateRawValue() -> Int {
        UIApplication.shared.applicationState.rawValue
    }

    @discardableResult
    private func rejectStaleController(
        _ controller: AVPictureInPictureController,
        callback: String
    ) -> Bool {
        if isCreatingController { return false }
        guard self.controller !== controller else { return false }
        staleControllerRejectionCountForTesting += 1
        Self.logger.notice(
            "stale callback=\(callback, privacy: .public) currentID=\(self.controllerSequence, privacy: .public)"
        )
        controller.delegate = nil
        controller.stopPictureInPicture()
        return true
    }
}

extension StreamPictureInPictureController: @preconcurrency AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        guard !rejectStaleController(pictureInPictureController, callback: "willStart") else { return }
        observedStopFallbackTask?.cancel()
        observedStopFallbackTask = nil
        hasFinishedCurrentLifecycle = false
        isStarting = true
        isRestoring = false
        Self.logger.notice(
            "willStart id=\(self.controllerSequence, privacy: .public) auto=\(self.isAutomaticStartAllowed, privacy: .public) state=\(self.applicationStateRawValue(), privacy: .public)"
        )
        onWillStart?()
    }

    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        guard !rejectStaleController(pictureInPictureController, callback: "didStart") else { return }
        isActive = true
        isStarting = false
        hasFinishedCurrentLifecycle = false
        isRestoring = false
        pendingStopReason = nil
        observedStopFallbackTask?.cancel()
        observedStopFallbackTask = nil
        stopRetryTask?.cancel()
        stopRetryTask = nil
        Self.logger.notice(
            "didStart id=\(self.controllerSequence, privacy: .public) auto=\(self.isAutomaticStartAllowed, privacy: .public) state=\(self.applicationStateRawValue(), privacy: .public)"
        )
        onDidStart?()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        guard !rejectStaleController(pictureInPictureController, callback: "failed") else { return }
        isActive = false
        isStarting = false
        pendingStopReason = nil
        observedStopFallbackTask?.cancel()
        observedStopFallbackTask = nil
        stopRetryTask?.cancel()
        stopRetryTask = nil
        let nsError = error as NSError
        Self.logger.notice(
            "startFailed id=\(self.controllerSequence, privacy: .public) code=\(nsError.code, privacy: .public)"
        )
        onStartFailure?()
        if shouldReleaseAfterStop, controller === pictureInPictureController {
            releaseCurrentController()
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        guard !rejectStaleController(pictureInPictureController, callback: "didStop") else { return }
        Self.logger.notice(
            "didStop id=\(self.controllerSequence, privacy: .public) auto=\(self.isAutomaticStartAllowed, privacy: .public) state=\(self.applicationStateRawValue(), privacy: .public)"
        )
        guard !hasFinishedCurrentLifecycle else { return }
        let reason = pendingStopReason
            ?? (isRestoring ? .restore : (UIApplication.shared.applicationState == .background ? .closed : .system))
        finish(reason: reason, controller: pictureInPictureController)
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        guard !rejectStaleController(pictureInPictureController, callback: "restore") else {
            completionHandler(false)
            return
        }
        isRestoring = true
        onRestore?()
        completionHandler(true)
    }
}

extension StreamPictureInPictureController: @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        guard !rejectStaleController(pictureInPictureController, callback: "setPlaying") else { return }
        // 直播始终播放，系统暂停按钮不改变解码、心跳或连接。
    }

    func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        guard !rejectStaleController(pictureInPictureController, callback: "renderSize") else { return }
        // 解码尺寸由 Mac 会话决定，小窗只缩放同一份解码结果。
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        rejectStaleController(pictureInPictureController, callback: "skip")
        completionHandler()
    }

    func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }
}
