import Foundation
import CoreGraphics
import AppKit
import KoalaShared
import CVirtualDisplay

public enum VirtualDisplayError: Error, LocalizedError {
    case runtimeUnsupported
    case creationFailed
    case modeActivationFailed(width: UInt32, height: UInt32)

    public var errorDescription: String? {
        switch self {
        case .runtimeUnsupported:
            return "当前 macOS 运行时不支持 CGVirtualDisplay 私有类"
        case .creationFailed:
            return "创建 CGVirtualDisplay 实例失败"
        case .modeActivationFailed(let width, let height):
            return "激活虚拟显示器分辨率 \(width)x\(height) 失败"
        }
    }
}

internal protocol VirtualDisplayInstance: AnyObject {
    var displayID: CGDirectDisplayID { get }
    func invalidate()
}

internal protocol VirtualDisplayDriving {
    func isRuntimeSupported() -> Bool
    func createDisplay(_ parameters: VirtualDisplayCreationParameters) -> (any VirtualDisplayInstance)?
    func activateModesOnMainThread(on instance: any VirtualDisplayInstance, spec: ComputedVirtualDisplaySpec) -> Bool
    func activateModesFromBackground(on instance: any VirtualDisplayInstance, spec: ComputedVirtualDisplaySpec) -> Bool
    func currentDisplayMode(displayID: CGDirectDisplayID) -> VirtualDisplayModeSnapshot?
}

internal final class SystemVirtualDisplayInstance: VirtualDisplayInstance {
    let handle: PSVirtualDisplayHandle

    init(handle: PSVirtualDisplayHandle) {
        self.handle = handle
    }

    var displayID: CGDirectDisplayID {
        handle.displayID
    }

    func invalidate() {
        handle.invalidate()
    }
}

internal struct SystemVirtualDisplayDriver: VirtualDisplayDriving {
    func isRuntimeSupported() -> Bool {
        PSVirtualDisplayHandle.isRuntimeSupported()
    }

    func createDisplay(_ parameters: VirtualDisplayCreationParameters) -> (any VirtualDisplayInstance)? {
        guard let handle = PSVirtualDisplayHandle(
            name: parameters.name,
            vendorID: parameters.vendorID,
            productID: parameters.productID,
            serialNumber: parameters.serialNumber,
            maxPixelsWide: parameters.maxPixelsWide,
            maxPixelsHigh: parameters.maxPixelsHigh,
            sizeInMillimeters: parameters.sizeInMillimeters,
            queue: .main
        ) else {
            return nil
        }
        return SystemVirtualDisplayInstance(handle: handle)
    }

