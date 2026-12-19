import XCTest
import AppKit
@testable import KoalaMacKit

/// 菜单栏版 Koala 在 MacBook 上闪退：手机请求拉取 Koala 自己时，代码把菜单栏图标所在窗口的编号
/// （2^32 这类超出 UInt32 的值）直接转成 UInt32，触发运行时错误。
final class OwnWindowNumberTests: XCTestCase {
    func testCGWindowIdentifierConversionRejectsOutOfRangeNumbers() {
        XCTAssertNil(WindowAndApplicationManager.cgWindowIdentifier(fromWindowNumber: 4_294_967_296))
        XCTAssertNil(WindowAndApplicationManager.cgWindowIdentifier(fromWindowNumber: 8_589_934_592))
        XCTAssertNil(WindowAndApplicationManager.cgWindowIdentifier(fromWindowNumber: 0))
        XCTAssertNil(WindowAndApplicationManager.cgWindowIdentifier(fromWindowNumber: -1))
        XCTAssertEqual(WindowAndApplicationManager.cgWindowIdentifier(fromWindowNumber: 40_625), 40_625)
        XCTAssertEqual(
            WindowAndApplicationManager.cgWindowIdentifier(fromWindowNumber: Int(UInt32.max)),
            UInt32.max
        )
    }

    func testMovableOwnWindowsKeepsOnlyVisibleNormalLevelWindowsWithValidNumbers() {
        let snapshots = [
            WindowAndApplicationManager.OwnWindowSnapshot(windowNumber: 4_294_967_296, isVisible: true, level: .statusBar, title: ""),
            WindowAndApplicationManager.OwnWindowSnapshot(windowNumber: 8_589_934_592, isVisible: true, level: .normal, title: "越界编号"),
            WindowAndApplicationManager.OwnWindowSnapshot(windowNumber: 501, isVisible: true, level: .popUpMenu, title: "菜单"),
            WindowAndApplicationManager.OwnWindowSnapshot(windowNumber: 502, isVisible: false, level: .normal, title: "已隐藏"),
            WindowAndApplicationManager.OwnWindowSnapshot(windowNumber: 503, isVisible: true, level: .normal, title: "设置 Koala")
        ]
        let movable = WindowAndApplicationManager.movableOwnWindows(from: snapshots)
        XCTAssertEqual(movable.map(\.windowIdentifier), [503])
        XCTAssertEqual(movable.map(\.title), ["设置 Koala"])
    }

    /// 真实 AppKit：进程里有菜单栏图标时，列本进程可拉取窗口不能闪退，也不能把菜单栏图标窗口当成可拉取窗口。
    func testListingOwnWindowsWithStatusItemDoesNotCrashAndSkipsStatusBarWindow() throws {
        _ = NSApplication.shared
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "KT"
        defer { NSStatusBar.system.removeStatusItem(statusItem) }
        let window = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: 220, height: 140),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = "OwnWindowNumberTests"
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))

        let statusBarWindowNumbers = Set(
            NSApp.windows.filter { $0.level != .normal && $0.isVisible }.map(\.windowNumber)
        )
        let hasOutOfRangeNumber = NSApp.windows.contains { $0.windowNumber > Int(UInt32.max) }

        let listed = WindowAndApplicationManager.listVisibleOwnWindowIdentifiersAndTitles()
        XCTAssertTrue(listed.contains { Int($0.windowIdentifier) == window.windowNumber })
        XCTAssertFalse(listed.contains { statusBarWindowNumbers.contains(Int($0.windowIdentifier)) })
        // 记录本机是否真的出现了越界编号，便于判断这个测试有没有覆盖到闪退条件。
        print("[OwnWindowNumberTests] 本进程存在超出 UInt32 的窗口编号：\(hasOutOfRangeNumber)")
    }
}
