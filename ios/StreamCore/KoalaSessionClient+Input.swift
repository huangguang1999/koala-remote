import Foundation
import UIKit
import KoalaShared

@MainActor
extension KoalaSessionClient {
    // MARK: - Pointer, Touch, Scroll & Keyboard Input APIs (Consumed by Interaction Layer)

    public func movePointerByTrackpadDelta(
        _ viewDelta: CGVector,
        in viewSize: CGSize,
        modifiers: InputModifierFlags = []
    ) {
        guard !isRemoteInputSuspended, let config = displayConfiguration else { return }
        let updated = zoomTransform.applyTrackpadDelta(
            viewDelta,
            from: pointerPositionInDisplay,
            viewSize: viewSize,
            displayConfig: config
        )
        pointerPositionInDisplay = updated
        surfaceView?.updatePointerPosition(updated)
        pendingPointerModifiers = modifiers
        hasPendingPointerMove = true
    }

    public func isViewPointInsideVideoContent(
        _ viewPoint: CGPoint,
        in viewSize: CGSize
    ) -> Bool {
        guard let config = displayConfiguration, !isDisplaySourceInputBlocked else { return false }
        return zoomTransform.isViewPointInsideVideoContent(
            viewPoint,
            viewSize: viewSize,
            displayConfig: config
        )
    }

    public func setPointerFromDirectTouchViewPoint(
        _ viewPoint: CGPoint,
        in viewSize: CGSize
    ) -> CGPoint {
        guard !isRemoteInputSuspended, let config = displayConfiguration else { return .zero }
        let remotePt = zoomTransform.mapViewPointToRemoteDisplay(
            viewPoint,
            viewSize: viewSize,
            displayConfig: config
        )
        pointerPositionInDisplay = remotePt
        surfaceView?.updatePointerPosition(remotePt)
        return remotePt
    }

    public func clickAtCurrentPointer(
        button: MouseButton = .left,
        modifiers: InputModifierFlags = []
    ) {
        guard !isRemoteInputSuspended else { return }
        flushPendingPointerMoveImmediately()
        let pt = pointerPositionInDisplay
        authenticatedActiveChannel?.send(
            .inputEvent(
                .tap(button: button, x: Double(pt.x), y: Double(pt.y), modifierFlags: modifiers)
            )
        )
    }

    public func clickAtViewPoint(
        _ viewPoint: CGPoint,
        in viewSize: CGSize,
        button: MouseButton = .left,
        modifiers: InputModifierFlags = []
    ) {
        guard !isRemoteInputSuspended,
              isViewPointInsideVideoContent(viewPoint, in: viewSize) else { return }
        let remotePt = setPointerFromDirectTouchViewPoint(viewPoint, in: viewSize)
        authenticatedActiveChannel?.send(
            .inputEvent(
                .tap(button: button, x: Double(remotePt.x), y: Double(remotePt.y), modifierFlags: modifiers)
            )
        )
    }

    public func beginDragAtCurrentPointer(
        button: MouseButton = .left,
        modifiers: InputModifierFlags = []
    ) {
        guard !isRemoteInputSuspended else { return }
        flushPendingPointerMoveImmediately()
        isPointerDragging = true
        activeDragButton = button
        let pt = pointerPositionInDisplay
        authenticatedActiveChannel?.send(
            .inputEvent(
                .mouseDown(button: button, x: Double(pt.x), y: Double(pt.y), modifierFlags: modifiers)
            )
        )
    }

    public func endDragAtCurrentPointer(modifiers: InputModifierFlags = []) {
        guard !isRemoteInputSuspended, isPointerDragging else { return }
        flushPendingPointerMoveImmediately()
        isPointerDragging = false
        let pt = pointerPositionInDisplay
        authenticatedActiveChannel?.send(
            .inputEvent(
                .mouseUp(button: activeDragButton, x: Double(pt.x), y: Double(pt.y), modifierFlags: modifiers)
            )
        )
    }