    func activateModesOnMainThread(on instance: any VirtualDisplayInstance, spec: ComputedVirtualDisplaySpec) -> Bool {
        guard let systemInstance = instance as? SystemVirtualDisplayInstance else {
            return false
        }
        let displayHandle = systemInstance.handle
        var modeSpecs: [PSVirtualDisplayModeSpec] = [
            PSVirtualDisplayModeSpec(width: spec.logicalWidth, height: spec.logicalHeight, refreshRate: spec.refreshRate)
        ]
        if spec.hiDPI {
            modeSpecs.append(
                PSVirtualDisplayModeSpec(
                    width: spec.pixelWidth,
                    height: spec.pixelHeight,
                    refreshRate: spec.refreshRate
                )
            )
        }

        guard displayHandle.applyHiDPI(spec.hiDPI, modes: modeSpecs) else {
            return false
        }

        let displayID = displayHandle.displayID
        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            VirtualDisplayManager.pumpMainThreadBriefly(0.015)
            if let current = CGDisplayCopyDisplayMode(displayID),
               current.width == Int(spec.logicalWidth),
               current.height == Int(spec.logicalHeight),
               current.pixelWidth == Int(spec.pixelWidth),
               current.pixelHeight == Int(spec.pixelHeight) {
                return true
            }
            let modes = VirtualDisplayManager.copyAllDisplayModes(displayID: displayID)
            if let targetMode = modes.first(where: {
                $0.width == Int(spec.logicalWidth) &&
                $0.height == Int(spec.logicalHeight) &&
                $0.pixelWidth == Int(spec.pixelWidth) &&
                $0.pixelHeight == Int(spec.pixelHeight) &&
                $0.isUsableForDesktopGUI()
            }) {
                let err = CGDisplaySetDisplayMode(displayID, targetMode, nil)
                if err == .success {
                    VirtualDisplayManager.pumpMainThreadBriefly(0.02)
                    return true
                }
            }
        }
        return false
    }

    func activateModesFromBackground(on instance: any VirtualDisplayInstance, spec: ComputedVirtualDisplaySpec) -> Bool {
        guard let systemInstance = instance as? SystemVirtualDisplayInstance else {
            return false
        }
        let displayHandle = systemInstance.handle
        var applied = false
        var displayID: CGDirectDisplayID = kCGNullDirectDisplay
        DispatchQueue.main.sync {
            var modeSpecs: [PSVirtualDisplayModeSpec] = [
                PSVirtualDisplayModeSpec(width: spec.logicalWidth, height: spec.logicalHeight, refreshRate: spec.refreshRate)
            ]
            if spec.hiDPI {
                modeSpecs.append(
                    PSVirtualDisplayModeSpec(
                        width: spec.pixelWidth,
                        height: spec.pixelHeight,
                        refreshRate: spec.refreshRate
                    )
                )
            }
            applied = displayHandle.applyHiDPI(spec.hiDPI, modes: modeSpecs)
            displayID = displayHandle.displayID
        }
        guard applied, displayID != kCGNullDirectDisplay else {
            return false
        }

        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            VirtualDisplayManager.wakeMainApplicationEventLoop()
            Thread.sleep(forTimeInterval: 0.025)
            if let current = CGDisplayCopyDisplayMode(displayID),
               current.width == Int(spec.logicalWidth),
               current.height == Int(spec.logicalHeight),
               current.pixelWidth == Int(spec.pixelWidth),
               current.pixelHeight == Int(spec.pixelHeight) {
                return true
            }
            let modes = VirtualDisplayManager.copyAllDisplayModes(displayID: displayID)
            if let targetMode = modes.first(where: {
                $0.width == Int(spec.logicalWidth) &&
                $0.height == Int(spec.logicalHeight) &&
                $0.pixelWidth == Int(spec.pixelWidth) &&
                $0.pixelHeight == Int(spec.pixelHeight) &&
                $0.isUsableForDesktopGUI()
            }) {
                var switchResult: CGError = .failure
                DispatchQueue.main.sync {
                    switchResult = CGDisplaySetDisplayMode(displayID, targetMode, nil)
                }
                if switchResult == .success {
                    VirtualDisplayManager.wakeMainApplicationEventLoop()
                    Thread.sleep(forTimeInterval: 0.03)
                    return true
                }
            }
        }
        return false
    }

    func currentDisplayMode(displayID: CGDirectDisplayID) -> VirtualDisplayModeSnapshot? {
        guard let mode = CGDisplayCopyDisplayMode(displayID) else {
            return nil
        }
        return VirtualDisplayModeSnapshot(
            width: mode.width,
            height: mode.height,
            pixelWidth: mode.pixelWidth,
            pixelHeight: mode.pixelHeight,
            refreshRate: mode.refreshRate
        )
    }
}

public final class VirtualDisplayManager {
    /// macOS 26 WindowServer requires logical width >= 525 and height >= 525 for HiDPI desktop modes.
    /// Using 526 keeps both logical dimensions and 2x pixel dimensions even.
    public static let minimumHiDPILogicalDimension: Double = 526.0
    /// CGVirtualDisplay caps maxPixelsWide * maxPixelsHigh at 4K UHD (~8.29 MP); 2840x2840 = 8.06 MP.
    public static let maximumFramebufferEdgePixels: UInt32 = 2840
    /// Koala 虚拟显示器使用的固定厂商编号（"PS"）。
    public static let koalaVirtualDisplayVendorID: UInt32 = 0x5053
    /// 提交显示器摆放事务后等待 bounds 生效的最长时间。
    public static let placementSettleTimeoutSeconds: TimeInterval = 1.5
    /// 销毁虚拟显示器后异步复核实体屏位置的延迟时间。
    public static let postDestroyCheckDelaySeconds: TimeInterval = 0.5

