import Foundation
import KoalaShared

/// From protocol 10 the Mac reports a macOS authorization prompt (the password dialog of `SecurityAgent`).
/// The phone usually shows the phone-sized virtual display, where the prompt is not visible, so it shows a
/// banner, offers to switch to the display with the prompt, and zooms onto the prompt once it shows that
/// display. Switching uses the normal display source selection, which view-only mode allows as well.
@MainActor
extension KoalaSessionClient {
    /// How long the offer to switch back stays after the prompt closed.
    public nonisolated static let systemAuthorizationPromptReturnOfferSeconds: TimeInterval = 6

    /// The zoom the phone set to show the prompt, while the prompt is open; nil otherwise.
    public var systemAuthorizationPromptZoom: ViewportZoomTransform? {
        systemAuthorizationPromptTracking.appliedZoom
    }

    // MARK: - From the Mac

    internal func applySystemAuthorizationPrompt(_ payload: SystemAuthorizationPromptPayload) {
        let previous = systemAuthorizationPromptTracking.prompt
        if payload.isPresent {
            let isNewPlace = !previous.isPresent || previous.displaySource != payload.displaySource
            if isNewPlace {
                if previous.isPresent {
                    restoreZoomAfterSystemAuthorizationPrompt()
                }
                systemAuthorizationPromptTracking.bannerIdentifier = UUID()
                systemAuthorizationPromptTracking.isWaitingBannerDismissed = false
            }
            systemAuthorizationPromptTracking.prompt = payload
            endSystemAuthorizationPromptReturnOffer(keepsSourceBeforeSwitch: true)
            zoomToSystemAuthorizationPromptIfShown()
        } else {
            guard previous.isPresent else { return }
            systemAuthorizationPromptTracking.prompt = .closed
            restoreZoomAfterSystemAuthorizationPrompt()
            offerReturnAfterSystemAuthorizationPromptIfNeeded()
        }
        refreshSystemAuthorizationPromptBanner()
    }

    // MARK: - Banner buttons

    /// Switches to the display source that shows the prompt. Returns false when there is no prompt, the
    /// phone already shows it, or a switch cannot start now.
    @discardableResult
    public func showSystemAuthorizationPromptDisplay() -> Bool {
        let prompt = systemAuthorizationPromptTracking.prompt
        guard prompt.isPresent,
              currentDisplaySourceTarget != prompt.displaySource,
              systemAuthorizationPromptSwitchTitle(for: prompt) != nil else { return false }
        let sourceBeforeSwitch = currentDisplaySourceTarget
        guard selectDisplaySource(prompt.displaySource) else { return false }
        if systemAuthorizationPromptTracking.sourceBeforeSwitch == nil {
            systemAuthorizationPromptTracking.sourceBeforeSwitch = sourceBeforeSwitch
        }
        refreshSystemAuthorizationPromptBanner()
        return true
    }

    /// Switches back to the display source shown before the user switched to the prompt.
    @discardableResult
    public func returnToDisplaySourceBeforeSystemAuthorizationPrompt() -> Bool {
        guard systemAuthorizationPromptTracking.isOfferingReturn,
              let sourceBeforeSwitch = systemAuthorizationPromptTracking.sourceBeforeSwitch,
              selectDisplaySource(sourceBeforeSwitch) else { return false }
        endSystemAuthorizationPromptReturnOffer(keepsSourceBeforeSwitch: false)
        refreshSystemAuthorizationPromptBanner()
        return true
    }

    /// Hides the banner. A waiting banner comes back when the prompt moves to another display or appears again.
    public func dismissSystemAuthorizationPromptBanner() {
        if systemAuthorizationPromptTracking.isOfferingReturn {
            endSystemAuthorizationPromptReturnOffer(keepsSourceBeforeSwitch: false)
        } else if systemAuthorizationPromptTracking.prompt.isPresent {
            systemAuthorizationPromptTracking.isWaitingBannerDismissed = true
        }
        refreshSystemAuthorizationPromptBanner()
    }

    // MARK: - Session events

