import Foundation
import AppKit
import CoreGraphics
import KoalaShared

public final class TestPatternEventLogger {
    public let logFileURL: URL
    private let writeQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("testlogger"), qos: .utility)
    private var fileHandle: FileHandle?

    public init(logFilePath: String) {
        self.logFileURL = URL(fileURLWithPath: logFilePath)
        let dir = logFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: logFilePath, contents: Data())
        self.fileHandle = try? FileHandle(forWritingTo: logFileURL)
    }

    deinit {
        let handle = fileHandle
        writeQueue.sync {
            try? handle?.synchronize()
            try? handle?.close()
        }
    }

    public func log(_ line: String) {
        let timestamp = String(format: "%.3f", Date().timeIntervalSince1970)
        let formatted = "[\(timestamp)] \(line)\n"
        guard let data = formatted.data(using: .utf8) else { return }
        writeQueue.async { [weak self] in
            try? self?.fileHandle?.write(contentsOf: data)
        }
    }

    public func flushSync() {
        writeQueue.sync {
            try? fileHandle?.synchronize()
        }
    }
}

private final class TestPatternTrackingView: NSView {
    weak var ownerController: TestPatternWindowController?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        ownerController?.recordMouseEvent(event, kind: "CLICK", button: "left")
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        ownerController?.recordMouseEvent(event, kind: "CLICK", button: "right")
        super.rightMouseDown(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        ownerController?.recordMouseEvent(event, kind: "CLICK", button: "middle")
        super.otherMouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        ownerController?.recordMouseEvent(event, kind: "DRAG", button: "left")
        super.mouseDragged(with: event)
    }
}

private final class ContextMenuTestAreaView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    var labelText: String = "右键菜单测试区（右键按住测试菜单 A / B / C / D）" {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let insetBounds = bounds.insetBy(dx: 1, dy: 1)
        let roundedPath = NSBezierPath(roundedRect: insetBounds, xRadius: 8, yRadius: 8)
        NSColor(calibratedRed: 0.95, green: 0.92, blue: 1.0, alpha: 1.0).setFill()
        roundedPath.fill()
        NSColor.systemPurple.setStroke()
        roundedPath.lineWidth = 2.0
        roundedPath.stroke()

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
            .foregroundColor: NSColor(calibratedRed: 0.28, green: 0.12, blue: 0.52, alpha: 1.0),
            .paragraphStyle: paragraph
        ]
        let textSize = (labelText as NSString).size(withAttributes: attrs)
        let textRect = NSRect(
            x: 10,
            y: max(4, (bounds.height - textSize.height) * 0.5),
            width: max(20, bounds.width - 20),
            height: textSize.height
        )
        (labelText as NSString).draw(in: textRect, withAttributes: attrs)
    }
}

private final class LoggingScrollView: NSScrollView {
    weak var ownerController: TestPatternWindowController?

    override func scrollWheel(with event: NSEvent) {
        let tEnterNs = DispatchTime.now().uptimeNanoseconds
        super.scrollWheel(with: event)
        contentView.displayIfNeeded()
        CATransaction.flush()
        let tCommitNs = DispatchTime.now().uptimeNanoseconds
        ownerController?.recordScrollEvent(
            event,
            currentOffsetY: contentView.bounds.origin.y,
            enterUptimeNs: tEnterNs,
            commitUptimeNs: tCommitNs
        )
    }
}

private final class StripedListDocumentView: NSView {
    let rowCount = 120
    let rowHeight: CGFloat = 34.0

    override var isFlipped: Bool { true }

    init(width: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: CGFloat(rowCount) * rowHeight))
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let firstRow = max(0, Int(floor(dirtyRect.minY / rowHeight)))
        let lastRow = min(rowCount - 1, Int(ceil(dirtyRect.maxY / rowHeight)))
        guard firstRow <= lastRow else { return }

        for index in firstRow...lastRow {
            let rowRect = NSRect(
                x: 0,
                y: CGFloat(index) * rowHeight,
                width: bounds.width,
                height: rowHeight
            )
            let isEven = (index % 2 == 0)
            let bgColor = isEven
                ? NSColor(calibratedRed: 0.95, green: 0.97, blue: 1.0, alpha: 1.0)
                : NSColor(calibratedRed: 0.86, green: 0.91, blue: 0.98, alpha: 1.0)
            bgColor.setFill()
            rowRect.fill()

            // High-contrast color marker bar on the left so every scroll step changes luma deterministically
            let stripeColors: [NSColor] = [.systemBlue, .systemOrange, .systemGreen, .systemPurple]
            stripeColors[index % stripeColors.count].setFill()
            NSRect(x: 4, y: rowRect.minY + 4, width: 10, height: rowHeight - 8).fill()

            let text = String(format: "第 %03d 行 — 示例应用与示例浏览器实时任务流 Row #%03d", index + 1, index + 1)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: isEven ? .regular : .semibold),
                .foregroundColor: NSColor(calibratedWhite: 0.1, alpha: 1.0)
            ]
            (text as NSString).draw(at: NSPoint(x: 22, y: rowRect.minY + 8), withAttributes: attrs)
        }
    }
}