    private enum PlacementTransactionOutcome {
        case succeeded(VirtualDisplayPlacementPlan)
        case failed(CGError)
    }

    private enum OriginAdjustmentsResult {
        case success
        case failure(CGError)
    }

    private let displayDriver: any VirtualDisplayDriving
    private let arrangementController: any DisplayArrangementControlling
    private let timingHooks: VirtualDisplayTimingHooks
    private let logHandler: (String) -> Void

    private var handle: (any VirtualDisplayInstance)?
    private var serialCounter: UInt32 = 1
    private var createdDisplayGeneration: UInt64 = 0
    private var lastPlacementSnapshot: [DisplayArrangementSnapshotItem]?
    private var pendingPostDestroyWorkItem: DispatchWorkItem?
    public private(set) var activeSpec: ComputedVirtualDisplaySpec?
    public private(set) var activeDisplayID: CGDirectDisplayID = kCGNullDirectDisplay

    public convenience init() {
        self.init(
            displayDriver: SystemVirtualDisplayDriver(),
            arrangementController: SystemDisplayArrangementController(),
            timingHooks: .system,
            logHandler: { message in
                print(message)
                fflush(stdout)
            }
        )
    }

    internal init(
        displayDriver: any VirtualDisplayDriving = SystemVirtualDisplayDriver(),
        arrangementController: any DisplayArrangementControlling = SystemDisplayArrangementController(),
        timingHooks: VirtualDisplayTimingHooks = .system,
        logHandler: @escaping (String) -> Void = { message in
            print(message)
            fflush(stdout)
        }
    ) {
        self.displayDriver = displayDriver
        self.arrangementController = arrangementController
        self.timingHooks = timingHooks
        self.logHandler = logHandler
    }

    deinit {
        pendingPostDestroyWorkItem?.cancel()
        pendingPostDestroyWorkItem = nil
        if let handleToInvalidate = handle {
            handle = nil
            if Thread.isMainThread {
                handleToInvalidate.invalidate()
            } else {
                DispatchQueue.main.sync {
                    handleToInvalidate.invalidate()
                }
            }
        }
    }

    public static func pumpMainThreadBriefly(_ duration: TimeInterval) {
        if Thread.isMainThread {
            let deadline = Date().addingTimeInterval(duration)
            if NSApp != nil {
                while Date() < deadline {
                    if let event = NSApp.nextEvent(
                        matching: .any,
                        until: Date().addingTimeInterval(min(0.02, duration)),
                        inMode: .default,
                        dequeue: true
                    ) {
                        NSApp.sendEvent(event)
                    }
                }
            } else {
                RunLoop.current.run(until: deadline)
            }
        } else {
            Thread.sleep(forTimeInterval: duration)
        }
    }

    public static func copyAllDisplayModes(displayID: CGDirectDisplayID) -> [CGDisplayMode] {
        let options: NSDictionary = [
            kCGDisplayShowDuplicateLowResolutionModes as NSString: NSNumber(value: true)
        ]
        guard let cfArray = CGDisplayCopyAllDisplayModes(displayID, options as CFDictionary) else {
            return []
        }
        let count = CFArrayGetCount(cfArray)
        var modes: [CGDisplayMode] = []
        modes.reserveCapacity(count)
        for index in 0..<count {
            let raw = CFArrayGetValueAtIndex(cfArray, index)
            modes.append(unsafeBitCast(raw, to: CGDisplayMode.self))
        }
        return modes
    }

    public static func wakeMainApplicationEventLoop() {
        DispatchQueue.main.async {
            guard let app = NSApp else { return }
            if let wakeEvent = NSEvent.otherEvent(
                with: .applicationDefined,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                subtype: 0,
                data1: 0,
                data2: 0
            ) {
                app.postEvent(wakeEvent, atStart: false)
            }
        }
    }

    /// 虚拟显示器显示名称。
    public static let defaultDisplayName = "Koala"

