import Foundation
import AppKit
import Darwin
import KoalaShared

/// 菜单栏状态栏图标的三种状态及对应 SF Symbol 模板图。
public enum KoalaMenuBarIconState: CaseIterable, Equatable, Sendable {
    case waitingForPhone
    case connected
    case attentionRequired

    public var symbolName: String {
        switch self {
        case .waitingForPhone:
            return "iphone.gen3"
        case .connected:
            return "iphone.gen3.radiowaves.left.and.right"
        case .attentionRequired:
            return "exclamationmark.triangle"
        }
    }

    public func makeTemplateImage(accessibilityDescription: String? = "Koala") -> NSImage? {
        guard let image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: accessibilityDescription
        ) else {
            return nil
        }
        image.isTemplate = true
        return image
    }
}

/// 只供自动化测试和本地核验使用的启动参数域覆盖项（来自 `UserDefaults.argumentDomain`，如 `open Koala.app --args -KoalaPort 47911`，绝不持久化）：
/// - `-KoalaPort <端口>`：覆盖默认 47800 本机监听端口，避免与本机日常服务冲突。
/// - `-KoalaDataDir <目录>`：覆盖配对密钥目录（默认 `~/Library/Application Support/Koala`）。
/// - `-KoalaFilesDir <目录>`：覆盖收发文件根目录（默认 `~/Koala`）。
/// - `-KoalaUSB NO`：设为 `NO` 时关闭 usbmuxd USB 监听，供测试隔离。
/// - `-KoalaRelay NO`：设为 `NO` 时不加载中继配置、不连接中继。
/// - `-KoalaStartWithoutPermissions YES`：即使未授予屏幕录制或辅助功能权限也启动服务，供未授权机器检查二维码和端口监听。
/// - `-KoalaLogPath <文件>`：覆盖标准输出/标准错误日志路径（默认 `~/Library/Logs/Koala/koala.log`）。
public struct KoalaLaunchOverrides: Equatable, Sendable {
    public var port: UInt16?
    public var dataDirectoryPath: String?
    public var filesDirectoryPath: String?
    public var enableUSB: Bool?
    public var enableRelay: Bool?
    public var startWithoutPermissions: Bool
    public var logPath: String?

    public init(
        port: UInt16? = nil,
        dataDirectoryPath: String? = nil,
        filesDirectoryPath: String? = nil,
        enableUSB: Bool? = nil,
        enableRelay: Bool? = nil,
        startWithoutPermissions: Bool = false,
        logPath: String? = nil
    ) {
        self.port = port
        self.dataDirectoryPath = dataDirectoryPath
        self.filesDirectoryPath = filesDirectoryPath
        self.enableUSB = enableUSB
        self.enableRelay = enableRelay
        self.startWithoutPermissions = startWithoutPermissions
        self.logPath = logPath
    }

    public static func fromArgumentDomain(
        _ domain: [String: Any] = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    ) -> KoalaLaunchOverrides {
        KoalaLaunchOverrides(
            port: parsePort(domain["KoalaPort"]),
            dataDirectoryPath: parsePath(domain["KoalaDataDir"]),
            filesDirectoryPath: parsePath(domain["KoalaFilesDir"]),
            enableUSB: parseBool(domain["KoalaUSB"]),
            enableRelay: parseBool(domain["KoalaRelay"]),
            startWithoutPermissions: parseBool(domain["KoalaStartWithoutPermissions"]) ?? false,
            logPath: parsePath(domain["KoalaLogPath"])
        )
    }

    private static func parsePort(_ rawValue: Any?) -> UInt16? {
        if let number = rawValue as? NSNumber {
            let intVal = number.intValue
            guard (1...Int(UInt16.max)).contains(intVal) else { return nil }
            return UInt16(intVal)
        }
        if let text = rawValue as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let port = UInt16(trimmed), port > 0 else { return nil }
            return port
        }
        return nil
    }

    private static func parseBool(_ rawValue: Any?) -> Bool? {
        if let boolVal = rawValue as? Bool {
            return boolVal
        }
        if let text = rawValue as? String {
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "yes", "true", "1":
                return true
            case "no", "false", "0":
                return false
            default:
                return nil
            }
        }
        if let number = rawValue as? NSNumber {
            return number.boolValue
        }
        return nil
    }

    private static func parsePath(_ rawValue: Any?) -> String? {
        guard let text = rawValue as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return NSString(string: trimmed).expandingTildeInPath
    }
}

