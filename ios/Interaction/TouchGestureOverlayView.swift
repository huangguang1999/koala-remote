import SwiftUI
import UIKit
import QuartzCore
import KoalaShared

/// Custom gesture overlay view that opts out of iOS system three-finger editing gestures
/// (undo/redo swipe and copy/paste pinch) so three-finger desktop swipes are never hijacked.
public final class TouchGestureOverlayUIView: UIView {
    public override var editingInteractionConfiguration: UIEditingInteractionConfiguration {
        .none
    }
}

/// Pure classifier for three-finger desktop swipe gestures (Switch Space / Mission Control / App Exposé).
///
/// Direction semantics match a Mac trackpad:
/// - Swipe left (`dx < 0`)  -> `.nextSpace` (desktop on the right)
/// - Swipe right (`dx > 0`) -> `.previousSpace` (desktop on the left)
/// - Swipe up (`dy < 0`)    -> `.missionControl`
/// - Swipe down (`dy > 0`)  -> `.applicationExpose`
public enum DesktopSwipeGestureClassifier {
    /// Minimum primary-axis travel (in points) for a normal-speed three-finger swipe.
    public static let minimumTranslation: CGFloat = 60.0
    /// Minimum primary-axis travel (in points) for a quick flick backed by high velocity.
    public static let minimumFlickTranslation: CGFloat = 40.0
    /// Minimum primary-axis speed (in points/second) required to qualify as a quick flick.
    public static let minimumFlickVelocity: CGFloat = 550.0
    /// Primary-axis displacement must be at least this multiple of secondary-axis displacement.
    public static let minimumAxisDominanceRatio: CGFloat = 1.5
    /// Opposing velocity (in points/second) above which the swipe is treated as reversed/aborted.
    public static let maximumOpposingVelocity: CGFloat = 150.0

    public static func classify(
        translation: CGPoint,
        velocity: CGPoint
    ) -> DesktopSwipeDirection? {
        guard translation.x.isFinite, translation.y.isFinite,
              velocity.x.isFinite, velocity.y.isFinite else {
            return nil
        }

        let absX = abs(translation.x)
        let absY = abs(translation.y)
        let isHorizontal = absX >= absY

        let primaryTranslation = isHorizontal ? translation.x : translation.y
        let primaryAbs = isHorizontal ? absX : absY
        let secondaryAbs = isHorizontal ? absY : absX
        let primaryVelocity = isHorizontal ? velocity.x : velocity.y
        let secondaryVelocityAbs = abs(isHorizontal ? velocity.y : velocity.x)

        // Reject diagonal gestures unless the primary axis clearly dominates the secondary axis.
        guard primaryAbs > 0, primaryAbs >= secondaryAbs * minimumAxisDominanceRatio else {
            return nil
        }

        // Reject if the user actively reversed direction along the primary axis before triggering.
        if primaryTranslation * primaryVelocity < 0 && abs(primaryVelocity) >= maximumOpposingVelocity {
            return nil
        }

        let meetsStandardDistance = primaryAbs >= minimumTranslation
        let meetsFastFlick =
            primaryAbs >= minimumFlickTranslation &&
            abs(primaryVelocity) >= minimumFlickVelocity &&
            primaryTranslation * primaryVelocity > 0 &&
            abs(primaryVelocity) >= secondaryVelocityAbs * minimumAxisDominanceRatio

        guard meetsStandardDistance || meetsFastFlick else {
            return nil
        }

        if isHorizontal {
            return primaryTranslation < 0 ? .nextSpace : .previousSpace
        } else {
            return primaryTranslation < 0 ? .missionControl : .applicationExpose
        }
    }
}

/// 单步惯性滚动推进的输出结果。
public enum MomentumScrollStepResult: Equatable, Sendable {
    /// 继续滚动：返回本帧位移（pt）及对应的 `momentumPhase`（首帧 `.began`，后续 `.changed`）。
    case scroll(deltaX: Double, deltaY: Double, momentumPhase: KoalaShared.ScrollPhase)
    /// 惯性结束：速度幅值已低于停止阈值，调用方应发送 `(0, 0)` 与 `momentumPhase: .ended` 并停止定时器。
    case ended
}

/// 按真实帧间隔（`deltaTimeSeconds`）推进的纯值类型惯性滚动积分器。
///
/// 离散误差与积分公式说明：
/// 1. 内部速度 `velocityPerReferenceFrame` 沿用「每 1/60 秒基准帧的位移（pt）」表示，初始值为 `velocityPointsPerSecond / 60`。
///    记基准帧率 `F = 60 Hz`、单基准帧衰减系数 `r = 0.935`、归一化帧步长 `u = clampedDeltaTimeSeconds * F`。
/// 2. 旧版 60 Hz 按次算法（每帧先发当前速度 `v`，再乘以 `r`）运行 `N` 步的总位移为等比级数：
///    `S_60 = v_0 * (1 - r^N) / (1 - r)`。
/// 3. 若改为 ProMotion 120 Hz（`u = 0.5`）且直接用朴素欧拉「先发 `v * u` 再衰减 `v <- v * r^u`」，
///    单步系数比值 `0.5 * (1 - r) / (1 - r^0.5) ≈ 0.9835`，会在 120 Hz 下产生约 `-1.65%` 的系统性位移缩短误差。
/// 4. 因此本积分器对每步 `u` 采用衰减等比级数的精确分段积分：
///    - 衰减因子：`decayFactor = r^u`
///    - 本步输出位移：`delta = v * (1 - r^u) / (1 - r)`
///    - 衰减后速度：`v_next = v * r^u`
///    当 `dt == 1/60 s`（`u == 1`）时，`(1 - r^1) / (1 - r) == 1`，逐步位移、步数与停止时刻与旧算法完全一致；
///    对任意帧间隔序列（60 Hz、120 Hz 或 60/120 Hz 交替抖动），各步位移严格裂项相消为 `v_0 * (1 - r^(sum u_i)) / (1 - r)`，
///    消除了刷新率切换造成的系统误差（仅在最终跨过停止阈值 `0.45` 时存在至多半个 60 Hz 帧的边界离散差异）。
public struct MomentumScrollIntegrator: Equatable, Sendable {
    /// 启动惯性滚动的最低松手合速度（pt/s）。
    public static let minimumStartSpeedPointsPerSecond: Double = 110.0
    /// 基准刷新率（Hz），用于保持原有 60 Hz 速度单位与衰减系数语义。
    public static let referenceFrameRateHertz: Double = 60.0
    /// 每 1/60 秒基准帧的速度衰减系数。
    public static let decayFactorPerReferenceFrame: Double = 0.935
    /// 停止惯性滚动的速度幅值阈值（单位：pt / (1/60 秒)）。
    public static let stopSpeedThresholdPerReferenceFrame: Double = 0.45
    /// 单步帧间隔下限（1/240 秒）。
    public static let minimumDeltaTimeSeconds: Double = 1.0 / 240.0
    /// 单步帧间隔上限（1/30 秒），防止卡顿后单次位移跳变过大。
    public static let maximumDeltaTimeSeconds: Double = 1.0 / 30.0

