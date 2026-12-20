import SwiftUI
import UIKit
import os
import KoalaShared

enum LaunchOrientationPreference: Equatable {
    case portrait
    case landscapeRight
    case landscapeLeft

    var interfaceOrientationMask: UIInterfaceOrientationMask {
        switch self {
        case .portrait:
            return .portrait
        case .landscapeRight:
            return .landscapeRight
        case .landscapeLeft:
            return .landscapeLeft
        }
    }

    var logName: String {
        switch self {
        case .portrait:
            return "portrait"
        case .landscapeRight:
            return "landscapeRight"
        case .landscapeLeft:
            return "landscapeLeft"
        }
    }

    static func parse(arguments: [String]) -> LaunchOrientationPreference? {
        guard let index = arguments.firstIndex(of: "--orientation"),
              index + 1 < arguments.count else {
            return nil
        }
        return parseValue(arguments[index + 1])
    }

    static func parseValue(_ rawValue: String) -> LaunchOrientationPreference? {
        let normalized = rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
        switch normalized {
        case "landscape", "landscaperight":
            return .landscapeRight
        case "landscapeleft":
            return .landscapeLeft
        case "portrait":
            return .portrait
        default:
            return nil
        }
    }

    static func rawFlagValue(in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: "--orientation") else { return nil }
        guard index + 1 < arguments.count else { return "" }
        return arguments[index + 1]
    }
}

@MainActor
protocol LaunchOrientationSceneTarget: AnyObject {
    var isForegroundActive: Bool { get }
    var rootViewControllerCount: Int { get }
    func markRootViewControllersNeedOrientationUpdate()
    func requestOrientationUpdate(
        mask: UIInterfaceOrientationMask,
        errorHandler: @escaping (Error) -> Void
    )
}

@MainActor
private final class UIWindowSceneOrientationTarget: LaunchOrientationSceneTarget {
    private let windowScene: UIWindowScene

    init(windowScene: UIWindowScene) {
        self.windowScene = windowScene
    }

    var isForegroundActive: Bool {
        windowScene.activationState == .foregroundActive
    }

    private var uniqueRootViewControllers: [UIViewController] {
        var seen = Set<ObjectIdentifier>()
        var controllers: [UIViewController] = []
        for window in windowScene.windows {
            guard let rootVC = window.rootViewController else { continue }
            let rootID = ObjectIdentifier(rootVC)
            if seen.insert(rootID).inserted {
                controllers.append(rootVC)
            }
            if let presented = rootVC.presentedViewController {
                let presentedID = ObjectIdentifier(presented)
                if seen.insert(presentedID).inserted {
                    controllers.append(presented)
                }
            }
        }
        return controllers
    }

    var rootViewControllerCount: Int {
        uniqueRootViewControllers.count
    }

    func markRootViewControllersNeedOrientationUpdate() {
        for controller in uniqueRootViewControllers {
            controller.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }

    func requestOrientationUpdate(
        mask: UIInterfaceOrientationMask,
        errorHandler: @escaping (Error) -> Void
    ) {
        windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: mask), errorHandler: errorHandler)
    }
}

final class KoalaIOSAppDelegate: NSObject, UIApplicationDelegate {
    static var launchForcedOrientationMask: UIInterfaceOrientationMask? =
        LaunchOrientationPreference.parse(arguments: ProcessInfo.processInfo.arguments)?.interfaceOrientationMask

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        if let forced = Self.launchForcedOrientationMask {
            return forced
        }
        return [.portrait, .landscapeLeft, .landscapeRight]
    }
}

@MainActor
final class LaunchOrientationCoordinator {
    static let logger = Logger(subsystem: KoalaIdentifiers.logSubsystem, category: "launch")

    let requestedOrientation: LaunchOrientationPreference?
    private(set) var didApplyOrientation = false
    private let setForcedMask: @MainActor (UIInterfaceOrientationMask?) -> Void
    private let onErrorLogged: ((String) -> Void)?

    init(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        setForcedMask: @escaping @MainActor (UIInterfaceOrientationMask?) -> Void = {
            KoalaIOSAppDelegate.launchForcedOrientationMask = $0
        },
        onErrorLogged: ((String) -> Void)? = nil
    ) {
        let parsed = LaunchOrientationPreference.parse(arguments: arguments)
        self.requestedOrientation = parsed
        self.setForcedMask = setForcedMask
        self.onErrorLogged = onErrorLogged

        if let parsed {
            setForcedMask(parsed.interfaceOrientationMask)
        } else if let raw = LaunchOrientationPreference.rawFlagValue(in: arguments) {
            Self.logger.error(
                "Ignored unrecognized --orientation value: '\(raw, privacy: .public)' (expected landscape, landscapeLeft, or portrait)"
            )
        }
    }

    @discardableResult
    func applyIfSceneActive(
        scenes: [any LaunchOrientationSceneTarget],
        trigger: String
    ) -> Bool {
        guard let requested = requestedOrientation, !didApplyOrientation else {
            return false
        }
        let activeScenes = scenes.filter { $0.isForegroundActive && $0.rootViewControllerCount > 0 }
        guard !activeScenes.isEmpty else {
            Self.logger.notice(
                "Deferring --orientation \(requested.logName, privacy: .public) until scene is foregroundActive (trigger=\(trigger, privacy: .public), totalScenes=\(scenes.count, privacy: .public))"
            )
            return false
        }

        didApplyOrientation = true
        let mask = requested.interfaceOrientationMask
        setForcedMask(mask)

        for scene in activeScenes {
            let rootVCCount = scene.rootViewControllerCount
            scene.markRootViewControllersNeedOrientationUpdate()
            Self.logger.notice(
                "Applying --orientation \(requested.logName, privacy: .public) (trigger=\(trigger, privacy: .public), rootVCs=\(rootVCCount, privacy: .public))"
            )
            scene.requestOrientationUpdate(mask: mask) { [onErrorLogged] error in
                let message = "requestGeometryUpdate failed for --orientation \(requested.logName): \(error.localizedDescription)"
                Self.logger.error("\(message, privacy: .public)")
                onErrorLogged?(message)
            }
        }
        return true
    }