    /// A display source switch finished, failed or was confirmed (`isDisplaySourceSwitching` became false).
    internal func systemAuthorizationPromptDisplaySourceSwitchDidEnd() {
        // A completed switch resets the zoom; the zoom set for the prompt on the old source no longer applies.
        if let appliedZoom = systemAuthorizationPromptTracking.appliedZoom, zoomTransform != appliedZoom {
            systemAuthorizationPromptTracking.appliedZoom = nil
            systemAuthorizationPromptTracking.zoomBeforePrompt = nil
        }
        if let sourceBeforeSwitch = systemAuthorizationPromptTracking.sourceBeforeSwitch,
           currentDisplaySourceTarget == sourceBeforeSwitch {
            // Back where the user started: they switched back, or the switch did not happen.
            endSystemAuthorizationPromptReturnOffer(keepsSourceBeforeSwitch: false)
        }
        if systemAuthorizationPromptTracking.prompt.isPresent {
            zoomToSystemAuthorizationPromptIfShown()
        } else {
            offerReturnAfterSystemAuthorizationPromptIfNeeded()
        }
        refreshSystemAuthorizationPromptBanner()
    }

    /// Zooms onto the prompt once the phone shows its display with a known size, once per prompt and display.
    internal func zoomToSystemAuthorizationPromptIfShown() {
        let prompt = systemAuthorizationPromptTracking.prompt
        guard prompt.isPresent,
              systemAuthorizationPromptTracking.appliedZoom == nil,
              !isDisplaySourceSwitching,
              currentDisplaySourceTarget == prompt.displaySource,
              let configuration = displayConfiguration,
              let viewport = pendingViewport,
              let transform = SystemAuthorizationPromptZoom.transform(
                  focusing: prompt.frameInDisplay,
                  displayConfig: configuration,
                  viewSize: CGSize(width: viewport.availableWidthPoints, height: viewport.availableHeightPoints)
              ) else { return }
        systemAuthorizationPromptTracking.zoomBeforePrompt = zoomTransform
        systemAuthorizationPromptTracking.appliedZoom = transform
        zoomTransform = transform
        surfaceView?.updateZoomTransform(transform)
        refreshSystemAuthorizationPromptBanner()
    }

    internal func resetSystemAuthorizationPrompt() {
        systemAuthorizationPromptReturnOfferCancellation?()
        systemAuthorizationPromptReturnOfferCancellation = nil
        systemAuthorizationPromptTracking = SystemAuthorizationPromptTracking()
        if systemAuthorizationPromptBanner != nil {
            systemAuthorizationPromptBanner = nil
        }
    }

    internal func refreshSystemAuthorizationPromptBanner() {
        let tracking = systemAuthorizationPromptTracking
        let prompt = tracking.prompt
        let banner: SystemAuthorizationPromptBanner?
        if prompt.isPresent {
            let waitingText = String(localized: "Mac 正在等你输入密码")
            if tracking.isWaitingBannerDismissed {
                banner = nil
            } else if currentDisplaySourceTarget == prompt.displaySource, !isDisplaySourceSwitching {
                banner = SystemAuthorizationPromptBanner(
                    id: tracking.bannerIdentifier,
                    message: tracking.appliedZoom == nil
                        ? waitingText
                        : String(localized: "Mac 正在等你输入密码，已放大到授权框"),
                    action: .none,
                    actionTitle: nil
                )
            } else if !isDisplaySourceSwitching, let title = systemAuthorizationPromptSwitchTitle(for: prompt) {
                banner = SystemAuthorizationPromptBanner(
                    id: tracking.bannerIdentifier,
                    message: waitingText,
                    action: .showPrompt(prompt.displaySource),
                    actionTitle: title
                )
            } else {
                banner = SystemAuthorizationPromptBanner(
                    id: tracking.bannerIdentifier,
                    message: waitingText,
                    action: .none,
                    actionTitle: nil
                )
            }
        } else if tracking.isOfferingReturn, let sourceBeforeSwitch = tracking.sourceBeforeSwitch {
            banner = SystemAuthorizationPromptBanner(
                id: tracking.bannerIdentifier,
                message: String(localized: "授权框已关闭"),
                action: .returnToPreviousSource(sourceBeforeSwitch),
                actionTitle: String(localized: "切回原来的显示内容")
            )
        } else {
            banner = nil
        }
        if banner != systemAuthorizationPromptBanner {
            systemAuthorizationPromptBanner = banner
        }
    }