    /// 当前内部速度 X 分量（单位：每 1/60 秒基准帧的位移 pt）。
    public private(set) var velocityPerReferenceFrameX: Double
    /// 当前内部速度 Y 分量（单位：每 1/60 秒基准帧的位移 pt）。
    public private(set) var velocityPerReferenceFrameY: Double
    /// 下一帧是否为惯性首帧（用于发出 `.began`）。
    public private(set) var isFirstTick: Bool = true
    /// 惯性是否已停止。
    public private(set) var hasEnded: Bool = false

    /// 判断给定松手速度（pt/s）是否达到启动惯性滚动的阈值（`>= 110 pt/s`）。
    public static func shouldStart(velocityPointsPerSecond: CGPoint) -> Bool {
        let velocityX = Double(velocityPointsPerSecond.x)
        let velocityY = Double(velocityPointsPerSecond.y)
        guard velocityX.isFinite, velocityY.isFinite else { return false }
        return hypot(velocityX, velocityY) >= minimumStartSpeedPointsPerSecond
    }

    /// 将原始帧间隔夹在 `[1/240, 1/30]` 秒之间；非有限值回退到 `1/60` 秒。
    public static func clampedDeltaTimeSeconds(_ rawDeltaTimeSeconds: Double) -> Double {
        guard rawDeltaTimeSeconds.isFinite else {
            return 1.0 / referenceFrameRateHertz
        }
        return min(maximumDeltaTimeSeconds, max(minimumDeltaTimeSeconds, rawDeltaTimeSeconds))
    }

    /// 从 `CADisplayLink` 的时间戳解析本帧步长（秒）：
    /// 有上一帧时间戳时取 `currentTimestamp - previousTimestamp`，首帧取 `targetTimestamp - currentTimestamp`，
    /// 并统一夹在 `[1/240, 1/30]` 秒范围内。
    public static func resolvedDeltaTimeSeconds(
        currentTimestamp: CFTimeInterval,
        targetTimestamp: CFTimeInterval,
        previousTimestamp: CFTimeInterval?
    ) -> Double {
        let rawDeltaTime: Double
        if let previous = previousTimestamp {
            rawDeltaTime = currentTimestamp - previous
        } else {
            rawDeltaTime = targetTimestamp - currentTimestamp
        }
        return clampedDeltaTimeSeconds(rawDeltaTime)
    }

    /// 若松手速度达到启动阈值则初始化积分器，否则返回 `nil`。
    public init?(velocityPointsPerSecond: CGPoint) {
        guard Self.shouldStart(velocityPointsPerSecond: velocityPointsPerSecond) else {
            return nil
        }
        self.velocityPerReferenceFrameX = Double(velocityPointsPerSecond.x) / Self.referenceFrameRateHertz
        self.velocityPerReferenceFrameY = Double(velocityPointsPerSecond.y) / Self.referenceFrameRateHertz
    }

    /// 当前速度幅值（单位：pt / (1/60 秒)）。
    public var currentSpeedPerReferenceFrame: Double {
        hypot(velocityPerReferenceFrameX, velocityPerReferenceFrameY)
    }

    /// 推进 `deltaTimeSeconds` 秒，返回本帧应发送的位移或结束信号。
    public mutating func step(deltaTimeSeconds: Double) -> MomentumScrollStepResult {
        if hasEnded {
            return .ended
        }
        if currentSpeedPerReferenceFrame < Self.stopSpeedThresholdPerReferenceFrame {
            hasEnded = true
            velocityPerReferenceFrameX = 0
            velocityPerReferenceFrameY = 0
            return .ended
        }

        let clampedDeltaTime = Self.clampedDeltaTimeSeconds(deltaTimeSeconds)
        let normalizedReferenceFrames = clampedDeltaTime * Self.referenceFrameRateHertz
        let decayFactor = pow(Self.decayFactorPerReferenceFrame, normalizedReferenceFrames)
        let displacementScale = (1.0 - decayFactor) / (1.0 - Self.decayFactorPerReferenceFrame)

        let deltaX = velocityPerReferenceFrameX * displacementScale
        let deltaY = velocityPerReferenceFrameY * displacementScale

        let momentumPhase: KoalaShared.ScrollPhase = isFirstTick ? .began : .changed
        isFirstTick = false

        velocityPerReferenceFrameX *= decayFactor
        velocityPerReferenceFrameY *= decayFactor

        return .scroll(deltaX: deltaX, deltaY: deltaY, momentumPhase: momentumPhase)
    }
}

/// Full touch & trackpad gesture engine consuming `StreamCore` (`KoalaSessionClient`).
public struct TouchGestureOverlayRepresentable: UIViewRepresentable {
    @ObservedObject public var session: KoalaSessionClient
    @Binding public var areControlsHidden: Bool
    @Binding public var isLocalZoomModeActive: Bool
    @Binding public var modifierState: OneShotModifierBarState

    public init(
        session: KoalaSessionClient,
        areControlsHidden: Binding<Bool>,
        isLocalZoomModeActive: Binding<Bool>,
        modifierState: Binding<OneShotModifierBarState>
    ) {
        self.session = session
        self._areControlsHidden = areControlsHidden
        self._isLocalZoomModeActive = isLocalZoomModeActive
        self._modifierState = modifierState
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(
            session: session,
            areControlsHidden: $areControlsHidden,
            isLocalZoomModeActive: $isLocalZoomModeActive,
            modifierState: $modifierState
        )
    }

    public func makeUIView(context: Context) -> TouchGestureOverlayUIView {
        let view = TouchGestureOverlayUIView(frame: .zero)
        // Minimal non-zero alpha guarantees UIKit/UIHostingController and idb HID touches always hit this overlay
        view.backgroundColor = UIColor(white: 1.0, alpha: 0.002)
        view.isUserInteractionEnabled = true
        view.isMultipleTouchEnabled = true

        context.coordinator.installRecognizers(on: view)
        return view
    }