    @discardableResult
    public func configure(
        for viewport: ViewportConfigurationPayload,
        activeCodec: VideoCodecKind,
        displayName: String = VirtualDisplayManager.defaultDisplayName,
        minimumLogicalWidth: Double = 0
    ) throws -> DisplayConfigurationPayload {
        let spec = Self.computeDisplaySpec(for: viewport, minimumLogicalWidth: minimumLogicalWidth)
        if Thread.isMainThread {
            try applySpecOnMainThread(spec, displayName: displayName)
        } else {
            try applySpecFromBackgroundThread(spec, displayName: displayName)
        }
        return currentConfigurationPayload(activeCodec: activeCodec)
    }

    private func applySpecFromBackgroundThread(
        _ spec: ComputedVirtualDisplaySpec,
        displayName: String
    ) throws {
        guard displayDriver.isRuntimeSupported() else {
            throw VirtualDisplayError.runtimeUnsupported
        }

        var alreadyMatching = false
        var preSnapshot: [DisplayArrangementSnapshotItem] = []
        var existingHandleRef: (any VirtualDisplayInstance)?
        DispatchQueue.main.sync {
            if let currentSpec = self.activeSpec,
               currentSpec == spec,
               let h = self.handle,
               h.displayID != kCGNullDirectDisplay {
                alreadyMatching = true
                return
            }
            preSnapshot = self.arrangementController.activeDisplaysSnapshot(excluding: self.activeDisplayID)
            existingHandleRef = self.handle
        }
        if alreadyMatching { return }

        var resolvedDisplayID: CGDirectDisplayID = kCGNullDirectDisplay
        var reusedExistingDisplay = false
        if let existingHandle = existingHandleRef, existingHandle.displayID != kCGNullDirectDisplay {
            if displayDriver.activateModesFromBackground(on: existingHandle, spec: spec) {
                DispatchQueue.main.sync {
                    self.pendingPostDestroyWorkItem?.cancel()
                    self.pendingPostDestroyWorkItem = nil
                    self.lastPlacementSnapshot = preSnapshot
                    self.activeSpec = spec
                    self.activeDisplayID = existingHandle.displayID
                    resolvedDisplayID = existingHandle.displayID
                }
                reusedExistingDisplay = true
            }
        }

        if !reusedExistingDisplay {
            var hadActiveDisplay = false
            DispatchQueue.main.sync {
                hadActiveDisplay = self.invalidateActiveDisplayOnMainThread()
                if hadActiveDisplay {
                    self.lastPlacementSnapshot = preSnapshot
                }
            }
            timingHooks.waitAfterDestroyOnBackgroundThread()

            var createdHandle: (any VirtualDisplayInstance)?
            DispatchQueue.main.sync {
                self.serialCounter += 1
                createdHandle = self.displayDriver.createDisplay(
                    self.makeCreationParameters(spec: spec, displayName: displayName, serialNumber: self.serialCounter)
                )
                if createdHandle != nil {
                    self.createdDisplayGeneration &+= 1
                    self.pendingPostDestroyWorkItem?.cancel()
                    self.pendingPostDestroyWorkItem = nil
                    self.lastPlacementSnapshot = preSnapshot
                }
            }

            guard let newHandle = createdHandle else {
                if hadActiveDisplay {
                    DispatchQueue.main.sync {
                        self.schedulePostDestroyRestoreCheckOnMainThread()
                    }
                }
                throw VirtualDisplayError.creationFailed
            }

            guard displayDriver.activateModesFromBackground(on: newHandle, spec: spec) else {
                DispatchQueue.main.sync {
                    newHandle.invalidate()
                    self.schedulePostDestroyRestoreCheckOnMainThread()
                }
                throw VirtualDisplayError.modeActivationFailed(width: spec.logicalWidth, height: spec.logicalHeight)
            }

            DispatchQueue.main.sync {
                self.handle = newHandle
                self.activeDisplayID = newHandle.displayID
                self.activeSpec = spec
                resolvedDisplayID = newHandle.displayID
            }
        }

        placeAndRestoreFromBackgroundThread(
            preSnapshot: preSnapshot,
            virtualDisplayID: resolvedDisplayID,
            spec: spec
        )
    }

