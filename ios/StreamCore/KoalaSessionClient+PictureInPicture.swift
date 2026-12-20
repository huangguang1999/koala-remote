import Foundation
import UIKit
import KoalaShared

@MainActor
extension KoalaSessionClient {
    internal func setupPictureInPictureCallbacks() {
        pictureInPictureSession.onWillStart = { [weak self] in
            self?.handlePictureInPictureWillStart()
        }
        pictureInPictureSession.onDidStart = { [weak self] in
            self?.handlePictureInPictureDidStart()
        }
        pictureInPictureSession.onDidStop = { [weak self] reason in
            self?.handlePictureInPictureDidStop(reason: reason)
        }
        pictureInPictureSession.onRestore = { [weak self] in
            self?.isRestoringFromPictureInPicture = true
        }
        pictureInPictureSession.onStartFailure = { [weak self] in
            self?.handlePictureInPictureStartFailure()
        }
    }

    internal func setPictureInPictureDisplayableContent(
        _ isAvailable: Bool,
        stopReason: PictureInPictureStopReason = .system
    ) {
        hasPictureInPictureDisplayableContent = isAvailable
        updatePictureInPictureAutomaticStartAvailability(stopReason: stopReason)
    }

    internal func updatePictureInPictureAutomaticStartAvailability(
        stopReason: PictureInPictureStopReason = .system
    ) {
        pictureInPictureSession.setAutomaticStartAllowed(
            isBackgroundPictureInPictureEnabled && hasPictureInPictureDisplayableContent,
            stopReason: stopReason
        )
    }

    internal func handleDidEnterBackground() {
        if !isAppInBackground {
            didApplyLegacyBackgroundFlow = false
        }
        isAppInBackground = true
        displayLink?.invalidate()
        displayLink = nil
        hasPendingPointerMove = false
        pendingPointerModifiers = []
        isPointerDragging = false

        if isBackgroundPictureInPictureEnabled {
            MacAudioSessionPreparer.prepareForPictureInPicture()
        }
        guard isBackgroundPictureInPictureEnabled,
              hasPictureInPictureDisplayableContent else {
            performLegacyBackgroundSessionFlow()
            return
        }
        if pictureInPictureSession.isActive {
            updateMacAudioRequestAndPlayback()
            resumeReconnectForPictureInPictureIfNeeded()
            return
        }
        if isPictureInPictureStarting {
            isAwaitingAutomaticPictureInPictureStart = true
            schedulePictureInPictureStartTimeout(after: pictureInPictureWillStartTimeoutSeconds)
            return
        }
        guard pictureInPictureSession.canStartAutomatically else {
            performLegacyBackgroundSessionFlow()
            return
        }

        // 未收到 willStart 前使用短超时；willStart 后由启动兜底超时接管。
        isAwaitingAutomaticPictureInPictureStart = true
        isPictureInPictureStarting = false
        schedulePictureInPictureStartTimeout(after: pictureInPictureInitialStartTimeoutSeconds)
    }

    private func schedulePictureInPictureStartTimeout(after seconds: TimeInterval) {
        pictureInPictureStartTimeoutTask?.cancel()
        pictureInPictureStartTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled,
                  let self,
                  self.isAwaitingAutomaticPictureInPictureStart,
                  self.isAppInBackground,
                  !self.pictureInPictureSession.isActive else {
                return
            }
            self.performLegacyBackgroundSessionFlow()
            self.pictureInPictureSession.stop(reason: .system)
        }
    }

    internal func resetPictureInPictureStartWait() {
        isAwaitingAutomaticPictureInPictureStart = false
        isPictureInPictureStarting = false
        pictureInPictureStartTimeoutTask?.cancel()
        pictureInPictureStartTimeoutTask = nil
    }

    private func handlePictureInPictureWillStart() {
        isPictureInPictureStarting = true
        guard isAppInBackground else { return }
        guard isBackgroundPictureInPictureEnabled,
              hasPictureInPictureDisplayableContent,
              !didApplyLegacyBackgroundFlow else {
            pictureInPictureSession.stop(reason: .system)
            return
        }
        isAwaitingAutomaticPictureInPictureStart = true
        schedulePictureInPictureStartTimeout(after: pictureInPictureWillStartTimeoutSeconds)
    }

    private var unexpectedPictureInPictureStartStopReason: PictureInPictureStopReason? {
        if !isBackgroundPictureInPictureEnabled { return .settingDisabled }
        if isUserInitiatedDisconnect { return .userDisconnect }
        if !hasPictureInPictureDisplayableContent { return .system }
        if didApplyLegacyBackgroundFlow { return .system }
        return nil
    }

    private func handlePictureInPictureDidStart() {
        resetPictureInPictureStartWait()
        // didStart 不是还原信号；前台或回主屏途中到达都不主动停止。异常状态延后到回调外处理。
        guard unexpectedPictureInPictureStartStopReason == nil else {
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      let reason = self.unexpectedPictureInPictureStartStopReason else {
                    return
                }
                self.pictureInPictureSession.stop(reason: reason)
            }
            return
        }
        updateMacAudioRequestAndPlayback()
        resumeReconnectForPictureInPictureIfNeeded()
    }

    private func handlePictureInPictureStartFailure() {
        resetPictureInPictureStartWait()
        if isAppInBackground {
            performLegacyBackgroundSessionFlow()
        }
    }

    private func handlePictureInPictureDidStop(reason: PictureInPictureStopReason) {
        resetPictureInPictureStartWait()
        let wasRestoring = isRestoringFromPictureInPicture || reason == .restore || reason == .returnedToApp
        isRestoringFromPictureInPicture = false
        updateMacAudioRequestAndPlayback()
        if isAppInBackground && !wasRestoring {
            performLegacyBackgroundSessionFlow()
        }
    }

    private func resumeReconnectForPictureInPictureIfNeeded() {
        guard pictureInPictureSession.isActive,
              isAppInBackground,
              reconnectTask == nil,
              !isConnectAttemptInFlight else {
            return
        }
        if case .reconnecting(let reason) = connectionState {
            scheduleAutoReconnectIfPossible(reason: reason)
        } else if isLANBackoffReconnectActive,
                  let credentials = recentDirectConnectCredentials {
            scheduleLANBackoffReconnect(credentials: credentials)
        }
    }

    internal func performLegacyBackgroundSessionFlow() {
        guard !didApplyLegacyBackgroundFlow else { return }
        didApplyLegacyBackgroundFlow = true
        isAwaitingAutomaticPictureInPictureStart = false
        isPictureInPictureStarting = false
        pictureInPictureStartTimeoutTask?.cancel()
        pictureInPictureStartTimeoutTask = nil
        legacyBackgroundFlowCountForTesting += 1
        if localDisplaySourceDisconnectReason != .screenLocked {
            localDisplaySourceDisconnectReason = .appBackground
        }
        updateMacAudioRequestAndPlayback()
        fileTransferController.interruptActiveTransfers(reason: String(localized: "App 切到后台导致传输中断"))
        reconnectTask?.cancel()
        reconnectTask = nil
        networkTransitionLivenessTask?.cancel()
        networkTransitionLivenessTask = nil
        if isSilentBackoffAttemptInFlight && !connectionState.isConnected {
            isSilentBackoffAttemptInFlight = false
            cancelAuthenticationTimeout()
            cancelActiveRaceAndCandidateLegs(invalidateAttempt: true)
            closeActiveChannelOnly()
        }
    }
}
