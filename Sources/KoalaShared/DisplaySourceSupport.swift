import CoreGraphics
import Foundation

public extension ProtocolConstants {
    static let displaySourceMinimumProtocolVersion: UInt16 = 7
    static let maximumDisplaySourceNameUTF8ByteCount = 128
    static let maximumPhysicalDisplayCount = 32
    static let maximumDisplaySourceDimension = 16_384
    static let maximumDisplaySourceMessageUTF8ByteCount = 1024
    static let maximumPhysicalDisplayEncodedLongEdge = 2880
}

public enum DisplaySourceTarget: Equatable, Sendable {
    case virtualDisplay
    case physicalDisplay(displayIdentifier: UInt32)

    func encode(into encoder: inout BinaryEncoder) {
        switch self {
        case .virtualDisplay:
            encoder.writeUInt8(0)
            encoder.writeUInt32(0)
        case .physicalDisplay(let displayIdentifier):
            encoder.writeUInt8(1)
            encoder.writeUInt32(displayIdentifier)
        }
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> DisplaySourceTarget {
        let kind = try decoder.readUInt8()
        let displayIdentifier = try decoder.readUInt32()
        switch kind {
        case 0:
            guard displayIdentifier == 0 else {
                throw BinaryCodecError.invalidValue(field: "displaySource.virtualDisplayIdentifier")
            }
            return .virtualDisplay
        case 1:
            guard displayIdentifier != 0 else {
                throw BinaryCodecError.invalidValue(field: "displaySource.physicalDisplayIdentifier")
            }
            return .physicalDisplay(displayIdentifier: displayIdentifier)
        default:
            throw BinaryCodecError.invalidEnumRawValue(typeName: "DisplaySourceTarget", rawValue: Int(kind))
        }
    }
}

public struct AuthenticationResponseWithInitialDisplaySourcePayload: Equatable, Sendable {
    public var clientNonce: Data
    public var clientHMAC: Data
    public var initialTarget: DisplaySourceTarget
    /// From protocol 11, the phone's installation identifier (`installationIdentifierByteCount` random bytes,
    /// the same on every path and every reconnect of one installation). It is appended only after a `hello` of
    /// version 11 or later, which a Mac answers with a challenge only when it runs protocol 11 or later, so an
    /// older Mac never receives these bytes. It is not covered by the client HMAC: it only decides whether the
    /// Mac tells a replaced session that another device took over (`sessionTakenOver`).
    public var installationIdentifier: Data?

    public init(
        clientNonce: Data,
        clientHMAC: Data,
        initialTarget: DisplaySourceTarget,
        installationIdentifier: Data? = nil
    ) {
        self.clientNonce = clientNonce
        self.clientHMAC = clientHMAC
        self.initialTarget = initialTarget
        self.installationIdentifier = installationIdentifier
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeData(clientNonce)
        encoder.writeData(clientHMAC)
        initialTarget.encode(into: &encoder)
        if let installationIdentifier {
            encoder.writeData(installationIdentifier)
        }
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        let clientNonce = try decoder.readData(maximumBytes: 256)
        let clientHMAC = try decoder.readData(maximumBytes: 256)
        let initialTarget = try DisplaySourceTarget.decode(from: &decoder)
        var installationIdentifier: Data?
        if decoder.remainingByteCount > 0 {
            let identifier = try decoder.readData(maximumBytes: ProtocolConstants.installationIdentifierByteCount)
            guard identifier.count == ProtocolConstants.installationIdentifierByteCount else {
                throw BinaryCodecError.invalidValue(field: "installationIdentifier")
            }
            installationIdentifier = identifier
        }
        return Self(
            clientNonce: clientNonce,
            clientHMAC: clientHMAC,
            initialTarget: initialTarget,
            installationIdentifier: installationIdentifier
        )
    }
}

public struct DisplaySourceListRequestPayload: Equatable, Sendable {
    public var requestID: UInt64

    public init(requestID: UInt64) {
        self.requestID = requestID
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(requestID)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        Self(requestID: try decoder.readUInt64())
    }
}

public struct PhysicalDisplayInfo: Equatable, Sendable {
    public var displayIdentifier: UInt32
    public var name: String
    public var logicalWidth: UInt32
    public var logicalHeight: UInt32
    public var renderedPixelWidth: UInt32
    public var renderedPixelHeight: UInt32
    public var isMain: Bool