/// 判断当前运行中的 `Koala.app` 是否位于 `/Applications` 或 `~/Applications` 下。
/// 位于临时构建目录（如 `/tmp`、DerivedData）时严禁注册登录项。
public enum KoalaLoginItemEligibility {
    public static func isEligibleApplicationBundleURL(
        _ bundleURL: URL,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let resolvedBundle = bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        guard resolvedBundle.pathExtension.lowercased() == "app" else {
            return false
        }

        let systemApplications = URL(fileURLWithPath: "/Applications", isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let userApplications = homeDirectoryURL
            .appendingPathComponent("Applications", isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()

        return isDescendant(resolvedBundle, ofDirectory: systemApplications)
            || isDescendant(resolvedBundle, ofDirectory: userApplications)
    }

    private static func isDescendant(_ candidate: URL, ofDirectory directory: URL) -> Bool {
        let directoryComponents = directory.pathComponents
        let candidateComponents = candidate.pathComponents
        guard candidateComponents.count > directoryComponents.count else {
            return false
        }
        return Array(candidateComponents.prefix(directoryComponents.count)) == directoryComponents
    }
}

/// 计算静默权限轮询定时器的期望周期：
/// - 正在退出时：停止轮询（`nil`）
/// - 引导窗口打开期间：每秒查询 1 次（`1.0`）
/// - 窗口未打开且未传 `-KoalaStartWithoutPermissions` 时：只要两项权限未集齐，或权限刚集齐但服务尚未启动且未处于失败状态，后台每 2 秒静默查询 1 次（`2.0`）
/// - 两项权限已集齐且服务已启动（或启用了 `-KoalaStartWithoutPermissions`）且窗口已关闭时：停止轮询（`nil`）
public enum KoalaPermissionPollSchedule {
    public static let windowVisibleInterval: TimeInterval = 1.0
    public static let backgroundMissingPermissionsInterval: TimeInterval = 2.0

    public static func interval(
        isTerminating: Bool,
        isOnboardingWindowVisible: Bool,
        hasAllPermissions: Bool,
        isServerRunning: Bool,
        hasServerFailure: Bool,
        startWithoutPermissions: Bool
    ) -> TimeInterval? {
        if isTerminating {
            return nil
        }
        if isOnboardingWindowVisible {
            return windowVisibleInterval
        }
        if !startWithoutPermissions && (!hasAllPermissions || (!isServerRunning && !hasServerFailure)) {
            return backgroundMissingPermissionsInterval
        }
        return nil
    }
}

/// 引导窗口第 1 步「打开设置」点下去时做的事。
///
/// App 向系统申请过屏幕录制，系统设置的列表里才会有它。用户可以用减号删掉这条记录，App 查不到它还在不在，
/// 所以每次点击都申请一次，不能因为以前申请过就跳过：否则设置页打开了，列表里却没有 Koala 可以打开。
/// 第一次点击只申请，由系统的申请框带用户去设置；以后系统不一定再弹框，所以同时直接打开设置页。
public enum KoalaScreenCaptureSettingsAction {
    public static func perform(
        hasRequestedBefore: Bool,
        requestAccess: () -> Void,
        openPrivacyPane: () -> Void
    ) {
        requestAccess()
        if hasRequestedBefore {
            openPrivacyPane()
        }
    }
}

/// 按字节 `0x0A`（`\n`）切分标准输出字节流，并在每行行首插入 `[MM-dd HH:mm:ss.SSS] ` 本地时间戳前缀的纯值组件。
///
/// 直接在原始字节缓冲区上查找 `0x0A` 并缓存未结束的半行，不在数据块边界做 UTF-8 解码，
/// 因此即使单次 `read` 断开在多字节 UTF-8 字符中间也不会损坏任何字符。
internal struct KoalaLogLineTimestamper {
    private var pendingBytes = Data()
    private let prefixProvider: (Date) -> Data

    internal init(timeZone: TimeZone = .autoupdatingCurrent) {
        let formatter = Self.makeDateFormatter(timeZone: timeZone)
        self.prefixProvider = { date in
            Data("[\(formatter.string(from: date))] ".utf8)
        }
    }

    internal init(prefixProvider: @escaping (Date) -> Data) {
        self.prefixProvider = prefixProvider
    }

    internal static func makeDateFormatter(timeZone: TimeZone = .autoupdatingCurrent) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "MM-dd HH:mm:ss.SSS"
        return formatter
    }

    internal static func formatPrefix(for date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        "[\(makeDateFormatter(timeZone: timeZone).string(from: date))] "
    }

    internal var hasPendingPartialLine: Bool {
        !pendingBytes.isEmpty
    }

    /// 处理一块新到达的原始字节：
    /// - 每遇到字节 `0x0A` 即拼出一行完整输出，在行首插入时间戳前缀；
    /// - 末尾未遇到 `0x0A` 的残余字节保留在内部缓存中等待后续字节块。
    internal mutating func processChunk(_ chunk: Data, timestamp: Date = Date()) -> Data {
        guard !chunk.isEmpty else { return Data() }
        pendingBytes.append(chunk)

        guard pendingBytes.contains(0x0A) else {
            return Data()
        }

        let prefix = prefixProvider(timestamp)
        var output = Data()
        var lineStart = pendingBytes.startIndex

        while let newlineIndex = pendingBytes[lineStart...].firstIndex(of: 0x0A) {
            let afterNewline = pendingBytes.index(after: newlineIndex)
            output.append(prefix)
            output.append(pendingBytes[lineStart..<afterNewline])
            lineStart = afterNewline
        }

        if lineStart == pendingBytes.endIndex {
            pendingBytes.removeAll(keepingCapacity: true)
        } else {
            pendingBytes = Data(pendingBytes[lineStart..<pendingBytes.endIndex])
        }
        return output
    }

    /// 管道关闭时刷出内部缓存中剩余的半行（若有），在行首加上时间戳前缀后清空缓存。
    internal mutating func flushRemaining(timestamp: Date = Date()) -> Data {
        guard !pendingBytes.isEmpty else { return Data() }
        var output = prefixProvider(timestamp)
        output.append(pendingBytes)
        pendingBytes.removeAll(keepingCapacity: false)
        return output
    }
}

private func koalaLogRedirectorAtExit() {
    KoalaLogRedirector.performAtExitStdoutDrain()
}

/// 负责 App 启动时的日志文件大小检查、超过 5 MB 轮转为 `.1` 以及将 stdout/stderr 重定向到日志文件。
public enum KoalaLogRedirector {
    public static let defaultMaximumLogFileBytes: UInt64 = 5 * 1024 * 1024
    internal static let defaultExitDrainTimeout: TimeInterval = 0.5

