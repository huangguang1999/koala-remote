import Foundation
import IOKit.pwr_mgt

/// 管理「接电源时不让 Mac 睡眠」电源断言（`kIOPMAssertionTypePreventSystemSleep`，等价于 `caffeinate -s`）。
/// 重复开启与重复关闭均为幂等操作；实例销毁时自动释放断言。
public final class KeepAwakeAssertionController: @unchecked Sendable {
    public static let defaultAssertionName = "Koala: keep this Mac awake on AC power for remote access"
    public static let assertionTypeString = kIOPMAssertionTypePreventSystemSleep

    private let lock = NSLock()
    private let assertionName: String
    private var assertionID: IOPMAssertionID = IOPMAssertionID(0)
    private var enabled = false

    public init(assertionName: String = KeepAwakeAssertionController.defaultAssertionName) {
        self.assertionName = assertionName
    }

    deinit {
        setEnabled(false)
    }

    public var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    public var currentAssertionID: IOPMAssertionID {
        lock.lock()
        defer { lock.unlock() }
        return assertionID
    }

    /// 幂等地开启或关闭防系统睡眠断言。
    @discardableResult
    public func setEnabled(_ shouldEnable: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if shouldEnable {
            if enabled {
                return true
            }
            var createdID = IOPMAssertionID(0)
            let status = IOPMAssertionCreateWithName(
                Self.assertionTypeString as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                assertionName as CFString,
                &createdID
            )
            guard status == kIOReturnSuccess, createdID != IOPMAssertionID(0) else {
                return false
            }
            assertionID = createdID
            enabled = true
            return true
        } else {
            if !enabled {
                return true
            }
            if assertionID != IOPMAssertionID(0) {
                IOPMAssertionRelease(assertionID)
                assertionID = IOPMAssertionID(0)
            }
            enabled = false
            return true
        }
    }

    /// 使用 `IOPMCopyAssertionsByProcess` 读取指定进程当前持有的全部电源断言字典。
    public static func copyAssertions(
        forProcessIdentifier pid: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> [[String: Any]] {
        var unmanagedByPID: Unmanaged<CFDictionary>?
        let status = IOPMCopyAssertionsByProcess(&unmanagedByPID)
        guard status == kIOReturnSuccess,
              let assertionsByPID = unmanagedByPID?.takeRetainedValue() else {
            return []
        }

        var pidValue = Int32(pid)
        guard let pidNumber = CFNumberCreate(kCFAllocatorDefault, .sInt32Type, &pidValue),
              let rawArray = CFDictionaryGetValue(
                  assertionsByPID,
                  Unmanaged.passUnretained(pidNumber).toOpaque()
              ) else {
            return []
        }

        let cfArray = Unmanaged<CFArray>.fromOpaque(rawArray).takeUnretainedValue()
        return (cfArray as? [[String: Any]]) ?? []
    }

    /// 查询指定进程当前是否持有匹配名称与类型的防睡眠断言。
    public static func matchingAssertionCount(
        forProcessIdentifier pid: pid_t = ProcessInfo.processInfo.processIdentifier,
        assertionName: String = KeepAwakeAssertionController.defaultAssertionName
    ) -> Int {
        let assertions = copyAssertions(forProcessIdentifier: pid)
        return assertions.filter { entry in
            let type = entry[kIOPMAssertionTypeKey] as? String
            let name = entry[kIOPMAssertionNameKey] as? String
            return type == Self.assertionTypeString && name == assertionName
        }.count
    }
}
