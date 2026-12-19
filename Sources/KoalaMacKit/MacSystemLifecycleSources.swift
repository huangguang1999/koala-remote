import AppKit
import Darwin
import Foundation

/// Mac 系统生命周期事件来源。生产使用 NSWorkspace，测试注入假实现，不触发真实系统动作。
protocol MacSystemLifecycleMonitoring: AnyObject {
    var onWillSleep: (() -> Void)? { get set }
    var onWillPowerOff: (() -> Void)? { get set }
    var onDidWake: (() -> Void)? { get set }
    func start()
    func stop()
}

final class WorkspaceMacSystemLifecycleMonitor: MacSystemLifecycleMonitoring {
    var onWillSleep: (() -> Void)?
    var onWillPowerOff: (() -> Void)?
    var onDidWake: (() -> Void)?
    private var observers: [NSObjectProtocol] = []

    func start() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        addObserver(center: center, name: NSWorkspace.willSleepNotification) { [weak self] in
            self?.onWillSleep?()
        }
        addObserver(center: center, name: NSWorkspace.willPowerOffNotification) { [weak self] in
            self?.onWillPowerOff?()
        }
        addObserver(center: center, name: NSWorkspace.didWakeNotification) { [weak self] in
            self?.onDidWake?()
        }
    }

    func stop() {
        let center = NSWorkspace.shared.notificationCenter
        for observer in observers {
            center.removeObserver(observer)
        }
        observers.removeAll()
    }

    private func addObserver(
        center: NotificationCenter,
        name: Notification.Name,
        handler: @escaping () -> Void
    ) {
        let observer = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            handler()
        }
        observers.append(observer)
    }
}

enum MacTerminationSignal {
    case interrupt
    case terminate
}

/// SIGINT / SIGTERM 来源。生产使用 DispatchSource；测试只注入事件，不安装进程信号处理器。
protocol MacTerminationSignalSource: AnyObject {
    var onSignal: ((MacTerminationSignal) -> Void)? { get set }
    func start()
    func stop()
}

final class DispatchMacTerminationSignalSource: MacTerminationSignalSource {
    /// 进程里正在接管 SIGINT、SIGTERM 的实例数。最后一个实例停止时恢复系统默认处理：
    /// 菜单栏 App 里服务启动失败并清理后进程还要继续运行，如果一直保持忽略，`kill` 就结束不了这个进程。
    private static let activeInstanceLock = NSLock()
    private static var activeInstanceCount = 0

    static var activeInstanceCountForTesting: Int {
        activeInstanceLock.lock()
        defer { activeInstanceLock.unlock() }
        return activeInstanceCount
    }

    var onSignal: ((MacTerminationSignal) -> Void)?
    private var interruptSource: DispatchSourceSignal?
    private var terminateSource: DispatchSourceSignal?

    func start() {
        guard interruptSource == nil, terminateSource == nil else { return }
        Self.activeInstanceLock.lock()
        Self.activeInstanceCount += 1
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        Self.activeInstanceLock.unlock()
        interruptSource = makeSource(signalNumber: SIGINT, event: .interrupt)
        terminateSource = makeSource(signalNumber: SIGTERM, event: .terminate)
    }

    func stop() {
        guard interruptSource != nil || terminateSource != nil else { return }
        interruptSource?.cancel()
        interruptSource = nil
        terminateSource?.cancel()
        terminateSource = nil
        Self.activeInstanceLock.lock()
        Self.activeInstanceCount -= 1
        if Self.activeInstanceCount == 0 {
            signal(SIGINT, SIG_DFL)
            signal(SIGTERM, SIG_DFL)
        }
        Self.activeInstanceLock.unlock()
    }

    private func makeSource(
        signalNumber: Int32,
        event: MacTerminationSignal
    ) -> DispatchSourceSignal {
        let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
        source.setEventHandler { [weak self] in
            self?.onSignal?(event)
        }
        source.resume()
        return source
    }
}
