import AppKit
import CoreGraphics
import Foundation
import KoalaShared
import ScreenCaptureKit

internal struct DisplaySourceSnapshot: Equatable {
    var target: DisplaySourceTarget
    var displayIdentifier: CGDirectDisplayID
    var displayName: String
    var isMain: Bool
    var globalBounds: CGRect
    var logicalWidth: Double
    var logicalHeight: Double
    var renderedPixelWidth: UInt32
    var renderedPixelHeight: UInt32
    var encodedPixelWidth: UInt32
    var encodedPixelHeight: UInt32
    var refreshRate: Double
    var orientation: ScreenOrientation
    var vendorNumber: UInt32 = 0
    var modelNumber: UInt32 = 0
    var serialNumber: UInt32 = 0
    var serialNumberIsDuplicated = false

    func configuration(
        activeCodec: VideoCodecKind,
        displaySizeTier: DisplaySizeTier
    ) -> DisplayConfigurationPayload {
        DisplayConfigurationPayload(
            displayIdentifier: displayIdentifier,
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight,
            pixelWidth: encodedPixelWidth,
            pixelHeight: encodedPixelHeight,
            backingScaleFactor: logicalWidth > 0 ? Double(encodedPixelWidth) / logicalWidth : 1,
            refreshRate: refreshRate,
            orientation: orientation,
            displaySizeTier: displaySizeTier,
            activeCodec: activeCodec
        )
    }

    func hasSameCaptureGeometry(as other: DisplaySourceSnapshot) -> Bool {
        displayIdentifier == other.displayIdentifier &&
            logicalWidth == other.logicalWidth &&
            logicalHeight == other.logicalHeight &&
            renderedPixelWidth == other.renderedPixelWidth &&
            renderedPixelHeight == other.renderedPixelHeight &&
            encodedPixelWidth == other.encodedPixelWidth &&
            encodedPixelHeight == other.encodedPixelHeight &&
            orientation == other.orientation
    }
}

internal struct PhysicalDisplayHardwareIdentity: Hashable {
    let vendorNumber: UInt32
    let modelNumber: UInt32
    let serialNumber: UInt32
}

extension DisplaySourceSnapshot {
    var hardwareIdentity: PhysicalDisplayHardwareIdentity {
        PhysicalDisplayHardwareIdentity(
            vendorNumber: vendorNumber,
            modelNumber: modelNumber,
            serialNumber: serialNumber
        )
    }
}

/// CGDirectDisplayID 可能在拔插后换到另一块屏。仅用 Mac 内存中的旧快照匹配硬件，不修改协议。
internal enum PhysicalDisplayIdentityResolver {
    static func resolve(
        expected: DisplaySourceSnapshot,
        requestedDisplayIdentifier: CGDirectDisplayID,
        in displays: [DisplaySourceSnapshot]
    ) -> DisplaySourceSnapshot? {
        let matches = displays.filter {
            matches(expected: expected, candidate: $0, in: displays, includesFallbackGeometry: true)
        }
        if let direct = matches.first(where: { $0.displayIdentifier == requestedDisplayIdentifier }) {
            return direct
        }
        return matches.count == 1 ? matches[0] : nil
    }

    static func directSnapshotWithMatchingHardware(
        expected: DisplaySourceSnapshot,
        requestedDisplayIdentifier: CGDirectDisplayID,
        in displays: [DisplaySourceSnapshot]
    ) -> DisplaySourceSnapshot? {
        displays.first {
            $0.displayIdentifier == requestedDisplayIdentifier &&
                matches(expected: expected, candidate: $0, in: displays, includesFallbackGeometry: false)
        }
    }

    private static func matches(
        expected: DisplaySourceSnapshot,
        candidate: DisplaySourceSnapshot,
        in displays: [DisplaySourceSnapshot],
        includesFallbackGeometry: Bool
    ) -> Bool {
        guard expected.vendorNumber == candidate.vendorNumber,
              expected.modelNumber == candidate.modelNumber,
              expected.serialNumber == candidate.serialNumber else {
            return false
        }
        let hardwareTripleCount = displays.filter {
            $0.vendorNumber == expected.vendorNumber &&
                $0.modelNumber == expected.modelNumber &&
                $0.serialNumber == expected.serialNumber
        }.count
        if expected.serialNumber != 0,
           !expected.serialNumberIsDuplicated,
           !candidate.serialNumberIsDuplicated,
           hardwareTripleCount == 1 {
            return true
        }
        guard expected.displayName == candidate.displayName else { return false }
        return !includesFallbackGeometry || (
            expected.logicalWidth == candidate.logicalWidth &&
                expected.logicalHeight == candidate.logicalHeight
        )
    }
}

internal enum DisplaySourceSwitchReason: Equatable {
    case userSelection
    case initialRestore
    case physicalDisplayDisconnected
    case displayModeChanged
}