    public func updateUIView(_ uiView: TouchGestureOverlayUIView, context: Context) {
        context.coordinator.bindSessionIfNeeded(session)
        context.coordinator.areControlsHidden = $areControlsHidden
        context.coordinator.isLocalZoomModeActive = $isLocalZoomModeActive
        context.coordinator.modifierState = $modifierState
        context.coordinator.syncViewOnlyModeRecognizers()
    }

    @MainActor
    public final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var session: KoalaSessionClient
        var areControlsHidden: Binding<Bool>
        var isLocalZoomModeActive: Binding<Bool>
        var modifierState: Binding<OneShotModifierBarState>

        private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
        private let mediumHaptic = UIImpactFeedbackGenerator(style: .medium)

        private weak var observedSession: KoalaSessionClient?
        private weak var attachedView: UIView?
        private var singleTapRecognizer: UITapGestureRecognizer?
        private var singleDoubleTapRecognizer: UITapGestureRecognizer?
        private var twoFingerTapRecognizer: UITapGestureRecognizer?
        private var threeFingerTapRecognizer: UITapGestureRecognizer?
        private var threeFingerDoubleTapRecognizer: UITapGestureRecognizer?
        private var fourFingerTapRecognizer: UITapGestureRecognizer?
        private var singleFingerPanRecognizer: UIPanGestureRecognizer?
        private var twoFingerPanRecognizer: UIPanGestureRecognizer?
        private var threeFingerPanRecognizer: UIPanGestureRecognizer?
        private var pinchRecognizer: UIPinchGestureRecognizer?
        private var longPressRecognizer: UILongPressGestureRecognizer?

        // Pan & drag tracking
        private var lastSinglePanTranslation: CGPoint = .zero
        /// Where the finger first touched for the current direct-touch scroll. Every scroll event of the
        /// gesture (and its momentum) is aimed here, so the Mac cursor stays put like on a real trackpad
        /// instead of sweeping across buttons and handing the scroll to a different view mid-gesture.
        private var singlePanScrollAnchor: CGPoint = .zero
        private var singlePanIgnoredInLetterbox: Bool = false
        private var lastTwoFingerPanTranslation: CGPoint = .zero
        private var didTriggerCurrentThreeFingerSwipe: Bool = false
        private var longPressStartPoint: CGPoint = .zero
        private var lastLongPressPoint: CGPoint = .zero
        private var longPressDidEnterDrag: Bool = false
        private var longPressIgnoredInLetterbox: Bool = false
        private var pinchBaseScale: CGFloat = 1.0

        // Client-side momentum inertia scrolling
        private var momentumDisplayLink: CADisplayLink?
        private var momentumIntegrator: MomentumScrollIntegrator?
        private var momentumAnchorViewPoint: CGPoint = .zero
        private var lastMomentumTickTimestamp: CFTimeInterval?
        private var isCancellingForDisplaySourceChange = false
        private var isCancellingForViewOnlyTransition = false
        internal var viewOnlyTouchNoticeTimeProviderForTesting: (() -> TimeInterval)?

        private var isCancellingActiveGestures: Bool {
            isCancellingForDisplaySourceChange || isCancellingForViewOnlyTransition
        }

        init(
            session: KoalaSessionClient,
            areControlsHidden: Binding<Bool>,
            isLocalZoomModeActive: Binding<Bool>,
            modifierState: Binding<OneShotModifierBarState>
        ) {
            self.session = session
            self.areControlsHidden = areControlsHidden
            self.isLocalZoomModeActive = isLocalZoomModeActive
            self.modifierState = modifierState
            super.init()
            lightHaptic.prepare()
            mediumHaptic.prepare()
            bindSessionIfNeeded(session)
        }

        func bindSessionIfNeeded(_ newSession: KoalaSessionClient) {
            self.session = newSession
            guard observedSession !== newSession else { return }
            observedSession = newSession
            newSession.registerDisplaySourceInteractionResetHandler { [weak self] in
                self?.prepareForDisplaySourceChange()
            }
            newSession.registerViewOnlyModeObserver(owner: self) { [weak self] isViewOnly in
                self?.handleViewOnlyModeChanged(isViewOnly)
            }
        }

        deinit {
            momentumDisplayLink?.invalidate()
        }

