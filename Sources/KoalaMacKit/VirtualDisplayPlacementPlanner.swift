import CoreGraphics
import Foundation

public struct DisplayOriginPoint: Equatable, Sendable {
    public var x: Int32
    public var y: Int32

    public init(x: Int32, y: Int32) {
        self.x = x
        self.y = y
    }

    public init(rounding point: CGPoint) {
        self.x = Int32(point.x.rounded())
        self.y = Int32(point.y.rounded())
    }

    public var cgPoint: CGPoint {
        CGPoint(x: CGFloat(x), y: CGFloat(y))
    }
}

public struct DisplayArrangementSnapshotItem: Equatable, Sendable {
    public var displayID: CGDirectDisplayID
    public var bounds: CGRect
    public var isKoalaVirtualDisplay: Bool
    public var isMirrorSubordinate: Bool

    public init(
        displayID: CGDirectDisplayID,
        bounds: CGRect,
        isKoalaVirtualDisplay: Bool = false,
        isMirrorSubordinate: Bool = false
    ) {
        self.displayID = displayID
        self.bounds = bounds
        self.isKoalaVirtualDisplay = isKoalaVirtualDisplay
        self.isMirrorSubordinate = isMirrorSubordinate
    }

    public var originPoint: DisplayOriginPoint {
        DisplayOriginPoint(rounding: bounds.origin)
    }
}

public struct DisplayOriginAdjustment: Equatable, Sendable {
    public var displayID: CGDirectDisplayID
    public var origin: DisplayOriginPoint

    public init(displayID: CGDirectDisplayID, origin: DisplayOriginPoint) {
        self.displayID = displayID
        self.origin = origin
    }
}

public struct VirtualDisplayPlacementPlan: Equatable, Sendable {
    public var virtualDisplayID: CGDirectDisplayID
    public var virtualDisplayOrigin: DisplayOriginPoint
    public var virtualDisplaySize: CGSize
    public var entityRestorations: [DisplayOriginAdjustment]

    public init(
        virtualDisplayID: CGDirectDisplayID,
        virtualDisplayOrigin: DisplayOriginPoint,
        virtualDisplaySize: CGSize,
        entityRestorations: [DisplayOriginAdjustment]
    ) {
        self.virtualDisplayID = virtualDisplayID
        self.virtualDisplayOrigin = virtualDisplayOrigin
        self.virtualDisplaySize = virtualDisplaySize
        self.entityRestorations = entityRestorations
    }

    public var virtualDisplayTargetBounds: CGRect {
        CGRect(origin: virtualDisplayOrigin.cgPoint, size: virtualDisplaySize)
    }
}

public enum VirtualDisplayPlacementPlanner {
    /// 计算虚拟显示器放在全部显示器最右侧时的目标 origin：
    /// - x 取所有非镜像从属显示器的 maxX 最大值；
    /// - y 取 maxX 最大的那块显示器的 minY（顶端对齐；若有多块并列最大，取 minY 最小的那块）；
    /// - 坐标四舍五入取整到整数。
    public static func targetOrigin(
        forVirtualDisplaySize virtualDisplaySize: CGSize,
        among snapshot: [DisplayArrangementSnapshotItem]
    ) -> DisplayOriginPoint {
        _ = virtualDisplaySize
        let candidates = snapshot.filter { item in
            !item.isMirrorSubordinate && !item.bounds.isNull && item.bounds.width > 0 && item.bounds.height > 0
        }
        guard !candidates.isEmpty else {
            return DisplayOriginPoint(x: 0, y: 0)
        }

        var bestMaxX: Int32 = .min
        var bestMinY: Int32 = .max
        var found = false

        for item in candidates {
            let candidateMaxX = Int32(item.bounds.maxX.rounded())
            let candidateMinY = Int32(item.bounds.minY.rounded())
            if !found || candidateMaxX > bestMaxX {
                bestMaxX = candidateMaxX
                bestMinY = candidateMinY
                found = true
            } else if candidateMaxX == bestMaxX && candidateMinY < bestMinY {
                bestMinY = candidateMinY
            }
        }

        return found ? DisplayOriginPoint(x: bestMaxX, y: bestMinY) : DisplayOriginPoint(x: 0, y: 0)
    }

    /// 找出快照中「仍然在线、不是 0x5053 Koala 虚拟屏、不是镜像从属屏、当前 origin 与快照不同」的实体屏还原项。
    public static func entityRestorations(
        from snapshot: [DisplayArrangementSnapshotItem],
        currentDisplays: [DisplayArrangementSnapshotItem],
        excludingDisplayID: CGDirectDisplayID = kCGNullDirectDisplay
    ) -> [DisplayOriginAdjustment] {
        var currentByID: [CGDirectDisplayID: DisplayArrangementSnapshotItem] = [:]
        currentByID.reserveCapacity(currentDisplays.count)
        for item in currentDisplays {
            currentByID[item.displayID] = item
        }

        var restorations: [DisplayOriginAdjustment] = []
        for saved in snapshot {
            if excludingDisplayID != kCGNullDirectDisplay && saved.displayID == excludingDisplayID {
                continue
            }
            guard !saved.isKoalaVirtualDisplay,
                  !saved.isMirrorSubordinate,
                  let current = currentByID[saved.displayID],
                  !current.isKoalaVirtualDisplay,
                  !current.isMirrorSubordinate else {
                continue
            }
            let savedOrigin = saved.originPoint
            if current.originPoint != savedOrigin {
                restorations.append(
                    DisplayOriginAdjustment(displayID: saved.displayID, origin: savedOrigin)
                )
            }
        }
        return restorations
    }