internal enum DisplaySourceState: Equatable {
    case idle(current: DisplaySourceTarget)
    case switching(
        changeID: UInt64,
        requestID: UInt64?,
        from: DisplaySourceTarget,
        to: DisplaySourceTarget,
        reason: DisplaySourceSwitchReason
    )
    case awaitingReady(
        changeID: UInt64,
        current: DisplaySourceTarget,
        requestID: UInt64?,
        noticeReason: String?
    )

    var currentTarget: DisplaySourceTarget {
        switch self {
        case .idle(let current): return current
        case .switching(_, _, let from, _, _): return from
        case .awaitingReady(_, let current, _, _): return current
        }
    }

    var requestedTarget: DisplaySourceTarget {
        switch self {
        case .idle(let current): return current
        case .switching(_, _, _, let to, _): return to
        case .awaitingReady(_, let current, _, _): return current
        }
    }

    var isSwitching: Bool {
        if case .idle = self { return false }
        return true
    }

    var awaitingChangeID: UInt64? {
        if case .awaitingReady(let changeID, _, _, _) = self { return changeID }
        return nil
    }
}

internal enum DisplaySourceCatalogError: Error, LocalizedError {
    case unavailable
    case timeout

    var errorDescription: String? {
        switch self {
        case .unavailable: return "无法读取可采集的物理显示器"
        case .timeout: return "读取物理显示器超时"
        }
    }
}

internal enum DisplaySourceSwitchError: Error, LocalizedError {
    case physicalDisplayDisconnected
    case virtualDisplayCreationFailed

    var errorDescription: String? {
        switch self {
        case .physicalDisplayDisconnected: return "所选物理屏已断开"
        case .virtualDisplayCreationFailed: return "无法重新创建手机比例虚拟屏"
        }
    }
}

internal protocol PhysicalDisplayCataloging: AnyObject {
    var onDisplaysChanged: (() -> Void)? { get set }
    func startMonitoring()
    func stopMonitoring()
    func physicalDisplays() throws -> [DisplaySourceSnapshot]
}

internal protocol DisplayCaptureControlling: AnyObject {
    var activeCodec: VideoCodecKind { get }
    var inFlightSendCountProvider: (() -> Int)? { get set }
    var onParameterSets: ((VideoParameterSetsPayload) -> Void)? { get set }
    var onEncodedFrame: ((VideoFramePayload) -> Void)? { get set }
    var onFrameStageTiming: ((UInt64, UInt64, UInt64, UInt64) -> Void)? { get set }
    var onRateAdaptation: ((AdaptiveStreamRateDecision) -> Void)? { get set }
    var onDiagnosticLog: ((String) -> Void)? { get set }

    func start(
        displayID: CGDirectDisplayID,
        pixelWidth: Int,
        pixelHeight: Int,
        preferredCodec: VideoCodecKind,
        qualityPreset: VideoQualityPreset,
        maxFPS: Int
    ) throws
    func stop()
    func requestImmediateKeyframe()
    func updateQualityPreset(_ preset: VideoQualityPreset)
    func handleClientReceiverStatistics(_ statistics: ReceiverStatisticsPayload)
}

extension ScreenCaptureAndEncoder: DisplayCaptureControlling {}

internal enum DisplaySourceNameTruncator {
    static func truncate(_ value: String, maximumUTF8Bytes: Int = ProtocolConstants.maximumDisplaySourceNameUTF8ByteCount) -> String {
        guard value.utf8.count > maximumUTF8Bytes else { return value }
        var result = ""
        var byteCount = 0
        for character in value {
            let characterByteCount = character.utf8.count
            guard byteCount + characterByteCount <= maximumUTF8Bytes else { break }
            result.append(character)
            byteCount += characterByteCount
        }
        return result
    }
}

private func koalaDisplayReconfigurationCallback(
    _ display: CGDirectDisplayID,
    _ flags: CGDisplayChangeSummaryFlags,
    _ userInfo: UnsafeMutableRawPointer?
) {
    guard let userInfo else { return }
    Unmanaged<PhysicalDisplayCatalog>.fromOpaque(userInfo).takeUnretainedValue().displayConfigurationDidChange()
}

internal final class PhysicalDisplayCatalog: PhysicalDisplayCataloging {
    var onDisplaysChanged: (() -> Void)?
    private let callbackLock = NSLock()
    private var isMonitoring = false

    func startMonitoring() {
        callbackLock.lock()
        let shouldRegister = !isMonitoring
        isMonitoring = true
        callbackLock.unlock()
        guard shouldRegister else { return }
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        if CGDisplayRegisterReconfigurationCallback(koalaDisplayReconfigurationCallback, pointer) != .success {
            callbackLock.lock()
            isMonitoring = false
            callbackLock.unlock()
        }
    }

    func stopMonitoring() {
        callbackLock.lock()
        let shouldRemove = isMonitoring
        isMonitoring = false
        callbackLock.unlock()
        guard shouldRemove else { return }
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        _ = CGDisplayRemoveReconfigurationCallback(koalaDisplayReconfigurationCallback, pointer)
    }