        func installRecognizers(on view: UIView) {
            self.attachedView = view

            // 1. Four-finger tap -> show/hide safe-area control bars
            let fourTap = UITapGestureRecognizer(target: self, action: #selector(handleFourFingerTap(_:)))
            fourTap.numberOfTouchesRequired = 4
            fourTap.numberOfTapsRequired = 1
            fourTap.delegate = self
            view.addGestureRecognizer(fourTap)
            self.fourFingerTapRecognizer = fourTap

            // 2. Three-finger pan -> switch Space / Mission Control / App Exposé (fires once per gesture in both modes)
            let threePan = UIPanGestureRecognizer(target: self, action: #selector(handleThreeFingerPan(_:)))
            threePan.minimumNumberOfTouches = 3
            threePan.maximumNumberOfTouches = 3
            threePan.delegate = self
            view.addGestureRecognizer(threePan)
            self.threeFingerPanRecognizer = threePan

            // 3. Three-finger double-tap -> toggle local zoom mode (2.0x <-> 1.0x)
            let threeDoubleTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerDoubleTap(_:)))
            threeDoubleTap.numberOfTouchesRequired = 3
            threeDoubleTap.numberOfTapsRequired = 2
            threeDoubleTap.require(toFail: threePan)
            threeDoubleTap.delegate = self
            view.addGestureRecognizer(threeDoubleTap)
            self.threeFingerDoubleTapRecognizer = threeDoubleTap

            // 4. Three-finger single-tap -> middle click
            let threeSingleTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerSingleTap(_:)))
            threeSingleTap.numberOfTouchesRequired = 3
            threeSingleTap.numberOfTapsRequired = 1
            threeSingleTap.require(toFail: threeDoubleTap)
            threeSingleTap.require(toFail: threePan)
            threeSingleTap.delegate = self
            view.addGestureRecognizer(threeSingleTap)
            self.threeFingerTapRecognizer = threeSingleTap

            // 4. Two-finger single-tap -> right click
            let twoSingleTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerSingleTap(_:)))
            twoSingleTap.numberOfTouchesRequired = 2
            twoSingleTap.numberOfTapsRequired = 1
            twoSingleTap.delegate = self
            view.addGestureRecognizer(twoSingleTap)
            self.twoFingerTapRecognizer = twoSingleTap

            // 5. Single-finger tap -> immediate left click (Mac InputInjector computes double/triple clickState with zero wait)
            let oneTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
            oneTap.numberOfTouchesRequired = 1
            oneTap.numberOfTapsRequired = 1
            oneTap.delegate = self
            view.addGestureRecognizer(oneTap)
            self.singleTapRecognizer = oneTap

            // 6. Long press -> hold & move = drag; hold & release without moving = right click
            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPress.numberOfTouchesRequired = 1
            longPress.minimumPressDuration = 0.36
            longPress.allowableMovement = 12
            longPress.delegate = self
            view.addGestureRecognizer(longPress)
            self.longPressRecognizer = longPress

            // 7. Single-finger pan -> zero-latency pointer move (Trackpad) or scroll with inertia (Direct Touch)
            let onePan = UIPanGestureRecognizer(target: self, action: #selector(handleSingleFingerPan(_:)))
            onePan.minimumNumberOfTouches = 1
            onePan.maximumNumberOfTouches = 1
            onePan.delegate = self
            view.addGestureRecognizer(onePan)
            self.singleFingerPanRecognizer = onePan

            // 8. Two-finger pan -> scroll with inertia (Trackpad) or local pan when zoomed (Direct Touch / Local Zoom)
            let twoPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
            twoPan.minimumNumberOfTouches = 2
            twoPan.maximumNumberOfTouches = 2
            twoPan.delegate = self
            view.addGestureRecognizer(twoPan)
            self.twoFingerPanRecognizer = twoPan

            // 9. Two-finger pinch -> local zoom resize (never alters Mac display resolution)
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            pinch.delegate = self
            view.addGestureRecognizer(pinch)
            self.pinchRecognizer = pinch

            // 10. Single-finger double-tap -> view-only local zoom toggle (2.0x <-> 1.0x).
            // Kept detached and disabled outside view-only mode so single-tap never waits for double-tap failure.
            let oneDoubleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleFingerDoubleTap(_:)))
            oneDoubleTap.numberOfTouchesRequired = 1
            oneDoubleTap.numberOfTapsRequired = 2
            oneDoubleTap.delegate = self
            oneDoubleTap.isEnabled = session.isViewOnlyModeEnabled
            self.singleDoubleTapRecognizer = oneDoubleTap
            if session.isViewOnlyModeEnabled {
                view.addGestureRecognizer(oneDoubleTap)
            }
        }

        internal func syncViewOnlyModeRecognizers() {
            guard let view = attachedView, let oneDoubleTap = singleDoubleTapRecognizer else { return }
            if session.isViewOnlyModeEnabled {
                if oneDoubleTap.view !== view {
                    view.addGestureRecognizer(oneDoubleTap)
                }
                oneDoubleTap.isEnabled = true
            } else {
                oneDoubleTap.isEnabled = false
                if oneDoubleTap.view === view {
                    view.removeGestureRecognizer(oneDoubleTap)
                }
            }
        }

        // MARK: - UIGestureRecognizerDelegate

        public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if session.isDisplaySourceInputBlocked { return false }
            if gestureRecognizer === singleDoubleTapRecognizer {
                return session.isViewOnlyModeEnabled
            }
            if session.isViewOnlyModeEnabled && gestureRecognizer === longPressRecognizer {
                return false
            }
            if gestureRecognizer === singleFingerPanRecognizer {
                if let lp = longPressRecognizer, lp.state == .began || lp.state == .changed {
                    return false
                }
            }
            if gestureRecognizer === pinchRecognizer, gestureRecognizer.numberOfTouches > 2 {
                return false
            }
            return true
        }

        public func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            let isPinchAndTwoPan =
                (gestureRecognizer === pinchRecognizer && otherGestureRecognizer === twoFingerPanRecognizer) ||
                (gestureRecognizer === twoFingerPanRecognizer && otherGestureRecognizer === pinchRecognizer)
            if isPinchAndTwoPan {
                return session.isViewOnlyModeEnabled || session.interactionMode == .directTouch || isLocalZoomModeActive.wrappedValue
            }
            return false
        }

        public func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if gestureRecognizer === singleTapRecognizer && otherGestureRecognizer === singleDoubleTapRecognizer {
                return session.isViewOnlyModeEnabled
            }
            return false
        }

        // MARK: - Gesture Handlers

        @objc private func handleFourFingerTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            processFourFingerTap()
        }

        internal func processFourFingerTap() {
            guard !isCancellingActiveGestures else { return }
            stopMomentumScrollIfNeeded()
            lightHaptic.impactOccurred()
            withAnimation(.easeInOut(duration: 0.18)) {
                areControlsHidden.wrappedValue.toggle()
            }
        }

        @objc private func handleThreeFingerDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let view = recognizer.view else { return }
            processThreeFingerDoubleTap(at: recognizer.location(in: view), in: view.bounds.size)
        }

        internal func processThreeFingerDoubleTap(at focusPt: CGPoint, in viewSize: CGSize) {
            guard !isCancellingActiveGestures else { return }
            stopMomentumScrollIfNeeded()
            mediumHaptic.impactOccurred()

            if isLocalZoomModeActive.wrappedValue || session.zoomTransform.scale > 1.02 {
                isLocalZoomModeActive.wrappedValue = false
                applyZoom(.identity)
            } else {
                isLocalZoomModeActive.wrappedValue = true
                let center = CGPoint(x: viewSize.width / 2.0, y: viewSize.height / 2.0)
                let rawOffset = CGPoint(
                    x: (center.x - focusPt.x) * 1.0,
                    y: (center.y - focusPt.y) * 1.0
                )
                let clamped = Self.clampZoomTransform(
                    ViewportZoomTransform(scale: 2.0, offset: rawOffset),
                    in: viewSize
                )
                applyZoom(clamped)
            }
        }

        @objc private func handleSingleFingerDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let view = recognizer.view else { return }
            processSingleFingerDoubleTap(at: recognizer.location(in: view), in: view.bounds.size)
        }

        internal func processSingleFingerDoubleTap(at focusPt: CGPoint, in viewSize: CGSize) {
            guard !isCancellingActiveGestures,
                  !session.isDisplaySourceInputBlocked,
                  session.isViewOnlyModeEnabled else { return }
            stopMomentumScrollIfNeeded()
            mediumHaptic.impactOccurred()

            if session.zoomTransform.isZoomed {
                isLocalZoomModeActive.wrappedValue = false
                applyZoom(.identity)
            } else {
                isLocalZoomModeActive.wrappedValue = true
                let center = CGPoint(x: viewSize.width / 2.0, y: viewSize.height / 2.0)
                let rawOffset = CGPoint(
                    x: (center.x - focusPt.x) * 1.0,
                    y: (center.y - focusPt.y) * 1.0
                )
                let clamped = Self.clampZoomTransform(
                    ViewportZoomTransform(scale: 2.0, offset: rawOffset),
                    in: viewSize
                )
                applyZoom(clamped)
            }
        }

        @objc private func handleThreeFingerSingleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let view = recognizer.view else { return }
            processThreeFingerSingleTap(at: recognizer.location(in: view), in: view.bounds.size)
        }

        internal func processThreeFingerSingleTap(at location: CGPoint, in viewSize: CGSize) {
            guard !isCancellingActiveGestures, !session.isDisplaySourceInputBlocked else { return }
            stopMomentumScrollIfNeeded()
            guard !session.isViewOnlyModeEnabled else { return }
            if session.interactionMode == .directTouch {
                guard session.isViewPointInsideVideoContent(location, in: viewSize) else { return }
                lightHaptic.impactOccurred()
                let mods = consumeOneShotModifiers()
                session.clickAtViewPoint(location, in: viewSize, button: .middle, modifiers: mods)
            } else {
                lightHaptic.impactOccurred()
                let mods = consumeOneShotModifiers()
                session.clickAtCurrentPointer(button: .middle, modifiers: mods)
            }
        }

        @objc private func handleTwoFingerSingleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let view = recognizer.view else { return }
            processTwoFingerSingleTap(at: recognizer.location(in: view), in: view.bounds.size)
        }

        internal func processTwoFingerSingleTap(at location: CGPoint, in viewSize: CGSize) {
            guard !isCancellingActiveGestures, !session.isDisplaySourceInputBlocked else { return }
            stopMomentumScrollIfNeeded()
            guard !session.isViewOnlyModeEnabled else { return }
            if session.interactionMode == .directTouch {
                guard session.isViewPointInsideVideoContent(location, in: viewSize) else { return }
                lightHaptic.impactOccurred()
                let mods = consumeOneShotModifiers()
                session.clickAtViewPoint(location, in: viewSize, button: .right, modifiers: mods)
            } else {
                lightHaptic.impactOccurred()
                let mods = consumeOneShotModifiers()
                session.clickAtCurrentPointer(button: .right, modifiers: mods)
            }
        }

        @objc private func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let view = recognizer.view else { return }
            processSingleTap(at: recognizer.location(in: view), in: view.bounds.size)
        }

        internal func processSingleTap(at location: CGPoint, in viewSize: CGSize) {
            guard !isCancellingActiveGestures, !session.isDisplaySourceInputBlocked else { return }
            stopMomentumScrollIfNeeded()
            if session.isViewOnlyModeEnabled {
                let now = viewOnlyTouchNoticeTimeProviderForTesting?() ?? ProcessInfo.processInfo.systemUptime
                session.presentViewOnlyTouchIgnoredNoticeIfAllowed(now: now)
                return
            }
            if session.interactionMode == .directTouch {
                guard session.isViewPointInsideVideoContent(location, in: viewSize) else { return }
                lightHaptic.impactOccurred()
                let mods = consumeOneShotModifiers()
                session.clickAtViewPoint(location, in: viewSize, button: .left, modifiers: mods)
            } else {
                lightHaptic.impactOccurred()
                let mods = consumeOneShotModifiers()
                session.clickAtCurrentPointer(button: .left, modifiers: mods)
            }
        }

        @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard let view = recognizer.view else { return }
            processLongPressState(
                recognizer.state,
                location: recognizer.location(in: view),
                in: view.bounds.size
            )
        }

        internal func processLongPressState(
            _ state: UIGestureRecognizer.State,
            location: CGPoint,
            in viewSize: CGSize
        ) {
            guard !isCancellingActiveGestures, !session.isViewOnlyModeEnabled else { return }

            switch state {
            case .began:
                stopMomentumScrollIfNeeded()
                longPressStartPoint = location
                lastLongPressPoint = location
                longPressDidEnterDrag = false
                if session.interactionMode == .directTouch {
                    guard session.isViewPointInsideVideoContent(location, in: viewSize) else {
                        longPressIgnoredInLetterbox = true
                        return
                    }
                    longPressIgnoredInLetterbox = false
                    mediumHaptic.impactOccurred()
                    _ = session.setPointerFromDirectTouchViewPoint(location, in: viewSize)
                } else {
                    longPressIgnoredInLetterbox = false
                    mediumHaptic.impactOccurred()
                }

            case .changed:
                guard !longPressIgnoredInLetterbox else { return }
                let distFromStart = hypot(location.x - longPressStartPoint.x, location.y - longPressStartPoint.y)
                if !longPressDidEnterDrag && distFromStart >= 5.0 {
                    longPressDidEnterDrag = true
                    if session.interactionMode == .directTouch {
                        session.beginDirectDrag(
                            at: longPressStartPoint,
                            in: viewSize,
                            button: .left,
                            modifiers: modifierState.wrappedValue.armedModifiers
                        )
                    } else {
                        session.beginDragAtCurrentPointer(button: .left, modifiers: modifierState.wrappedValue.armedModifiers)
                    }
                }
                if longPressDidEnterDrag {
                    if session.interactionMode == .directTouch {
                        lastLongPressPoint = location
                        session.updateDirectDrag(
                            at: location,
                            in: viewSize,
                            modifiers: modifierState.wrappedValue.armedModifiers
                        )
                    } else {
                        let delta = CGVector(
                            dx: location.x - lastLongPressPoint.x,
                            dy: location.y - lastLongPressPoint.y
                        )
                        lastLongPressPoint = location
                        session.movePointerByTrackpadDelta(
                            delta,
                            in: viewSize,
                            modifiers: modifierState.wrappedValue.armedModifiers
                        )
                    }
                }

            case .ended:
                if longPressIgnoredInLetterbox {
                    longPressIgnoredInLetterbox = false
                    longPressDidEnterDrag = false
                    return
                }
                let mods = consumeOneShotModifiers()
                if longPressDidEnterDrag {
                    if session.interactionMode == .directTouch {
                        session.endDirectDrag(at: location, in: viewSize, modifiers: mods)
                    } else {
                        session.endDragAtCurrentPointer(modifiers: mods)
                    }
                } else {
                    // Press-and-release without moving = right-click at pointer
                    lightHaptic.impactOccurred()
                    if session.interactionMode == .directTouch {
                        session.clickAtViewPoint(location, in: viewSize, button: .right, modifiers: mods)
                    } else {
                        session.clickAtCurrentPointer(button: .right, modifiers: mods)
                    }
                }
                longPressDidEnterDrag = false

            case .cancelled, .failed:
                if longPressIgnoredInLetterbox {
                    longPressIgnoredInLetterbox = false
                    longPressDidEnterDrag = false
                    return
                }
                if longPressDidEnterDrag {
                    let mods = consumeOneShotModifiers()
                    if session.interactionMode == .directTouch {
                        session.endDirectDrag(at: location, in: viewSize, modifiers: mods)
                    } else {
                        session.endDragAtCurrentPointer(modifiers: mods)
                    }
                }
                longPressDidEnterDrag = false

            default:
                break
            }
        }

        @objc private func handleSingleFingerPan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view else { return }
            processSingleFingerPanState(
                recognizer.state,
                location: recognizer.location(in: view),
                translation: recognizer.translation(in: view),
                velocity: recognizer.velocity(in: view),
                in: view.bounds.size
            )
        }

        internal func processSingleFingerPanState(
            _ state: UIGestureRecognizer.State,
            location: CGPoint,
            translation: CGPoint,
            velocity: CGPoint,
            in viewSize: CGSize
        ) {
            guard !isCancellingActiveGestures else { return }
            if let lp = longPressRecognizer, lp.state == .began || lp.state == .changed {
                return
            }

            if session.isViewOnlyModeEnabled {
                switch state {
                case .began:
                    stopMomentumScrollIfNeeded()
                    lastSinglePanTranslation = .zero
                    singlePanIgnoredInLetterbox = false
                case .changed:
                    let delta = CGPoint(
                        x: translation.x - lastSinglePanTranslation.x,
                        y: translation.y - lastSinglePanTranslation.y
                    )
                    lastSinglePanTranslation = translation
                    guard session.zoomTransform.scale > 1.01 else { return }
                    let proposed = ViewportZoomTransform(
                        scale: session.zoomTransform.scale,
                        offset: CGPoint(
                            x: session.zoomTransform.offset.x + delta.x,
                            y: session.zoomTransform.offset.y + delta.y
                        )
                    )
                    applyZoom(Self.clampZoomTransform(proposed, in: viewSize))
                default:
                    lastSinglePanTranslation = .zero
                    singlePanIgnoredInLetterbox = false
                }
                return
            }

            switch state {
            case .began:
                stopMomentumScrollIfNeeded()
                lastSinglePanTranslation = .zero
                singlePanIgnoredInLetterbox = false
                if session.interactionMode == .directTouch {
                    // The pan only begins after the finger has travelled a few points; aim at the touch-down spot.
                    let anchor = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
                    guard session.isViewPointInsideVideoContent(anchor, in: viewSize) else {
                        singlePanIgnoredInLetterbox = true
                        return
                    }
                    singlePanScrollAnchor = anchor
                    session.sendScroll(
                        atViewPoint: anchor,
                        in: viewSize,
                        deltaX: 0,
                        deltaY: 0,
                        phase: .began
                    )
                }

            case .changed:
                guard !singlePanIgnoredInLetterbox else { return }
                let delta = CGVector(
                    dx: translation.x - lastSinglePanTranslation.x,
                    dy: translation.y - lastSinglePanTranslation.y
                )
                lastSinglePanTranslation = translation

                if session.interactionMode == .trackpad {
                    session.movePointerByTrackpadDelta(
                        delta,
                        in: viewSize,
                        modifiers: modifierState.wrappedValue.armedModifiers
                    )
                } else {
                    session.sendScroll(
                        atViewPoint: singlePanScrollAnchor,
                        in: viewSize,
                        deltaX: Double(delta.dx),
                        deltaY: Double(delta.dy),
                        phase: .changed
                    )
                }

            case .ended, .cancelled:
                if singlePanIgnoredInLetterbox {
                    singlePanIgnoredInLetterbox = false
                    lastSinglePanTranslation = .zero
                    return
                }
                if session.interactionMode == .directTouch {
                    let anchor = singlePanScrollAnchor
                    session.sendScroll(
                        atViewPoint: anchor,
                        in: viewSize,
                        deltaX: 0,
                        deltaY: 0,
                        phase: .ended
                    )
                    startMomentumScrollIfFastEnough(velocityPtPerSec: velocity, anchorViewPoint: anchor)
                }
                lastSinglePanTranslation = .zero

            default:
                break
            }
        }

        @objc private func handleTwoFingerPan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view else { return }
            processTwoFingerPanState(
                recognizer.state,
                translation: recognizer.translation(in: view),
                velocity: recognizer.velocity(in: view),
                in: view.bounds.size
            )
        }

        internal func processTwoFingerPanState(
            _ state: UIGestureRecognizer.State,
            translation: CGPoint,
            velocity: CGPoint,
            in viewSize: CGSize
        ) {
            guard !isCancellingActiveGestures else { return }

            let panLocally = session.isViewOnlyModeEnabled || (session.interactionMode == .directTouch) || isLocalZoomModeActive.wrappedValue
            if panLocally {
                switch state {
                case .began:
                    stopMomentumScrollIfNeeded()
                    lastTwoFingerPanTranslation = .zero
                case .changed:
                    let delta = CGPoint(
                        x: translation.x - lastTwoFingerPanTranslation.x,
                        y: translation.y - lastTwoFingerPanTranslation.y
                    )
                    lastTwoFingerPanTranslation = translation
                    guard session.zoomTransform.scale > 1.01 else { return }
                    let proposed = ViewportZoomTransform(
                        scale: session.zoomTransform.scale,
                        offset: CGPoint(
                            x: session.zoomTransform.offset.x + delta.x,
                            y: session.zoomTransform.offset.y + delta.y
                        )
                    )
                    applyZoom(Self.clampZoomTransform(proposed, in: viewSize))
                default:
                    lastTwoFingerPanTranslation = .zero
                }
                return
            }

            // Trackpad mode two-finger drag = smooth pixel scroll at current pointer position with momentum inertia
            let scrollAnchor = currentPointerAsViewPoint(in: viewSize)
            switch state {
            case .began:
                stopMomentumScrollIfNeeded()
                lastTwoFingerPanTranslation = .zero
                session.sendScroll(
                    atViewPoint: scrollAnchor,
                    in: viewSize,
                    deltaX: 0,
                    deltaY: 0,
                    phase: .began
                )

            case .changed:
                let delta = CGVector(
                    dx: translation.x - lastTwoFingerPanTranslation.x,
                    dy: translation.y - lastTwoFingerPanTranslation.y
                )
                lastTwoFingerPanTranslation = translation
                session.sendScroll(
                    atViewPoint: scrollAnchor,
                    in: viewSize,
                    deltaX: Double(delta.dx),
                    deltaY: Double(delta.dy),
                    phase: .changed
                )

            case .ended, .cancelled:
                session.sendScroll(
                    atViewPoint: scrollAnchor,
                    in: viewSize,
                    deltaX: 0,
                    deltaY: 0,
                    phase: .ended
                )
                startMomentumScrollIfFastEnough(velocityPtPerSec: velocity, anchorViewPoint: scrollAnchor)
                lastTwoFingerPanTranslation = .zero

            default:
                break
            }
        }

        @objc private func handleThreeFingerPan(_ recognizer: UIPanGestureRecognizer) {
            guard !isCancellingActiveGestures else { return }
            guard let view = recognizer.view else { return }
            processThreeFingerPanState(
                recognizer.state,
                translation: recognizer.translation(in: view),
                velocity: recognizer.velocity(in: view)
            )
        }

        internal func processThreeFingerPanState(
            _ state: UIGestureRecognizer.State,
            translation: CGPoint,
            velocity: CGPoint
        ) {
            guard !isCancellingActiveGestures,
                  !session.isDisplaySourceInputBlocked,
                  !session.isViewOnlyModeEnabled else {
                didTriggerCurrentThreeFingerSwipe = false
                return
            }
            switch state {
            case .began:
                stopMomentumScrollIfNeeded()
                didTriggerCurrentThreeFingerSwipe = false

            case .changed:
                guard !didTriggerCurrentThreeFingerSwipe else { return }
                if let direction = DesktopSwipeGestureClassifier.classify(
                    translation: translation,
                    velocity: velocity
                ) {
                    didTriggerCurrentThreeFingerSwipe = true
                    lightHaptic.impactOccurred()
                    session.sendDesktopSwipe(direction)
                }

            case .ended:
                if !didTriggerCurrentThreeFingerSwipe,
                   let direction = DesktopSwipeGestureClassifier.classify(
                       translation: translation,
                       velocity: velocity
                   ) {
                    didTriggerCurrentThreeFingerSwipe = true
                    lightHaptic.impactOccurred()
                    session.sendDesktopSwipe(direction)
                }
                didTriggerCurrentThreeFingerSwipe = false

            case .cancelled, .failed:
                didTriggerCurrentThreeFingerSwipe = false

            default:
                break
            }
        }

        internal var singleTapRecognizerForTesting: UITapGestureRecognizer? {
            singleTapRecognizer
        }

        internal var singleDoubleTapRecognizerForTesting: UITapGestureRecognizer? {
            singleDoubleTapRecognizer
        }

        internal var twoFingerTapRecognizerForTesting: UITapGestureRecognizer? {
            twoFingerTapRecognizer
        }

        internal var fourFingerTapRecognizerForTesting: UITapGestureRecognizer? {
            fourFingerTapRecognizer
        }

        internal var singleFingerPanRecognizerForTesting: UIPanGestureRecognizer? {
            singleFingerPanRecognizer
        }

        internal var twoFingerPanRecognizerForTesting: UIPanGestureRecognizer? {
            twoFingerPanRecognizer
        }

        internal var threeFingerPanRecognizerForTesting: UIPanGestureRecognizer? {
            threeFingerPanRecognizer
        }

        internal var threeFingerTapRecognizerForTesting: UITapGestureRecognizer? {
            threeFingerTapRecognizer
        }

        internal var threeFingerDoubleTapRecognizerForTesting: UITapGestureRecognizer? {
            threeFingerDoubleTapRecognizer
        }

        internal var pinchRecognizerForTesting: UIPinchGestureRecognizer? {
            pinchRecognizer
        }

        internal var longPressRecognizerForTesting: UILongPressGestureRecognizer? {
            longPressRecognizer
        }

        @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
            guard let view = recognizer.view else { return }
            processPinchState(recognizer.state, scale: recognizer.scale, in: view.bounds.size)
        }

        internal func processPinchState(
            _ state: UIGestureRecognizer.State,
            scale: CGFloat,
            in viewSize: CGSize
        ) {
            guard !isCancellingActiveGestures else { return }
            let allowLocalPinch = session.isViewOnlyModeEnabled || (session.interactionMode == .directTouch) || isLocalZoomModeActive.wrappedValue
            guard allowLocalPinch else { return }

            switch state {
            case .began:
                stopMomentumScrollIfNeeded()
                pinchBaseScale = session.zoomTransform.scale
            case .changed:
                let newScale = min(ViewportZoomTransform.maximumScale, max(ViewportZoomTransform.minimumScale, pinchBaseScale * scale))
                if newScale <= 1.01 {
                    applyZoom(.identity)
                } else {
                    let proposed = ViewportZoomTransform(scale: newScale, offset: session.zoomTransform.offset)
                    applyZoom(Self.clampZoomTransform(proposed, in: viewSize))
                }
            case .ended, .cancelled:
                if session.zoomTransform.scale <= 1.02 {
                    isLocalZoomModeActive.wrappedValue = false
                    applyZoom(.identity)
                } else if session.isViewOnlyModeEnabled {
                    isLocalZoomModeActive.wrappedValue = true
                }
            default:
                break
            }
        }

        // MARK: - Display Source & View-Only Mode Cleanup

        internal func prepareForDisplaySourceChange() {
            stopMomentumScrollIfNeeded()
            momentumAnchorViewPoint = .zero
            isCancellingForDisplaySourceChange = true
            for recognizer in attachedView?.gestureRecognizers ?? [] {
                recognizer.isEnabled = false
                recognizer.isEnabled = true
            }
            lastSinglePanTranslation = .zero
            singlePanScrollAnchor = .zero
            singlePanIgnoredInLetterbox = false
            lastTwoFingerPanTranslation = .zero
            didTriggerCurrentThreeFingerSwipe = false
            longPressStartPoint = .zero
            lastLongPressPoint = .zero
            longPressDidEnterDrag = false
            longPressIgnoredInLetterbox = false
            pinchBaseScale = 1.0
            modifierState.wrappedValue = OneShotModifierBarState()
            isCancellingForDisplaySourceChange = false
            syncViewOnlyModeRecognizers()
        }

        internal func handleViewOnlyModeChanged(_ isViewOnly: Bool) {
            if isViewOnly {
                stopMomentumScrollIfNeeded()
                momentumAnchorViewPoint = .zero
                isCancellingForViewOnlyTransition = true
                for recognizer in attachedView?.gestureRecognizers ?? [] {
                    recognizer.isEnabled = false
                    recognizer.isEnabled = true
                }
                lastSinglePanTranslation = .zero
                singlePanScrollAnchor = .zero
                singlePanIgnoredInLetterbox = false
                lastTwoFingerPanTranslation = .zero
                didTriggerCurrentThreeFingerSwipe = false
                longPressStartPoint = .zero
                lastLongPressPoint = .zero
                longPressDidEnterDrag = false
                longPressIgnoredInLetterbox = false
                pinchBaseScale = 1.0
                modifierState.wrappedValue = OneShotModifierBarState()
                isCancellingForViewOnlyTransition = false
                syncViewOnlyModeRecognizers()
            } else {
                syncViewOnlyModeRecognizers()
                isLocalZoomModeActive.wrappedValue = session.zoomTransform.isZoomed
            }
        }

        internal var hasMomentumScrollForTesting: Bool {
            momentumDisplayLink != nil || momentumIntegrator != nil
        }

        internal var hasActiveLongPressDragForTesting: Bool {
            longPressDidEnterDrag
        }

        internal func startMomentumScrollForTesting(velocity: CGPoint, anchor: CGPoint) {
            startMomentumScrollIfFastEnough(velocityPtPerSec: velocity, anchorViewPoint: anchor)
        }

        internal func startLongPressDragForTesting(at viewPoint: CGPoint) {
            longPressDidEnterDrag = true
            longPressStartPoint = viewPoint
            lastLongPressPoint = viewPoint
        }

        // MARK: - Momentum Inertia Engine

        private func startMomentumScrollIfFastEnough(velocityPtPerSec: CGPoint, anchorViewPoint: CGPoint) {
            stopMomentumScrollIfNeeded()
            guard let integrator = MomentumScrollIntegrator(velocityPointsPerSecond: velocityPtPerSec) else {
                return
            }

            momentumIntegrator = integrator
            momentumAnchorViewPoint = anchorViewPoint
            lastMomentumTickTimestamp = nil

            let link = CADisplayLink(target: self, selector: #selector(handleMomentumTick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            momentumDisplayLink = link
        }

        @objc private func handleMomentumTick(_ link: CADisplayLink) {
            guard !isCancellingActiveGestures,
                  !session.isDisplaySourceInputBlocked,
                  !session.isViewOnlyModeEnabled else {
                stopMomentumScrollIfNeeded()
                return
            }
            guard let view = attachedView, view.bounds.width > 1,
                  var integrator = momentumIntegrator else {
                stopMomentumScrollIfNeeded()
                return
            }

            let deltaTimeSeconds = MomentumScrollIntegrator.resolvedDeltaTimeSeconds(
                currentTimestamp: link.timestamp,
                targetTimestamp: link.targetTimestamp,
                previousTimestamp: lastMomentumTickTimestamp
            )
            lastMomentumTickTimestamp = link.timestamp

            let stepResult = integrator.step(deltaTimeSeconds: deltaTimeSeconds)
            momentumIntegrator = integrator

            switch stepResult {
            case .scroll(let deltaX, let deltaY, let momentumPhase):
                session.sendScroll(
                    atViewPoint: momentumAnchorViewPoint,
                    in: view.bounds.size,
                    deltaX: deltaX,
                    deltaY: deltaY,
                    phase: .none,
                    momentumPhase: momentumPhase
                )
            case .ended:
                session.sendScroll(
                    atViewPoint: momentumAnchorViewPoint,
                    in: view.bounds.size,
                    deltaX: 0,
                    deltaY: 0,
                    phase: .none,
                    momentumPhase: .ended
                )
                stopMomentumScrollIfNeeded()
            }
        }

        private func stopMomentumScrollIfNeeded() {
            if let link = momentumDisplayLink {
                link.invalidate()
                momentumDisplayLink = nil
            }
            momentumIntegrator = nil
            lastMomentumTickTimestamp = nil
        }

        // MARK: - Helpers

        private func applyZoom(_ transform: ViewportZoomTransform) {
            session.zoomTransform = transform
        }

        private func consumeOneShotModifiers() -> InputModifierFlags {
            var copy = modifierState.wrappedValue
            let consumed = copy.consumeArmedModifiers()
            if copy != modifierState.wrappedValue {
                modifierState.wrappedValue = copy
            }
            return consumed
        }

        private func currentPointerAsViewPoint(in viewSize: CGSize) -> CGPoint {
            guard let cfg = session.displayConfiguration, cfg.logicalWidth > 1, cfg.logicalHeight > 1 else {
                return CGPoint(x: viewSize.width / 2.0, y: viewSize.height / 2.0)
            }
            return session.zoomTransform.mapRemoteDisplayPointToView(
                session.pointerPositionInDisplay,
                viewSize: viewSize,
                displayConfig: cfg
            )
        }

        public static func clampZoomTransform(_ transform: ViewportZoomTransform, in viewSize: CGSize) -> ViewportZoomTransform {
            let scale = min(ViewportZoomTransform.maximumScale, max(ViewportZoomTransform.minimumScale, transform.scale))
            guard scale > 1.005 else { return .identity }
            let maxOffsetX = (viewSize.width * (scale - 1.0)) / 2.0
            let maxOffsetY = (viewSize.height * (scale - 1.0)) / 2.0
            let clampedX = min(maxOffsetX, max(-maxOffsetX, transform.offset.x))
            let clampedY = min(maxOffsetY, max(-maxOffsetY, transform.offset.y))
            return ViewportZoomTransform(scale: scale, offset: CGPoint(x: clampedX, y: clampedY))
        }
    }
}