    private func applySpecOnMainThread(
        _ spec: ComputedVirtualDisplaySpec,
        displayName: String
    ) throws {
        guard displayDriver.isRuntimeSupported() else {
            throw VirtualDisplayError.runtimeUnsupported
        }

        if let currentSpec = activeSpec,
           currentSpec == spec,
           let existingHandle = handle,
           existingHandle.displayID != kCGNullDirectDisplay {
            return
        }

        let preSnapshot = arrangementController.activeDisplaysSnapshot(excluding: activeDisplayID)

        var reusedExistingDisplay = false
        if let existingHandle = handle, existingHandle.displayID != kCGNullDirectDisplay {
            if displayDriver.activateModesOnMainThread(on: existingHandle, spec: spec) {
                pendingPostDestroyWorkItem?.cancel()
                pendingPostDestroyWorkItem = nil
                lastPlacementSnapshot = preSnapshot
                self.activeSpec = spec
                self.activeDisplayID = existingHandle.displayID
                reusedExistingDisplay = true
            }
        }

        if !reusedExistingDisplay {
            let hadActiveDisplay = invalidateActiveDisplayOnMainThread()
            if hadActiveDisplay {
                lastPlacementSnapshot = preSnapshot
            }
            timingHooks.waitAfterDestroyOnMainThread()

            serialCounter += 1
            let params = makeCreationParameters(spec: spec, displayName: displayName, serialNumber: serialCounter)
            guard let newHandle = displayDriver.createDisplay(params) else {
                if hadActiveDisplay {
                    schedulePostDestroyRestoreCheckOnMainThread()
                }
                throw VirtualDisplayError.creationFailed
            }

            createdDisplayGeneration &+= 1
            pendingPostDestroyWorkItem?.cancel()
            pendingPostDestroyWorkItem = nil
            lastPlacementSnapshot = preSnapshot

            guard displayDriver.activateModesOnMainThread(on: newHandle, spec: spec) else {
                newHandle.invalidate()
                timingHooks.waitAfterFailedActivationOnMainThread()
                schedulePostDestroyRestoreCheckOnMainThread()
                throw VirtualDisplayError.modeActivationFailed(width: spec.logicalWidth, height: spec.logicalHeight)
            }

            self.handle = newHandle
            self.activeDisplayID = newHandle.displayID
            self.activeSpec = spec
        }

        placeAndRestoreOnMainThread(
            preSnapshot: preSnapshot,
            virtualDisplayID: self.activeDisplayID,
            spec: spec
        )
    }

    private func makeCreationParameters(
        spec: ComputedVirtualDisplaySpec,
        displayName: String,
        serialNumber: UInt32
    ) -> VirtualDisplayCreationParameters {
        let maxW = max(spec.pixelWidth, Self.maximumFramebufferEdgePixels)
        let maxH = max(spec.pixelHeight, Self.maximumFramebufferEdgePixels)
        let physicalMM = (spec.orientation == .landscape)
            ? CGSize(width: 155, height: 75)
            : CGSize(width: 75, height: 155)
        return VirtualDisplayCreationParameters(
            name: displayName,
            vendorID: Self.koalaVirtualDisplayVendorID,
            productID: 0x1000 + serialNumber,
            serialNumber: serialNumber,
            maxPixelsWide: min(maxW, 2840),
            maxPixelsHigh: min(maxH, 2840),
            sizeInMillimeters: physicalMM
        )
    }

    private func placeAndRestoreOnMainThread(
        preSnapshot: [DisplayArrangementSnapshotItem],
        virtualDisplayID: CGDirectDisplayID,
        spec: ComputedVirtualDisplaySpec
    ) {
        switch executePlacementTransactionOnMainThread(
            preSnapshot: preSnapshot,
            virtualDisplayID: virtualDisplayID,
            spec: spec
        ) {
        case .succeeded(let plan):
            waitForPlacementToSettle(
                plan: plan,
                pollStep: timingHooks.placementPollStepOnMainThread
            )
            logPlacementSuccess(plan)
        case .failed:
            break
        }
    }

    private func placeAndRestoreFromBackgroundThread(
        preSnapshot: [DisplayArrangementSnapshotItem],
        virtualDisplayID: CGDirectDisplayID,
        spec: ComputedVirtualDisplaySpec
    ) {
        let outcome = DispatchQueue.main.sync {
            self.executePlacementTransactionOnMainThread(
                preSnapshot: preSnapshot,
                virtualDisplayID: virtualDisplayID,
                spec: spec
            )
        }
        switch outcome {
        case .succeeded(let plan):
            waitForPlacementToSettle(
                plan: plan,
                pollStep: timingHooks.placementPollStepOnBackgroundThread
            )
            logPlacementSuccess(plan)
        case .failed:
            break
        }
    }