public final class TestPatternWindowController: NSObject, NSTextFieldDelegate, NSMenuDelegate {
    public static let contextMenuItemTitles: [String] = ["菜单项 A", "菜单项 B", "菜单项 C", "菜单项 D"]

    public let logger: TestPatternEventLogger
    public let minimumContentWidth: Double?
    public private(set) var window: NSWindow?
    private var virtualDisplayID: CGDirectDisplayID = kCGNullDirectDisplay

    private var rootView: TestPatternTrackingView?
    private var statusLabel: NSTextField?
    private var actionButton: NSButton?
    private var inputTextField: NSTextField?
    private var contextMenuTestAreaView: ContextMenuTestAreaView?
    private var contextMenu: NSMenu?
    private var scrollView: LoggingScrollView?
    private var listDocumentView: StripedListDocumentView?
    private var buttonClickCounter: Int = 0
    private var eventMonitor: Any?

    public init(logFilePath: String, minimumContentWidth: Double? = nil) {
        self.logger = TestPatternEventLogger(logFilePath: logFilePath)
        self.minimumContentWidth = minimumContentWidth
        super.init()
    }

    /// Computes the target window frame anchored at `targetFrame.origin` while respecting an optional
    /// `--test-window-min-width` constraint. When `minimumContentWidth` is nil, returns `targetFrame` unchanged.
    public static func constrainedWindowFrame(for targetFrame: NSRect, minimumContentWidth: Double?) -> NSRect {
        guard let minWidth = minimumContentWidth, minWidth.isFinite, minWidth > 0 else {
            return targetFrame
        }
        return NSRect(
            x: targetFrame.origin.x,
            y: targetFrame.origin.y,
            width: max(targetFrame.width, CGFloat(minWidth)),
            height: targetFrame.height
        )
    }

    public static func applyMinimumContentWidth(_ minimumContentWidth: Double?, to window: NSWindow) {
        guard let minWidth = minimumContentWidth, minWidth.isFinite, minWidth > 0 else {
            return
        }
        let minHeight = max(window.contentMinSize.height, 240)
        window.contentMinSize = NSSize(width: CGFloat(minWidth), height: minHeight)
    }

    deinit {
        close()
    }