    // MARK: - Helpers

    /// The switch button's title, or nil when the phone cannot select that display source.
    private func systemAuthorizationPromptSwitchTitle(for prompt: SystemAuthorizationPromptPayload) -> String? {
        guard activeSessionSupportsDisplaySources else { return nil }
        switch prompt.displaySource {
        case .virtualDisplay:
            return String(localized: "切到手机比例虚拟屏查看")
        case .physicalDisplay(let displayIdentifier):
            guard let display = availablePhysicalDisplays.first(where: { $0.displayIdentifier == displayIdentifier }) else {
                return nil
            }
            if prompt.isOnMainDisplay || display.isMain {
                return String(localized: "切到主屏查看")
            }
            return String(localized: "切到「\(display.name)」查看")
        }
    }

    private func restoreZoomAfterSystemAuthorizationPrompt() {
        let tracking = systemAuthorizationPromptTracking
        systemAuthorizationPromptTracking.appliedZoom = nil
        systemAuthorizationPromptTracking.zoomBeforePrompt = nil
        guard let appliedZoom = tracking.appliedZoom, zoomTransform == appliedZoom else { return }
        let restored = tracking.zoomBeforePrompt ?? .identity
        zoomTransform = restored
        surfaceView?.updateZoomTransform(restored)
    }

    /// After the prompt closed: if the user had switched to it from the banner and the switch is done,
    /// offer to switch back for `systemAuthorizationPromptReturnOfferSeconds`. Never switches back by itself.
    private func offerReturnAfterSystemAuthorizationPromptIfNeeded() {
        guard !systemAuthorizationPromptTracking.prompt.isPresent,
              !systemAuthorizationPromptTracking.isOfferingReturn,
              !isDisplaySourceSwitching,
              let sourceBeforeSwitch = systemAuthorizationPromptTracking.sourceBeforeSwitch else { return }
        guard currentDisplaySourceTarget != sourceBeforeSwitch else {
            systemAuthorizationPromptTracking.sourceBeforeSwitch = nil
            return
        }
        systemAuthorizationPromptTracking.isOfferingReturn = true
        systemAuthorizationPromptTracking.bannerIdentifier = UUID()
        systemAuthorizationPromptReturnOfferCancellation?()
        let identifier = systemAuthorizationPromptTracking.bannerIdentifier
        let expire: @MainActor () -> Void = { [weak self] in
            guard let self,
                  self.systemAuthorizationPromptTracking.isOfferingReturn,
                  self.systemAuthorizationPromptTracking.bannerIdentifier == identifier else { return }
            self.systemAuthorizationPromptReturnOfferCancellation = nil
            self.endSystemAuthorizationPromptReturnOffer(keepsSourceBeforeSwitch: false)
            self.refreshSystemAuthorizationPromptBanner()
        }
        let seconds = Self.systemAuthorizationPromptReturnOfferSeconds
        if let scheduler = systemAuthorizationPromptTimerSchedulerForTesting {
            systemAuthorizationPromptReturnOfferCancellation = scheduler(seconds, expire)
        } else {
            let task = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                expire()
            }
            systemAuthorizationPromptReturnOfferCancellation = { task.cancel() }
        }
    }

    private func endSystemAuthorizationPromptReturnOffer(keepsSourceBeforeSwitch: Bool) {
        systemAuthorizationPromptReturnOfferCancellation?()
        systemAuthorizationPromptReturnOfferCancellation = nil
        systemAuthorizationPromptTracking.isOfferingReturn = false
        if !keepsSourceBeforeSwitch {
            systemAuthorizationPromptTracking.sourceBeforeSwitch = nil
        }
    }
}