    public init(
        displayIdentifier: UInt32,
        name: String,
        logicalWidth: UInt32,
        logicalHeight: UInt32,
        renderedPixelWidth: UInt32,
        renderedPixelHeight: UInt32,
        isMain: Bool
    ) {
        self.displayIdentifier = displayIdentifier
        self.name = name
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.renderedPixelWidth = renderedPixelWidth
        self.renderedPixelHeight = renderedPixelHeight
        self.isMain = isMain
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt32(displayIdentifier)
        encoder.writeString(name)
        encoder.writeUInt32(logicalWidth)
        encoder.writeUInt32(logicalHeight)
        encoder.writeUInt32(renderedPixelWidth)
        encoder.writeUInt32(renderedPixelHeight)
        encoder.writeBool(isMain)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        let info = Self(
            displayIdentifier: try decoder.readUInt32(),
            name: try decoder.readString(maximumBytes: ProtocolConstants.maximumDisplaySourceNameUTF8ByteCount),
            logicalWidth: try decoder.readUInt32(),
            logicalHeight: try decoder.readUInt32(),
            renderedPixelWidth: try decoder.readUInt32(),
            renderedPixelHeight: try decoder.readUInt32(),
            isMain: try decoder.readBool()
        )
        guard info.displayIdentifier != 0 else {
            throw BinaryCodecError.invalidValue(field: "physicalDisplay.displayIdentifier")
        }
        guard !info.name.isEmpty else {
            throw BinaryCodecError.invalidValue(field: "physicalDisplay.name")
        }
        for (field, value) in [
            ("physicalDisplay.logicalWidth", info.logicalWidth),
            ("physicalDisplay.logicalHeight", info.logicalHeight),
            ("physicalDisplay.renderedPixelWidth", info.renderedPixelWidth),
            ("physicalDisplay.renderedPixelHeight", info.renderedPixelHeight)
        ] {
            guard value > 0, value <= UInt32(ProtocolConstants.maximumDisplaySourceDimension) else {
                throw BinaryCodecError.invalidValue(field: field)
            }
        }
        return info
    }
}

public struct DisplaySourceListResultPayload: Equatable, Sendable {
    public var requestID: UInt64
    public var entries: [PhysicalDisplayInfo]
    public var currentTarget: DisplaySourceTarget
    public var isSwitching: Bool

    public init(
        requestID: UInt64,
        entries: [PhysicalDisplayInfo],
        currentTarget: DisplaySourceTarget,
        isSwitching: Bool
    ) {
        self.requestID = requestID
        self.entries = entries
        self.currentTarget = currentTarget
        self.isSwitching = isSwitching
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(requestID)
        encoder.writeArray(entries) { encoder, entry in
            entry.encode(into: &encoder)
        }
        currentTarget.encode(into: &encoder)
        encoder.writeBool(isSwitching)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        Self(
            requestID: try decoder.readUInt64(),
            entries: try decoder.readArray(maximumCount: ProtocolConstants.maximumPhysicalDisplayCount) {
                try PhysicalDisplayInfo.decode(from: &$0)
            },
            currentTarget: try DisplaySourceTarget.decode(from: &decoder),
            isSwitching: try decoder.readBool()
        )
    }
}

public struct DisplaySourceSelectionRequestPayload: Equatable, Sendable {
    public var requestID: UInt64
    public var requestedTarget: DisplaySourceTarget

    public init(requestID: UInt64, requestedTarget: DisplaySourceTarget) {
        self.requestID = requestID
        self.requestedTarget = requestedTarget
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(requestID)
        requestedTarget.encode(into: &encoder)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        Self(
            requestID: try decoder.readUInt64(),
            requestedTarget: try DisplaySourceTarget.decode(from: &decoder)
        )
    }
}

public enum DisplaySourceSelectionOutcome: UInt8, Equatable, Sendable {
    case success = 0
    case failure = 1
    case physicalDisplayDisconnected = 2
}

public struct DisplaySourceSelectionResultPayload: Equatable, Sendable {
    public var requestID: UInt64?
    public var changeID: UInt64
    public var outcome: DisplaySourceSelectionOutcome
    public var actualTarget: DisplaySourceTarget
    public var message: String
    /// From protocol 9, the reason as a code (`ProtocolReason`); `message` keeps the Chinese text for older phones.
    public var reason: ProtocolReason?

    public init(
        requestID: UInt64?,
        changeID: UInt64,
        outcome: DisplaySourceSelectionOutcome,
        actualTarget: DisplaySourceTarget,
        message: String = ""
    ) {
        self.requestID = requestID
        self.changeID = changeID
        self.outcome = outcome
        self.actualTarget = actualTarget
        self.message = message
    }

    /// A result whose `message` is the reason's Chinese text, or empty without a reason.
    public init(
        requestID: UInt64?,
        changeID: UInt64,
        outcome: DisplaySourceSelectionOutcome,
        actualTarget: DisplaySourceTarget,
        reason: ProtocolReason?
    ) {
        self.init(
            requestID: requestID,
            changeID: changeID,
            outcome: outcome,
            actualTarget: actualTarget,
            message: reason?.chineseText ?? ""
        )
        self.reason = reason
    }