    public func presentOnVirtualDisplay(displayID: CGDirectDisplayID) {
        let work: () -> Void = { [self] in
            self.virtualDisplayID = displayID
            guard let targetScreen = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32) == displayID
            }) else {
                self.logger.log("[ERROR] 未找到虚拟显示器对应的 NSScreen id=\(displayID)")
                return
            }

            let visibleFrame = targetScreen.visibleFrame
            let effectiveFrame = Self.constrainedWindowFrame(
                for: visibleFrame,
                minimumContentWidth: self.minimumContentWidth
            )
            if self.window == nil {
                self.buildWindow(initialFrame: effectiveFrame)
            }
            guard let win = self.window else { return }
            Self.applyMinimumContentWidth(self.minimumContentWidth, to: win)
            win.setFrame(effectiveFrame, display: true)
            self.layoutSubviews(for: win.contentView?.bounds.size ?? effectiveFrame.size)
            NSApp?.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            win.orderFrontRegardless()
            win.displayIfNeeded()
            self.logLayoutCoordinates()
            self.logger.flushSync()
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync(execute: work)
        }
    }

    public func isWindowOnScreen() -> Bool {
        var winNum: Int = -1
        let readNum = { winNum = self.window?.windowNumber ?? -1 }
        if Thread.isMainThread { readNum() } else { DispatchQueue.main.sync(execute: readNum) }
        guard winNum > 0,
              let infoList = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(winNum)) as? [[String: Any]],
              let first = infoList.first else {
            return false
        }
        return (first[kCGWindowIsOnscreen as String] as? Bool) ?? false
    }

    public func refreshFrameAndForceRedraw() {
        let work: () -> Void = { [self] in
            guard let win = self.window else { return }
            if let refreshedScreen = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32) == self.virtualDisplayID
            }) {
                let isAnchoredOnVirtual = refreshedScreen.frame.contains(
                    NSPoint(x: win.frame.minX + 10, y: win.frame.midY)
                )
                if isAnchoredOnVirtual {
                    let targetFrame = Self.constrainedWindowFrame(
                        for: refreshedScreen.visibleFrame,
                        minimumContentWidth: self.minimumContentWidth
                    )
                    if win.frame != targetFrame {
                        win.setFrame(targetFrame, display: true)
                        self.layoutSubviews(for: win.contentView?.bounds.size ?? targetFrame.size)
                    }
                }
            }
            NSApp?.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            win.orderFrontRegardless()
            self.rootView?.needsDisplay = true
            self.contextMenuTestAreaView?.needsDisplay = true
            self.listDocumentView?.needsDisplay = true
            win.display()
            CATransaction.flush()
            self.logLayoutCoordinates()
            self.logger.flushSync()
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync(execute: work)
        }
    }

    public func close() {
        let work = {
            if let monitor = self.eventMonitor {
                NSEvent.removeMonitor(monitor)
                self.eventMonitor = nil
            }
            self.window?.close()
            self.window = nil
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync(execute: work)
        }
    }

    private func buildWindow(initialFrame: NSRect) {
        let effectiveFrame = Self.constrainedWindowFrame(
            for: initialFrame,
            minimumContentWidth: minimumContentWidth
        )
        let win = NSWindow(
            contentRect: effectiveFrame,
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Koala 测试窗口"
        win.isReleasedWhenClosed = false
        win.backgroundColor = .white
        Self.applyMinimumContentWidth(minimumContentWidth, to: win)

        let container = TestPatternTrackingView(frame: NSRect(origin: .zero, size: effectiveFrame.size))
        container.ownerController = self
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.white.cgColor
        win.contentView = container
        self.rootView = container

        // Multi-size Chinese & English typography sample block
        let title20 = NSTextField(labelWithString: "Koala 测试窗口 Test 20pt")
        title20.font = NSFont.systemFont(ofSize: 20, weight: .bold)
        title20.textColor = .black
        title20.tag = 101
        container.addSubview(title20)

        let sub15 = NSTextField(labelWithString: "15pt 中英文混排：远程查看示例应用与示例浏览器清晰度验收")
        sub15.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        sub15.textColor = NSColor(calibratedWhite: 0.12, alpha: 1.0)
        sub15.tag = 102
        container.addSubview(sub15)

        let code12 = NSTextField(labelWithString: "12pt Monospace: CGVirtualDisplay @2x HiDPI | HEVC Low-Latency | 0123456789")
        code12.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        code12.textColor = NSColor(calibratedRed: 0.1, green: 0.25, blue: 0.55, alpha: 1.0)
        code12.tag = 103
        container.addSubview(code12)

        let small10 = NSTextField(labelWithString: "10pt 小字细节：敏捷的棕色狐狸跳过懒狗 The quick brown fox jumps over the lazy dog")
        small10.font = NSFont.systemFont(ofSize: 10, weight: .regular)
        small10.textColor = .darkGray
        small10.tag = 104
        container.addSubview(small10)

        let button = NSButton(title: "点击测试按钮 (0)", target: self, action: #selector(handleTestButtonPressed))
        button.bezelStyle = .rounded
        button.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        container.addSubview(button)
        self.actionButton = button

        let status = NSTextField(labelWithString: "状态：等待输入事件")
        status.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        status.textColor = .systemGreen
        container.addSubview(status)
        self.statusLabel = status

        let textField = NSTextField(string: "")
        textField.placeholderString = "点击此处输入中英文测试文字..."
        textField.font = NSFont.systemFont(ofSize: 14)
        textField.delegate = self
        container.addSubview(textField)
        self.inputTextField = textField

        let menu = NSMenu(title: "右键菜单测试")
        menu.delegate = self
        menu.autoenablesItems = false
        for title in Self.contextMenuItemTitles {
            let item = NSMenuItem(
                title: title,
                action: #selector(handleContextMenuItemSelected(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.isEnabled = true
            menu.addItem(item)
        }
        let menuArea = ContextMenuTestAreaView(frame: .zero)
        menuArea.wantsLayer = true
        menuArea.menu = menu
        container.addSubview(menuArea)
        self.contextMenu = menu
        self.contextMenuTestAreaView = menuArea

        let scroll = LoggingScrollView(frame: .zero)
        scroll.ownerController = self
        scroll.wantsLayer = true
        scroll.contentView.wantsLayer = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .white
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        scroll.scrollerStyle = .legacy
        scroll.borderType = .bezelBorder
        let doc = StripedListDocumentView(width: max(320, effectiveFrame.width - 32))
        doc.wantsLayer = true
        doc.layerContentsRedrawPolicy = .onSetNeedsDisplay
        scroll.documentView = doc
        container.addSubview(scroll)
        self.scrollView = scroll
        self.listDocumentView = doc

        // Local NSEvent monitor inside our own process to log exact click coordinates & key downs on any subview (including NSButton & NSTextField!)
        self.eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self = self, event.window === win else { return event }
            switch event.type {
            case .leftMouseDown:
                self.recordMouseEvent(event, kind: "CLICK", button: "left")
            case .rightMouseDown:
                self.recordMouseEvent(event, kind: "CLICK", button: "right")
            case .otherMouseDown:
                self.recordMouseEvent(event, kind: "CLICK", button: "middle")
            case .keyDown:
                self.logger.log("[KEY] keyCode=\(event.keyCode) chars=\(event.characters ?? "") mods=\(event.modifierFlags.rawValue)")
            default:
                break
            }
            return event
        }

        self.window = win
    }

    private func layoutSubviews(for contentSize: NSSize) {
        guard let container = rootView else { return }
        let pad: CGFloat = 16
        let usableW = max(260, contentSize.width - pad * 2)

        container.viewWithTag(101)?.frame = NSRect(x: pad, y: 12, width: usableW, height: 26)
        container.viewWithTag(102)?.frame = NSRect(x: pad, y: 42, width: usableW, height: 22)
        container.viewWithTag(103)?.frame = NSRect(x: pad, y: 66, width: usableW, height: 18)
        container.viewWithTag(104)?.frame = NSRect(x: pad, y: 86, width: usableW, height: 16)

        actionButton?.frame = NSRect(x: pad, y: 112, width: 190, height: 34)
        statusLabel?.frame = NSRect(x: pad + 202, y: 118, width: max(120, usableW - 202), height: 22)
        inputTextField?.frame = NSRect(x: pad, y: 156, width: usableW, height: 30)
        contextMenuTestAreaView?.frame = NSRect(x: pad, y: 196, width: usableW, height: 56)

        let listTop: CGFloat = 262
        let listHeight = max(140, contentSize.height - listTop - pad)
        scrollView?.frame = NSRect(x: pad, y: listTop, width: usableW, height: listHeight)
        if let doc = listDocumentView {
            doc.frame = NSRect(x: 0, y: 0, width: usableW - 16, height: CGFloat(doc.rowCount) * doc.rowHeight)
        }
    }

    @objc private func handleTestButtonPressed() {
        buttonClickCounter += 1
        actionButton?.title = "点击测试按钮 (\(buttonClickCounter))"
        statusLabel?.stringValue = "状态：按钮已点击 \(buttonClickCounter) 次"
        logger.log("[BUTTON_ACTION] count=\(buttonClickCounter)")
    }

    @objc private func handleContextMenuItemSelected(_ sender: NSMenuItem) {
        statusLabel?.stringValue = "状态：已选择\(sender.title)"
        logger.log("[MENU] selected=\(sender.title)")
    }

    public func menuWillOpen(_ menu: NSMenu) {
        guard menu === contextMenu else { return }
        statusLabel?.stringValue = "状态：右键菜单已打开"
        logger.log("[MENU] opened")
    }

    public func menuDidClose(_ menu: NSMenu) {
        guard menu === contextMenu else { return }
        logger.log("[MENU] closed")
    }

    public func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === inputTextField else { return }
        statusLabel?.stringValue = "输入：\(field.stringValue)"
        logger.log("[TEXT_CHANGED] value=\(field.stringValue)")
    }

    private func convertWindowPointToVirtualDisplay(_ pointInWindow: NSPoint) -> CGPoint? {
        guard let win = window, virtualDisplayID != kCGNullDirectDisplay else { return nil }
        let screenPointAppKit = win.convertPoint(toScreen: pointInWindow)
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let globalQuartzPoint = CGPoint(x: screenPointAppKit.x, y: mainHeight - screenPointAppKit.y)
        let vBounds = CGDisplayBounds(virtualDisplayID)
        return CGPoint(
            x: globalQuartzPoint.x - vBounds.minX,
            y: globalQuartzPoint.y - vBounds.minY
        )
    }

    private func centerInVirtualDisplay(of subview: NSView?) -> CGPoint? {
        guard let view = subview else { return nil }
        let centerInView = NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        let pointInWindow = view.convert(centerInView, to: nil)
        return convertWindowPointToVirtualDisplay(pointInWindow)
    }

    public func logLayoutCoordinates() {
        let vBounds = (virtualDisplayID != kCGNullDirectDisplay) ? CGDisplayBounds(virtualDisplayID) : .zero
        let btnCenter = centerInVirtualDisplay(of: actionButton) ?? .zero
        let tfCenter = centerInVirtualDisplay(of: inputTextField) ?? .zero
        let listCenter = centerInVirtualDisplay(of: scrollView) ?? .zero
        let menuCenter = centerInVirtualDisplay(of: contextMenuTestAreaView) ?? .zero
        let winNum = window?.windowNumber ?? -1
        let winFrame = window?.frame ?? .zero
        let onActiveSpace = window?.isOnActiveSpace ?? false
        var cgBoundsStr = "none"
        if winNum > 0,
           let infoList = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(winNum)) as? [[String: Any]],
           let first = infoList.first {
            let onScreen = (first[kCGWindowIsOnscreen as String] as? Bool) ?? false
            cgBoundsStr = "onScreen=\(onScreen),bounds=\(first[kCGWindowBounds as String] ?? "")"
        }
        logger.log(
            String(
                format: "[LAYOUT] displayID=%u vBounds=(%.0f,%.0f,%.0f,%.0f) winNum=%ld winAppKitFrame=(%.0f,%.0f,%.0f,%.0f) activeSpace=%@ cg=(%@) width=%.1f height=%.1f button=(%.1f,%.1f) textField=(%.1f,%.1f) scrollList=(%.1f,%.1f) contextMenu=(%.1f,%.1f)",
                virtualDisplayID,
                vBounds.origin.x, vBounds.origin.y, vBounds.width, vBounds.height,
                winNum,
                winFrame.origin.x, winFrame.origin.y, winFrame.width, winFrame.height,
                "\(onActiveSpace)",
                cgBoundsStr.replacingOccurrences(of: "\n", with: ""),
                vBounds.width,
                vBounds.height,
                btnCenter.x,
                btnCenter.y,
                tfCenter.x,
                tfCenter.y,
                listCenter.x,
                listCenter.y,
                menuCenter.x,
                menuCenter.y
            )
        )
    }

    fileprivate func recordMouseEvent(_ event: NSEvent, kind: String, button: String) {
        guard let displayPt = convertWindowPointToVirtualDisplay(event.locationInWindow) else { return }
        logger.log(
            String(
                format: "[%@] button=%@ clickCount=%ld displayX=%.1f displayY=%.1f",
                kind,
                button,
                event.clickCount,
                displayPt.x,
                displayPt.y
            )
        )
    }

    fileprivate func recordScrollEvent(
        _ event: NSEvent,
        currentOffsetY: CGFloat,
        enterUptimeNs: UInt64,
        commitUptimeNs: UInt64
    ) {
        let displayPt = convertWindowPointToVirtualDisplay(event.locationInWindow) ?? .zero
        logger.log(
            String(
                format: "[SCROLL] displayX=%.1f displayY=%.1f deltaX=%.1f deltaY=%.1f phase=%lu momentum=%lu offsetY=%.1f tEnterNs=%llu tCommitNs=%llu",
                displayPt.x,
                displayPt.y,
                event.scrollingDeltaX,
                event.scrollingDeltaY,
                event.phase.rawValue,
                event.momentumPhase.rawValue,
                currentOffsetY,
                enterUptimeNs,
                commitUptimeNs
            )
        )
    }
}