    @discardableResult
    func applyIfActiveConnectedScene(trigger: String) -> Bool {
        guard requestedOrientation != nil, !didApplyOrientation else {
            return false
        }
        let targets = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .map { UIWindowSceneOrientationTarget(windowScene: $0) }
        return applyIfSceneActive(scenes: targets, trigger: trigger)
    }
}

@main
struct KoalaIOSApp: App {
    @UIApplicationDelegateAdaptor(KoalaIOSAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var session = KoalaSessionClient()

    private let launchOrientationCoordinator = LaunchOrientationCoordinator()
    private let launchInboxCleanupCoordinator = LaunchInboxCleanupCoordinator.shared
    @State private var didApplyLaunchArguments = false

    init() {
        // Clean Koala-owned staging directories immediately, while deferring Inbox cleanup
        // until after launch URL delivery so a cold-launch incoming Inbox file is preserved.
        LaunchInboxCleanupCoordinator.shared.performInitialLaunchCleanup()
    }

    var body: some Scene {
        WindowGroup {
            KoalaIOSRootView(session: session)
                .statusBarHidden(true)
                .onAppear {
                    if !didApplyLaunchArguments {
                        didApplyLaunchArguments = true
                        applyLaunchArgumentsIfPresent()
                    }
                    launchOrientationCoordinator.applyIfActiveConnectedScene(trigger: "onAppear")
                    scheduleInboxCleanupIfActiveScenePresent()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        launchOrientationCoordinator.applyIfActiveConnectedScene(trigger: "scenePhase.active")
                        launchInboxCleanupCoordinator.scheduleInboxCleanupIfNeeded()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIScene.didActivateNotification)) { _ in
                    launchOrientationCoordinator.applyIfActiveConnectedScene(trigger: "UIScene.didActivateNotification")
                    launchInboxCleanupCoordinator.scheduleInboxCleanupIfNeeded()
                }
                .onOpenURL { url in
                    if url.scheme == "koala" {
                        session.applyPairingString(url.absoluteString)
                    } else if url.isFileURL {
                        let importToken = launchInboxCleanupCoordinator.beginImporting(url)
                        defer { launchInboxCleanupCoordinator.endImporting(importToken) }
                        do {
                            let ownedURL = try ExternalFileImporter.copyToOwnedTemporaryDirectory(url)
                            session.fileTransferController.enqueueIncomingFiles(
                                [ownedURL],
                                sourceFilesAreOwnedCopies: true
                            )
                        } catch {
                            session.fileTransferController.reportImportFailure(String(localized: "无法读取或拷贝分享来的文件"))
                        }
                        session.isFileSheetPresented = true
                    }
                }
        }
    }

    private func scheduleInboxCleanupIfActiveScenePresent() {
        let hasActiveScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .contains { $0.activationState == .foregroundActive }
        if hasActiveScene {
            launchInboxCleanupCoordinator.scheduleInboxCleanupIfNeeded()
        }
    }

    private func applyLaunchArgumentsIfPresent() {
        let args = ProcessInfo.processInfo.arguments
        let forceRelay = args.contains("--force-relay")
        if forceRelay {
            session.forceRelayMode = true
        }
        if let modeIdx = args.firstIndex(of: "--interaction-mode"), modeIdx + 1 < args.count {
            if args[modeIdx + 1].lowercased() == "direct" || args[modeIdx + 1].lowercased() == "directtouch" {
                session.interactionMode = .directTouch
            } else {
                session.interactionMode = .trackpad
            }
        }
        if let pairIdx = args.firstIndex(of: "--auto-pair"), pairIdx + 1 < args.count {
            let pairingRaw = args[pairIdx + 1]
            session.applyPairingString(pairingRaw)
            return
        }
        if forceRelay {
            if let creds = session.hostStore.mostRecentCredentials {
                session.applyPairingCredentials(creds)
            } else {
                session.presentPairingFormatError(RelayConnectionError.notConfigured.userFacingMessage)
            }
            return
        }
        if session.hostStore.isUSBAutoListenEnabled && !session.connectionState.isConnected {
            if let creds = session.hostStore.mostRecentCredentials {
                if creds.isLoopbackHost, creds.relayConfiguration != nil {
                    session.applyPairingCredentials(creds)
                } else {
                    session.startUSBAutoListener(port: creds.usbPort, secretKey: creds.secretKey)
                }
            }
        }
    }
}

public struct KoalaIOSRootView: View {
    @ObservedObject public var session: KoalaSessionClient

    public init(session: KoalaSessionClient) {
        self.session = session
    }

    public var body: some View {
        Group {
            if session.connectionState.isConnected {
                RemoteStreamContainerView(session: session)
            } else {
                ConnectionHomeView(session: session)
            }
        }
        .sheet(isPresented: $session.isFileSheetPresented) {
            FileTransferSheetView(controller: session.fileTransferController)
        }
    }
}