    private func executePlacementTransactionOnMainThread(
        preSnapshot: [DisplayArrangementSnapshotItem],
        virtualDisplayID: CGDirectDisplayID,
        spec: ComputedVirtualDisplaySpec
    ) -> PlacementTransactionOutcome {
        let currentDisplays = arrangementController.activeDisplaysSnapshot(excluding: kCGNullDirectDisplay)
        let virtualSize = CGSize(
            width: Double(spec.logicalWidth),
            height: Double(spec.logicalHeight)
        )
        let plan = VirtualDisplayPlacementPlanner.makePlacementPlan(
            preSnapshot: preSnapshot,
            currentDisplays: currentDisplays,
            virtualDisplayID: virtualDisplayID,
            virtualDisplaySize: virtualSize
        )
        var adjustments: [DisplayOriginAdjustment] = []
        adjustments.reserveCapacity(1 + plan.entityRestorations.count)
        adjustments.append(
            DisplayOriginAdjustment(displayID: virtualDisplayID, origin: plan.virtualDisplayOrigin)
        )
        adjustments.append(contentsOf: plan.entityRestorations)

        switch executeOriginAdjustmentsTransactionOnMainThread(adjustments) {
        case .success:
            return .succeeded(plan)
        case .failure(let error):
            logPlacementFailure(error)
            return .failed(error)
        }
    }

    /// 执行一次显示器位置配置事务（.forSession）。
    /// - Note: 根据 CoreGraphics `CGDisplayConfiguration.h` 契约：
    ///   - `CGConfigureDisplayOrigin` 任一步返回错误时调用 `CGCancelDisplayConfiguration` 取消并释放句柄；
    ///   - `CGBeginDisplayConfiguration` 失败时尚未生成有效句柄；
    ///   - `CGCompleteDisplayConfiguration` 返回时句柄已失效（"On return, the configuration is no longer valid"），不再二次 cancel。
    private func executeOriginAdjustmentsTransactionOnMainThread(
        _ adjustments: [DisplayOriginAdjustment]
    ) -> OriginAdjustmentsResult {
        let token: DisplayConfigurationToken
        switch arrangementController.beginConfiguration() {
        case .success(let beganToken):
            token = beganToken
        case .failure(let error):
            return .failure(error)
        }

        for adjustment in adjustments {
            let error = arrangementController.configureDisplayOrigin(
                token,
                displayID: adjustment.displayID,
                x: adjustment.origin.x,
                y: adjustment.origin.y
            )
            if error != .success {
                _ = arrangementController.cancelConfiguration(token)
                return .failure(error)
            }
        }

        let completeError = arrangementController.completeConfiguration(token, option: .forSession)
        if completeError != .success {
            return .failure(completeError)
        }
        return .success
    }

    private func waitForPlacementToSettle(
        plan: VirtualDisplayPlacementPlan,
        pollStep: () -> Void
    ) {
        let initialDisplays = arrangementController.activeDisplaysSnapshot(excluding: kCGNullDirectDisplay)
        if VirtualDisplayPlacementPlanner.isPlacementSettled(plan, currentDisplays: initialDisplays) {
            return
        }
        let deadline = timingHooks.now().addingTimeInterval(Self.placementSettleTimeoutSeconds)
        while timingHooks.now() < deadline {
            pollStep()
            let currentDisplays = arrangementController.activeDisplaysSnapshot(excluding: kCGNullDirectDisplay)
            if VirtualDisplayPlacementPlanner.isPlacementSettled(plan, currentDisplays: currentDisplays) {
                return
            }
        }
    }

    private func logPlacementSuccess(_ plan: VirtualDisplayPlacementPlan) {
        let origin = plan.virtualDisplayOrigin
        let restoredCount = plan.entityRestorations.count
        logHandler("[Display] 虚拟显示器放在全部显示器右侧 origin=(\(origin.x),\(origin.y))，还原了 \(restoredCount) 块被移动的实体屏")
    }