    /// 生成一次摆放事务的完整计划（包含虚拟屏目标位置与需还原的实体屏列表）。
    public static func makePlacementPlan(
        preSnapshot: [DisplayArrangementSnapshotItem],
        currentDisplays: [DisplayArrangementSnapshotItem],
        virtualDisplayID: CGDirectDisplayID,
        virtualDisplaySize: CGSize
    ) -> VirtualDisplayPlacementPlan {
        let target = targetOrigin(
            forVirtualDisplaySize: virtualDisplaySize,
            among: preSnapshot
        )
        let restorations = entityRestorations(
            from: preSnapshot,
            currentDisplays: currentDisplays,
            excludingDisplayID: virtualDisplayID
        )
        return VirtualDisplayPlacementPlan(
            virtualDisplayID: virtualDisplayID,
            virtualDisplayOrigin: target,
            virtualDisplaySize: virtualDisplaySize,
            entityRestorations: restorations
        )
    }

    /// 检查配置事务提交后位置是否均已生效：
    /// 虚拟屏在线且 origin 等于目标位置，且所有需还原且仍在线的实体屏 origin 均已回到快照位置。
    public static func isPlacementSettled(
        _ plan: VirtualDisplayPlacementPlan,
        currentDisplays: [DisplayArrangementSnapshotItem]
    ) -> Bool {
        var currentByID: [CGDirectDisplayID: DisplayArrangementSnapshotItem] = [:]
        currentByID.reserveCapacity(currentDisplays.count)
        for item in currentDisplays {
            currentByID[item.displayID] = item
        }

        guard let virtualCurrent = currentByID[plan.virtualDisplayID],
              virtualCurrent.originPoint == plan.virtualDisplayOrigin else {
            return false
        }

        for restoration in plan.entityRestorations {
            if let entityCurrent = currentByID[restoration.displayID],
               entityCurrent.originPoint != restoration.origin {
                return false
            }
        }
        return true
    }
}

internal struct DisplayConfigurationToken: Equatable {
    let rawConfig: CGDisplayConfigRef?
    let fakeID: UInt64

    init(rawConfig: CGDisplayConfigRef) {
        self.rawConfig = rawConfig
        self.fakeID = 0
    }

    init(fakeID: UInt64) {
        self.rawConfig = nil
        self.fakeID = fakeID
    }
}

internal enum DisplayConfigurationBeginResult: Equatable {
    case success(DisplayConfigurationToken)
    case failure(CGError)
}

internal protocol DisplayArrangementControlling {
    func activeDisplaysSnapshot(excluding excludedDisplayID: CGDirectDisplayID) -> [DisplayArrangementSnapshotItem]
    func displayBounds(of displayID: CGDirectDisplayID) -> CGRect
    func beginConfiguration() -> DisplayConfigurationBeginResult
    func configureDisplayOrigin(
        _ token: DisplayConfigurationToken,
        displayID: CGDirectDisplayID,
        x: Int32,
        y: Int32
    ) -> CGError
    func completeConfiguration(
        _ token: DisplayConfigurationToken,
        option: CGConfigureOption
    ) -> CGError
    @discardableResult
    func cancelConfiguration(_ token: DisplayConfigurationToken) -> CGError
}

internal struct SystemDisplayArrangementController: DisplayArrangementControlling {
    func activeDisplaysSnapshot(excluding excludedDisplayID: CGDirectDisplayID) -> [DisplayArrangementSnapshotItem] {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return []
        }
        let capacity = displayCount + 4
        var identifiers = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: Int(capacity))
        var actualCount: UInt32 = 0
        guard CGGetActiveDisplayList(capacity, &identifiers, &actualCount) == .success else {
            return []
        }

        var items: [DisplayArrangementSnapshotItem] = []
        items.reserveCapacity(Int(actualCount))
        for identifier in identifiers.prefix(Int(actualCount)) {
            guard identifier != kCGNullDirectDisplay else { continue }
            if excludedDisplayID != kCGNullDirectDisplay && identifier == excludedDisplayID {
                continue
            }
            let bounds = CGDisplayBounds(identifier)
            let isKoala = CGDisplayVendorNumber(identifier) == VirtualDisplayManager.koalaVirtualDisplayVendorID
            let isMirrorSubordinate = CGDisplayMirrorsDisplay(identifier) != kCGNullDirectDisplay
            items.append(
                DisplayArrangementSnapshotItem(
                    displayID: identifier,
                    bounds: bounds,
                    isKoalaVirtualDisplay: isKoala,
                    isMirrorSubordinate: isMirrorSubordinate
                )
            )
        }
        return items
    }

    func displayBounds(of displayID: CGDirectDisplayID) -> CGRect {
        CGDisplayBounds(displayID)
    }

    func beginConfiguration() -> DisplayConfigurationBeginResult {
        var config: CGDisplayConfigRef?
        let error = CGBeginDisplayConfiguration(&config)
        guard error == .success else {
            return .failure(error)
        }
        guard let config else {
            return .failure(.failure)
        }
        return .success(DisplayConfigurationToken(rawConfig: config))
    }

    func configureDisplayOrigin(
        _ token: DisplayConfigurationToken,
        displayID: CGDirectDisplayID,
        x: Int32,
        y: Int32
    ) -> CGError {
        CGConfigureDisplayOrigin(token.rawConfig, displayID, x, y)
    }

    func completeConfiguration(
        _ token: DisplayConfigurationToken,
        option: CGConfigureOption
    ) -> CGError {
        CGCompleteDisplayConfiguration(token.rawConfig, option)
    }

    @discardableResult
    func cancelConfiguration(_ token: DisplayConfigurationToken) -> CGError {
        CGCancelDisplayConfiguration(token.rawConfig)
    }
}