    fileprivate func displayConfigurationDidChange() {
        callbackLock.lock()
        let isActive = isMonitoring
        callbackLock.unlock()
        guard isActive else { return }
        onDisplaysChanged?()
    }

    func physicalDisplays() throws -> [DisplaySourceSnapshot] {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<[DisplaySourceSnapshot], Error> = .failure(DisplaySourceCatalogError.unavailable)

        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, error in
            if let error {
                result = .failure(error)
                semaphore.signal()
                return
            }
            let capturableIdentifiers = Set(content?.displays.map(\.displayID) ?? [])
            var snapshots = Self.currentCapturableSnapshots(capturableIdentifiers: capturableIdentifiers)
            let identifiers = Set(snapshots.map(\.displayIdentifier))
            DispatchQueue.main.async {
                let names = Self.displayNamesOnMainThread(identifiers: identifiers)
                for index in snapshots.indices {
                    let fallback = "显示器 \(snapshots[index].displayIdentifier)"
                    let proposedName = names[snapshots[index].displayIdentifier] ?? fallback
                    let nonemptyName = proposedName.isEmpty ? fallback : proposedName
                    snapshots[index].displayName = DisplaySourceNameTruncator.truncate(nonemptyName)
                }
                snapshots.sort {
                    if $0.isMain != $1.isMain {
                        return $0.isMain
                    }
                    if $0.displayName != $1.displayName {
                        return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
                    }
                    return $0.displayIdentifier < $1.displayIdentifier
                }
                result = .success(Array(snapshots.prefix(ProtocolConstants.maximumPhysicalDisplayCount)))
                semaphore.signal()
            }
        }

        guard semaphore.wait(timeout: .now() + 5) == .success else {
            throw DisplaySourceCatalogError.timeout
        }
        return try result.get()
    }

    private static func currentCapturableSnapshots(
        capturableIdentifiers: Set<CGDirectDisplayID>
    ) -> [DisplaySourceSnapshot] {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else { return [] }
        var identifiers = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &identifiers, &displayCount) == .success else { return [] }
        let mainDisplayIdentifier = CGMainDisplayID()
        var snapshots: [DisplaySourceSnapshot] = []
        for displayIdentifier in identifiers.prefix(Int(displayCount)) {
            guard capturableIdentifiers.contains(displayIdentifier),
                  CGDisplayVendorNumber(displayIdentifier) != 0x5053,
                  let mode = CGDisplayCopyDisplayMode(displayIdentifier) else {
                continue
            }
            let bounds = CGDisplayBounds(displayIdentifier)
            let logicalWidth = Int(bounds.width.rounded())
            let logicalHeight = Int(bounds.height.rounded())
            guard logicalWidth > 0,
                  logicalHeight > 0,
                  logicalWidth <= ProtocolConstants.maximumDisplaySourceDimension,
                  logicalHeight <= ProtocolConstants.maximumDisplaySourceDimension,
                  let encodedSize = PhysicalDisplayEncodingSizeCalculator.calculate(
                      renderedPixelWidth: mode.pixelWidth,
                      renderedPixelHeight: mode.pixelHeight
                  ) else {
                continue
            }
            snapshots.append(DisplaySourceSnapshot(
                target: .physicalDisplay(displayIdentifier: displayIdentifier),
                displayIdentifier: displayIdentifier,
                displayName: "",
                isMain: displayIdentifier == mainDisplayIdentifier,
                globalBounds: bounds,
                logicalWidth: Double(logicalWidth),
                logicalHeight: Double(logicalHeight),
                renderedPixelWidth: UInt32(mode.pixelWidth),
                renderedPixelHeight: UInt32(mode.pixelHeight),
                encodedPixelWidth: UInt32(encodedSize.width),
                encodedPixelHeight: UInt32(encodedSize.height),
                refreshRate: mode.refreshRate > 0 ? mode.refreshRate : 60,
                orientation: bounds.width >= bounds.height ? .landscape : .portrait,
                vendorNumber: CGDisplayVendorNumber(displayIdentifier),
                modelNumber: CGDisplayModelNumber(displayIdentifier),
                serialNumber: CGDisplaySerialNumber(displayIdentifier)
            ))
        }
        let serialNumberCounts = Dictionary(
            snapshots.filter { $0.serialNumber != 0 }.map { ($0.hardwareIdentity, 1) },
            uniquingKeysWith: +
        )
        for index in snapshots.indices where snapshots[index].serialNumber != 0 {
            let key = snapshots[index].hardwareIdentity
            snapshots[index].serialNumberIsDuplicated = (serialNumberCounts[key] ?? 0) > 1
        }
        return snapshots
    }

    private static func displayNamesOnMainThread(
        identifiers: Set<CGDirectDisplayID>
    ) -> [CGDirectDisplayID: String] {
        var result: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let identifier = number.uint32Value
            if identifiers.contains(identifier) {
                result[identifier] = screen.localizedName
            }
        }
        return result
    }
}