    func encode(into encoder: inout BinaryEncoder) {
        if let requestID {
            encoder.writeBool(true)
            encoder.writeUInt64(requestID)
        } else {
            encoder.writeBool(false)
        }
        encoder.writeUInt64(changeID)
        encoder.writeUInt8(outcome.rawValue)
        actualTarget.encode(into: &encoder)
        encoder.writeString(message)
        reason?.encode(into: &encoder)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        let requestID = try decoder.readBool() ? try decoder.readUInt64() : nil
        let changeID = try decoder.readUInt64()
        let rawOutcome = try decoder.readUInt8()
        guard let outcome = DisplaySourceSelectionOutcome(rawValue: rawOutcome) else {
            throw BinaryCodecError.invalidEnumRawValue(
                typeName: "DisplaySourceSelectionOutcome",
                rawValue: Int(rawOutcome)
            )
        }
        var payload = Self(
            requestID: requestID,
            changeID: changeID,
            outcome: outcome,
            actualTarget: try DisplaySourceTarget.decode(from: &decoder),
            message: try decoder.readString(maximumBytes: ProtocolConstants.maximumDisplaySourceMessageUTF8ByteCount)
        )
        payload.reason = try ProtocolReason.decodeIfPresent(from: &decoder)
        return payload
    }
}

public struct DisplaySourceReadyPayload: Equatable, Sendable {
    public var changeID: UInt64

    public init(changeID: UInt64) {
        self.changeID = changeID
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(changeID)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        let payload = Self(changeID: try decoder.readUInt64())
        guard payload.changeID != 0 else {
            throw BinaryCodecError.invalidValue(field: "displaySourceReady.changeID")
        }
        return payload
    }
}

public struct PhysicalDisplayEncodingSize: Equatable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public enum PhysicalDisplayEncodingSizeCalculator {
    public static func calculate(
        renderedPixelWidth: Int,
        renderedPixelHeight: Int,
        maximumLongEdge: Int = ProtocolConstants.maximumPhysicalDisplayEncodedLongEdge
    ) -> PhysicalDisplayEncodingSize? {
        guard renderedPixelWidth >= 2,
              renderedPixelHeight >= 2,
              renderedPixelWidth <= ProtocolConstants.maximumDisplaySourceDimension,
              renderedPixelHeight <= ProtocolConstants.maximumDisplaySourceDimension,
              maximumLongEdge >= 2,
              maximumLongEdge <= ProtocolConstants.maximumDisplaySourceDimension,
              maximumLongEdge.isMultiple(of: 2) else {
            return nil
        }

        let sourceLongEdge = max(renderedPixelWidth, renderedPixelHeight)
        let scale = min(1.0, Double(maximumLongEdge) / Double(sourceLongEdge))
        guard scale.isFinite, scale > 0 else { return nil }
        guard let width = nearestEvenDimension(
            renderedPixelWidth,
            scale: scale,
            isLongEdge: renderedPixelWidth == sourceLongEdge,
            maximumLongEdge: maximumLongEdge
        ), let height = nearestEvenDimension(
            renderedPixelHeight,
            scale: scale,
            isLongEdge: renderedPixelHeight == sourceLongEdge,
            maximumLongEdge: maximumLongEdge
        ) else {
            return nil
        }
        return PhysicalDisplayEncodingSize(width: width, height: height)
    }

    private static func nearestEvenDimension(
        _ source: Int,
        scale: Double,
        isLongEdge: Bool,
        maximumLongEdge: Int
    ) -> Int? {
        let scaled = Double(source) * scale
        guard scaled.isFinite, scaled > 0 else { return nil }
        var result = max(2, Int((scaled / 2).rounded()) * 2)
        if result > source {
            result = max(2, source - (source % 2))
        }
        if isLongEdge, result > maximumLongEdge {
            result = maximumLongEdge
        }
        return result
    }
}

public enum DisplaySourceCoordinateMapper {
    /// 将所选显示器的逻辑坐标转换为 Quartz 全局坐标。
    public static func globalPoint(
        localPoint: CGPoint,
        bounds: CGRect,
        edgeInset: CGFloat = 0.5
    ) -> CGPoint? {
        guard localPoint.x.isFinite,
              localPoint.y.isFinite,
              bounds.minX.isFinite,
              bounds.minY.isFinite,
              bounds.width.isFinite,
              bounds.height.isFinite,
              edgeInset.isFinite,
              edgeInset >= 0,
              bounds.width > edgeInset * 2,
              bounds.height > edgeInset * 2 else {
            return nil
        }
        let clampedLocalX = min(max(edgeInset, localPoint.x), bounds.width - edgeInset)
        let clampedLocalY = min(max(edgeInset, localPoint.y), bounds.height - edgeInset)
        return CGPoint(
            x: bounds.minX + clampedLocalX,
            y: bounds.minY + clampedLocalY
        )
    }
}
