import Foundation
import os
import KoalaShared

/// Opt-in console and unified-log trace of touch handling, for chasing gesture bugs on a real phone.
/// Enabled only when the app is launched with `--debug-input`, e.g.
/// `xcrun devicectl device process launch --console --device <UDID> <bundle-id> --debug-input`.
/// Never pass typed text content or passwords to `InputDebugLog.log`.
enum InputDebugLog {
    static let isEnabled = ProcessInfo.processInfo.arguments.contains("--debug-input")
    private static let logger = Logger(subsystem: KoalaIdentifiers.logSubsystem, category: "input")

    static func log(_ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        let text = message()
        let timestamp = String(format: "%.3f", Date().timeIntervalSince1970)
        print("[InputDebug \(timestamp)] \(text)")
        logger.notice("\(text, privacy: .public)")
    }
}