    fileprivate final class RelayCompletionState {
        private let condition = NSCondition()
        private var isCompleted = false

        func markCompleted() {
            condition.lock()
            isCompleted = true
            condition.broadcast()
            condition.unlock()
        }

        func wait(timeout: TimeInterval) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            if isCompleted {
                return true
            }
            guard timeout > 0 else {
                return false
            }
            let startUptime = ProcessInfo.processInfo.systemUptime
            while !isCompleted {
                let elapsed = ProcessInfo.processInfo.systemUptime - startUptime
                let remaining = timeout - elapsed
                if remaining <= 0 {
                    break
                }
                _ = condition.wait(until: Date(timeIntervalSinceNow: remaining))
            }
            return isCompleted
        }
    }

    /// 持有标准输出管道后台转发线程及其完成同步状态的句柄。
    internal final class PipeRelay {
        internal let thread: Thread
        private let completionState: RelayCompletionState

        fileprivate init(thread: Thread, completionState: RelayCompletionState) {
            self.thread = thread
            self.completionState = completionState
        }

        /// 用 `/dev/null` 覆盖指定写端文件描述符以关闭其持有的管道写端引用，并等待后台转发线程读到 EOF 把剩余内容写完。
        /// - Parameters:
        ///   - writeFD: 当前指向管道写端的文件描述符（进程退出收尾时传 `STDOUT_FILENO`，测试时传测试管道写端 fd）。
        ///   - timeout: 最长等待时间（秒）。若有子进程或其他 fd 继承并持有管道写端导致 EOF 一直不来，到期后立即返回 `false`，避免卡住退出。
        /// - Returns: 后台转发线程是否在超时前读到 EOF 并写完剩余数据。
        @discardableResult
        internal func closeWriteEndAndWait(
            writeFD: Int32,
            timeout: TimeInterval = KoalaLogRedirector.defaultExitDrainTimeout
        ) -> Bool {
            KoalaLogRedirector.redirectWriteDescriptorToDevNull(writeFD)
            return waitForCompletion(timeout: timeout)
        }

        @discardableResult
        internal func waitForCompletion(timeout: TimeInterval) -> Bool {
            completionState.wait(timeout: timeout)
        }
    }