    public func beginDirectDrag(
        at viewPoint: CGPoint,
        in viewSize: CGSize,
        button: MouseButton = .left,
        modifiers: InputModifierFlags = []
    ) {
        guard !isRemoteInputSuspended,
              isViewPointInsideVideoContent(viewPoint, in: viewSize) else { return }
        let remotePt = setPointerFromDirectTouchViewPoint(viewPoint, in: viewSize)
        isPointerDragging = true
        activeDragButton = button
        authenticatedActiveChannel?.send(
            .inputEvent(
                .mouseDown(button: button, x: Double(remotePt.x), y: Double(remotePt.y), modifierFlags: modifiers)
            )
        )
    }

    public func updateDirectDrag(
        at viewPoint: CGPoint,
        in viewSize: CGSize,
        modifiers: InputModifierFlags = []
    ) {
        guard !isRemoteInputSuspended, isPointerDragging else { return }
        _ = setPointerFromDirectTouchViewPoint(viewPoint, in: viewSize)
        pendingPointerModifiers = modifiers
        hasPendingPointerMove = true
    }

    public func endDirectDrag(
        at viewPoint: CGPoint,
        in viewSize: CGSize,
        modifiers: InputModifierFlags = []
    ) {
        guard !isRemoteInputSuspended, isPointerDragging else { return }
        let remotePt = setPointerFromDirectTouchViewPoint(viewPoint, in: viewSize)
        isPointerDragging = false
        hasPendingPointerMove = false
        authenticatedActiveChannel?.send(
            .inputEvent(
                .mouseUp(button: activeDragButton, x: Double(remotePt.x), y: Double(remotePt.y), modifierFlags: modifiers)
            )
        )
    }

    public func sendScroll(
        atViewPoint viewPoint: CGPoint? = nil,
        in viewSize: CGSize = .zero,
        deltaX: Double,
        deltaY: Double,
        phase: ScrollPhase,
        momentumPhase: ScrollPhase = .none
    ) {
        guard !isRemoteInputSuspended else { return }
        let targetPt: CGPoint
        if let vp = viewPoint, let config = displayConfiguration, viewSize.width > 1 {
            guard zoomTransform.isViewPointInsideVideoContent(vp, viewSize: viewSize, displayConfig: config) else {
                return
            }
            targetPt = zoomTransform.mapViewPointToRemoteDisplay(vp, viewSize: viewSize, displayConfig: config)
        } else {
            targetPt = pointerPositionInDisplay
        }
        authenticatedActiveChannel?.send(
            .inputEvent(
                .scroll(
                    x: Double(targetPt.x),
                    y: Double(targetPt.y),
                    deltaX: deltaX,
                    deltaY: deltaY,
                    phase: phase,
                    momentumPhase: momentumPhase
                )
            )
        )
    }

    public func sendCommittedText(_ text: String) {
        guard !isRemoteInputSuspended, !text.isEmpty else { return }
        authenticatedActiveChannel?.send(.inputEvent(.unicodeText(text)))
    }

    public func sendSpecialKey(_ key: SpecialKey, modifiers: InputModifierFlags = []) {
        guard !isRemoteInputSuspended else { return }
        authenticatedActiveChannel?.send(.inputEvent(.specialKey(key: key, modifierFlags: modifiers)))
    }

    public func sendModifiedCharacter(_ character: String, modifiers: InputModifierFlags) {
        guard !isRemoteInputSuspended, !character.isEmpty else { return }
        authenticatedActiveChannel?.send(.inputEvent(.modifiedCharacter(character: character, modifierFlags: modifiers)))
    }

    // Phase 2 reserved methods
    public func sendMagnifyGesture(magnification: Double, phase: ScrollPhase) {
        guard !isRemoteInputSuspended else { return }
        let pt = pointerPositionInDisplay
        authenticatedActiveChannel?.send(
            .inputEvent(
                .magnifyGesture(
                    x: Double(pt.x),
                    y: Double(pt.y),
                    magnification: magnification,
                    phase: phase
                )
            )
        )
    }

    public func sendDesktopSwipe(_ direction: DesktopSwipeDirection) {
        guard !isRemoteInputSuspended else { return }
        authenticatedActiveChannel?.send(.inputEvent(.desktopSwipeGesture(direction: direction)))
    }
}