    private func logPlacementFailure(_ error: CGError) {
        logHandler("[Display] 摆放虚拟显示器失败：\(error.rawValue)，排列由 macOS 决定")
    }

    public func currentBounds() -> CGRect? {
        guard activeDisplayID != kCGNullDirectDisplay else { return nil }
        return arrangementController.displayBounds(of: activeDisplayID)
    }

    public func currentConfigurationPayload(activeCodec: VideoCodecKind) -> DisplayConfigurationPayload {
        let displayID = activeDisplayID
        let currentMode = (displayID != kCGNullDirectDisplay) ? displayDriver.currentDisplayMode(displayID: displayID) : nil
        let logicalW = Double(currentMode?.width ?? Int(activeSpec?.logicalWidth ?? 526))
        let logicalH = Double(currentMode?.height ?? Int(activeSpec?.logicalHeight ?? 1068))
        let pixelW = UInt32(currentMode?.pixelWidth ?? Int(activeSpec?.pixelWidth ?? 1052))
        let pixelH = UInt32(currentMode?.pixelHeight ?? Int(activeSpec?.pixelHeight ?? 2136))
        let scale = logicalW > 0 ? (Double(pixelW) / logicalW) : 2.0
        let hz = (currentMode?.refreshRate ?? 0) > 0 ? (currentMode?.refreshRate ?? 60.0) : 60.0
        return DisplayConfigurationPayload(
            displayIdentifier: displayID,
            logicalWidth: logicalW,
            logicalHeight: logicalH,
            pixelWidth: pixelW,
            pixelHeight: pixelH,
            backingScaleFactor: scale,
            refreshRate: hz,
            orientation: activeSpec?.orientation ?? .portrait,
            displaySizeTier: activeSpec?.displaySizeTier ?? .standard,
            activeCodec: activeCodec
        )
    }

    @discardableResult
    private func invalidateActiveDisplayOnMainThread() -> Bool {
        let hadDisplay = (handle != nil) || (activeDisplayID != kCGNullDirectDisplay)
        handle?.invalidate()
        handle = nil
        activeDisplayID = kCGNullDirectDisplay
        activeSpec = nil
        return hadDisplay
    }

    private func schedulePostDestroyRestoreCheckOnMainThread() {
        pendingPostDestroyWorkItem?.cancel()
        let expectedGeneration = createdDisplayGeneration
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.performPostDestroyRestoreCheckOnMainThread(expectedGeneration: expectedGeneration)
        }
        pendingPostDestroyWorkItem = workItem
        timingHooks.scheduleOnMainAfter(Self.postDestroyCheckDelaySeconds) { [weak workItem] in
            guard let workItem, !workItem.isCancelled else { return }
            workItem.perform()
        }
    }

    private func performPostDestroyRestoreCheckOnMainThread(expectedGeneration: UInt64) {
        pendingPostDestroyWorkItem = nil
        guard createdDisplayGeneration == expectedGeneration,
              activeDisplayID == kCGNullDirectDisplay,
              handle == nil,
              let snapshot = lastPlacementSnapshot else {
            return
        }

        let currentDisplays = arrangementController.activeDisplaysSnapshot(excluding: kCGNullDirectDisplay)
        let restorations = VirtualDisplayPlacementPlanner.entityRestorations(
            from: snapshot,
            currentDisplays: currentDisplays,
            excludingDisplayID: kCGNullDirectDisplay
        )
        guard !restorations.isEmpty else {
            return
        }

        switch executeOriginAdjustmentsTransactionOnMainThread(restorations) {
        case .success:
            logHandler("[Display] 虚拟显示器销毁后还原了 \(restorations.count) 块被移动的实体屏")
        case .failure(let error):
            logHandler("[Display] 虚拟显示器销毁后还原实体屏失败：\(error.rawValue)")
        }
    }

    public func destroy() {
        let cleanup = {
            let hadDisplay = self.invalidateActiveDisplayOnMainThread()
            if hadDisplay, self.lastPlacementSnapshot != nil {
                self.schedulePostDestroyRestoreCheckOnMainThread()
            }
        }
        if Thread.isMainThread {
            cleanup()
        } else {
            DispatchQueue.main.sync(execute: cleanup)
        }
    }
}