    private static let exitStateLock = NSLock()
    private static var activeStdoutRelay: PipeRelay?
    private static var didRegisterAtExitHandler = false

    public static func defaultLogFileURL(
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectoryURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("Koala", isDirectory: true)
            .appendingPathComponent("koala.log", isDirectory: false)
    }

    /// 若目标日志文件已存在且字节数严格超过 `maximumBytes`，将其改名为 `<filename>.1`。
    /// - Returns: 是否发生了轮转。
    @discardableResult
    public static func rotateLogFileIfNeeded(
        at logFileURL: URL,
        maximumBytes: UInt64 = defaultMaximumLogFileBytes
    ) throws -> Bool {
        let directoryURL = logFileURL.deletingLastPathComponent()
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: directoryURL.path) {
            try fileManager.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
        }

        guard fileManager.fileExists(atPath: logFileURL.path) else {
            return false
        }
        let attributes = try fileManager.attributesOfItem(atPath: logFileURL.path)
        let fileSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize > maximumBytes else {
            return false
        }

        let rotatedURL = URL(fileURLWithPath: logFileURL.path + ".1", isDirectory: false)
        guard rename(logFileURL.path, rotatedURL.path) == 0 else {
            let reason = String(cString: strerror(errno))
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "日志轮转失败：\(reason)"]
            )
        }
        return true
    }

    /// 确保日志目录存在、按需轮转超过 5 MB 的旧日志，并将当前进程的 `STDOUT_FILENO` 和 `STDERR_FILENO` 重定向到该日志文件：
    /// - `stdout` 经管道交给后台线程按行加 `[MM-dd HH:mm:ss.SSS] ` 本地时间戳后写入日志文件，并注册 `atexit` 收尾步骤，在正常退出时先刷新 `stdout`、把 `/dev/null` 覆盖到 `STDOUT_FILENO` 关闭管道写端，再最多等待 0.5 秒让后台线程读到 EOF 写完最后几行日志；
    /// - `stderr` 保持直接重定向到日志文件、无缓冲、不加时间戳：理由是程序崩溃时，留在管道缓冲区里尚未被后台线程读出的内容会随进程终止而丢失，而崩溃信息必须完整保留下来。
    public static func redirectStandardStreams(
        to logFileURL: URL,
        maximumBytes: UInt64 = defaultMaximumLogFileBytes
    ) {
        _ = try? rotateLogFileIfNeeded(at: logFileURL, maximumBytes: maximumBytes)

        let logFD = open(logFileURL.path, O_WRONLY | O_CREAT | O_APPEND, S_IRUSR | S_IWUSR)
        guard logFD >= 0 else { return }
        fflush(stdout)
        fflush(stderr)

        // stderr 保持直接重定向到日志文件，无缓冲（_IONBF），不经过管道也不加时间戳：
        // 程序崩溃时管道里还没被后台线程读出的内容会丢失，直接落盘才能确保崩溃信息保留下来。
        _ = dup2(logFD, STDERR_FILENO)
        setvbuf(stderr, nil, _IONBF, 0)

        var pipeFDs: [Int32] = [-1, -1]
        let writerLogFD = dup(STDERR_FILENO)
        if logFD != STDOUT_FILENO && logFD != STDERR_FILENO {
            close(logFD)
        }

        guard writerLogFD >= 0, pipe(&pipeFDs) == 0 else {
            if writerLogFD >= 0 {
                close(writerLogFD)
            }
            _ = dup2(STDERR_FILENO, STDOUT_FILENO)
            setvbuf(stdout, nil, _IOLBF, 0)
            return
        }

        let pipeReadFD = pipeFDs[0]
        let pipeWriteFD = pipeFDs[1]
        _ = fcntl(pipeReadFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writerLogFD, F_SETFD, FD_CLOEXEC)

        var dupStdoutResult: Int32 = -1
        repeat {
            dupStdoutResult = dup2(pipeWriteFD, STDOUT_FILENO)
        } while dupStdoutResult < 0 && errno == EINTR

        if pipeWriteFD != STDOUT_FILENO {
            close(pipeWriteFD)
        }
        guard dupStdoutResult >= 0 else {
            close(pipeReadFD)
            close(writerLogFD)
            _ = dup2(STDERR_FILENO, STDOUT_FILENO)
            setvbuf(stdout, nil, _IOLBF, 0)
            return
        }
        setvbuf(stdout, nil, _IOLBF, 0)

        let relay = startTimestampingPipeRelay(
            pipeReadFD: pipeReadFD,
            outputFileFD: writerLogFD
        )
        registerAtExitDrainHandler(for: relay)
    }

    /// 启动后台线程从 `pipeReadFD` 读取字节流，按字节 `0x0A` 切行并在行首加本地时间戳后写入 `outputFileFD`。
    /// 当管道关闭（读到 EOF）时写出剩余半行，关闭 `pipeReadFD` 与 `outputFileFD`，调用 `onCompletion`，并唤醒退出等待方。
    /// 每行写盘前都会经过 `LogRedaction.redact` 脱敏；合法 UTF-8 文本才做脱敏，其余原始字节原样写出。
    @discardableResult
    internal static func startTimestampingPipeRelay(
        pipeReadFD: Int32,
        outputFileFD: Int32,
        timeZone: TimeZone = .autoupdatingCurrent,
        now: @escaping () -> Date = Date.init,
        onCompletion: (() -> Void)? = nil
    ) -> PipeRelay {
        let completionState = RelayCompletionState()
        let thread = Thread {
            defer {
                close(pipeReadFD)
                close(outputFileFD)
                onCompletion?()
                completionState.markCompleted()
            }

            var timestamper = KoalaLogLineTimestamper(timeZone: timeZone)
            var readBuffer = [UInt8](repeating: 0, count: 4096)

            func writeRedacted(_ data: Data) {
                guard !data.isEmpty else { return }
                let output: Data
                if let text = String(data: data, encoding: .utf8) {
                    let redacted = LogRedaction.redact(text)
                    output = redacted == text ? data : Data(redacted.utf8)
                } else {
                    output = data
                }
                writeAllBytes(output, to: outputFileFD)
            }

            while true {
                let bytesRead = readBuffer.withUnsafeMutableBytes { rawBuffer -> Int in
                    guard let baseAddress = rawBuffer.baseAddress else { return -1 }
                    return Darwin.read(pipeReadFD, baseAddress, rawBuffer.count)
                }

                if bytesRead > 0 {
                    let chunk = Data(readBuffer[0..<bytesRead])
                    writeRedacted(timestamper.processChunk(chunk, timestamp: now()))
                } else if bytesRead == 0 {
                    writeRedacted(timestamper.flushRemaining(timestamp: now()))
                    break
                } else {
                    if errno == EINTR {
                        continue
                    }
                    writeRedacted(timestamper.flushRemaining(timestamp: now()))
                    break
                }
            }
        }
        thread.name = KoalaIdentifiers.queueLabel("koala-log-relay")
        thread.qualityOfService = .utility
        thread.start()
        return PipeRelay(thread: thread, completionState: completionState)
    }

    private static func registerAtExitDrainHandler(for relay: PipeRelay) {
        exitStateLock.lock()
        activeStdoutRelay = relay
        let needsRegistration = !didRegisterAtExitHandler
        if needsRegistration {
            didRegisterAtExitHandler = true
        }
        exitStateLock.unlock()

        if needsRegistration {
            _ = atexit(koalaLogRedirectorAtExit)
        }
    }

    fileprivate static func performAtExitStdoutDrain() {
        exitStateLock.lock()
        let relay = activeStdoutRelay
        activeStdoutRelay = nil
        exitStateLock.unlock()

        guard let relay else { return }
        fflush(stdout)
        _ = relay.closeWriteEndAndWait(
            writeFD: STDOUT_FILENO,
            timeout: defaultExitDrainTimeout
        )
    }

    fileprivate static func redirectWriteDescriptorToDevNull(_ writeFD: Int32) {
        guard writeFD >= 0 else { return }

        var devNullFD: Int32 = -1
        repeat {
            devNullFD = open("/dev/null", O_WRONLY)
        } while devNullFD < 0 && errno == EINTR

        guard devNullFD >= 0 else {
            close(writeFD)
            return
        }

        if devNullFD != writeFD {
            var dupResult: Int32 = -1
            repeat {
                dupResult = dup2(devNullFD, writeFD)
            } while dupResult < 0 && errno == EINTR
            close(devNullFD)
            if dupResult < 0 {
                close(writeFD)
            }
        }
    }

    private static func writeAllBytes(_ data: Data, to fileDescriptor: Int32) {
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let pointer = baseAddress.advanced(by: totalWritten)
                let written = Darwin.write(fileDescriptor, pointer, rawBuffer.count - totalWritten)
                if written > 0 {
                    totalWritten += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }
}
