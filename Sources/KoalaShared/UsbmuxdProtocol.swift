import Foundation
import CoreFoundation

public enum UsbmuxdError: Error, Equatable, LocalizedError {
    case invalidHeaderLength(UInt32)
    case unsupportedMessageType(UInt32)
    case invalidPropertyList
    case missingRequiredField(String)
    case socketConnectionFailed(String)
    case connectRejected(resultCode: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidHeaderLength(let length):
            return "usbmuxd 报文头长度异常：\(length)"
        case .unsupportedMessageType(let type):
            return "usbmuxd 不支持的消息类型：\(type)"
        case .invalidPropertyList:
            return "usbmuxd plist 解析失败"
        case .missingRequiredField(let field):
            return "usbmuxd 报文缺少字段：\(field)"
        case .socketConnectionFailed(let detail):
            return "连接 /var/run/usbmuxd 失败：\(detail)"
        case .connectRejected(let code):
            return "usbmuxd Connect 被拒绝（Result=\(code)）"
        }
    }
}

public struct UsbmuxdDeviceRecord: Equatable, Sendable {
    public var deviceIdentifier: Int
    public var serialNumber: String
    public var connectionType: String
    public var productIdentifier: Int?

    public var isUSBConnection: Bool {
        connectionType.uppercased() == "USB"
    }

    public init(
        deviceIdentifier: Int,
        serialNumber: String,
        connectionType: String,
        productIdentifier: Int? = nil
    ) {
        self.deviceIdentifier = deviceIdentifier
        self.serialNumber = serialNumber
        self.connectionType = connectionType
        self.productIdentifier = productIdentifier
    }
}

public enum UsbmuxdInboundMessage: Equatable, Sendable {
    case result(tag: UInt32, resultCode: Int)
    case deviceAttached(UsbmuxdDeviceRecord)
    case deviceDetached(deviceIdentifier: Int)
    case deviceList(tag: UInt32, devices: [UsbmuxdDeviceRecord])
}

public enum UsbmuxdPacketCodec {
    public static let headerByteCount = 16
    public static let protocolVersionPlist: UInt32 = 1
    public static let messageTypePlist: UInt32 = 8
    public static let maximumPacketByteCount: UInt32 = 1024 * 1024

    public static func hostPortToNetworkByteOrderInteger(_ hostPort: UInt16) -> Int {
        Int(CFSwapInt16HostToBig(hostPort))
    }

    public static func networkByteOrderIntegerToHostPort(_ networkPort: Int) -> UInt16 {
        CFSwapInt16BigToHost(UInt16(truncatingIfNeeded: networkPort))
    }

    public static func encodePlistPacket(tag: UInt32, dictionary: [String: Any]) throws -> Data {
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: dictionary,
            format: .xml,
            options: 0
        )
        let totalLength = UInt32(headerByteCount + plistData.count)
        var packet = Data(capacity: Int(totalLength))
        appendUInt32LittleEndian(totalLength, to: &packet)
        appendUInt32LittleEndian(protocolVersionPlist, to: &packet)
        appendUInt32LittleEndian(messageTypePlist, to: &packet)
        appendUInt32LittleEndian(tag, to: &packet)
        packet.append(plistData)
        return packet
    }

    public static func makeListenPacket(
        tag: UInt32,
        programName: String = "koala-mac",
        clientVersion: String = "1.0"
    ) throws -> Data {
        try encodePlistPacket(
            tag: tag,
            dictionary: [
                "MessageType": "Listen",
                "ProgName": programName,
                "ClientVersionString": clientVersion,
                "kLibUSBMuxVersion": 3
            ]
        )
    }

    public static func makeListDevicesPacket(
        tag: UInt32,
        programName: String = "koala-mac",
        clientVersion: String = "1.0"
    ) throws -> Data {
        try encodePlistPacket(
            tag: tag,
            dictionary: [
                "MessageType": "ListDevices",
                "ProgName": programName,
                "ClientVersionString": clientVersion,
                "kLibUSBMuxVersion": 3
            ]
        )
    }

    public static func makeConnectPacket(
        tag: UInt32,
        deviceIdentifier: Int,
        hostPort: UInt16,
        programName: String = "koala-mac",
        clientVersion: String = "1.0"
    ) throws -> Data {
        try encodePlistPacket(
            tag: tag,
            dictionary: [
                "MessageType": "Connect",
                "ProgName": programName,
                "ClientVersionString": clientVersion,
                "DeviceID": deviceIdentifier,
                "PortNumber": hostPortToNetworkByteOrderInteger(hostPort)
            ]
        )
    }

    public static func decodePacket(_ packetData: Data) throws -> (tag: UInt32, plist: [String: Any]) {
        guard packetData.count >= headerByteCount else {
            throw UsbmuxdError.invalidHeaderLength(UInt32(packetData.count))
        }
        let bytes = Array(packetData)
        let totalLength = readUInt32LittleEndian(bytes, offset: 0)
        _ = readUInt32LittleEndian(bytes, offset: 4) // version
        let messageType = readUInt32LittleEndian(bytes, offset: 8)
        let tag = readUInt32LittleEndian(bytes, offset: 12)

        guard totalLength >= UInt32(headerByteCount),
              totalLength <= maximumPacketByteCount,
              Int(totalLength) == packetData.count else {
            throw UsbmuxdError.invalidHeaderLength(totalLength)
        }
        guard messageType == messageTypePlist else {
            throw UsbmuxdError.unsupportedMessageType(messageType)
        }
        let body = Data(bytes[headerByteCount..<Int(totalLength)])
        let rawPlist = try PropertyListSerialization.propertyList(from: body, options: [], format: nil)
        guard let dictionary = rawPlist as? [String: Any] else {
            throw UsbmuxdError.invalidPropertyList
        }
        return (tag, dictionary)
    }

    public static func parseInboundMessage(from packetData: Data) throws -> UsbmuxdInboundMessage {
        let (tag, dict) = try decodePacket(packetData)
        if let deviceListRaw = dict["DeviceList"] as? [[String: Any]] {
            let records = try deviceListRaw.compactMap { entry -> UsbmuxdDeviceRecord? in
                try parseDeviceEntry(entry)
            }
            return .deviceList(tag: tag, devices: records)
        }

        guard let messageType = dict["MessageType"] as? String else {
            throw UsbmuxdError.missingRequiredField("MessageType")
        }

        switch messageType {
        case "Result":
            guard let number = dict["Number"] as? Int else {
                throw UsbmuxdError.missingRequiredField("Number")
            }
            return .result(tag: tag, resultCode: number)
        case "Attached":
            guard let record = try parseDeviceEntry(dict) else {
                throw UsbmuxdError.missingRequiredField("Properties")
            }
            return .deviceAttached(record)
        case "Detached":
            guard let deviceID = dict["DeviceID"] as? Int else {
                throw UsbmuxdError.missingRequiredField("DeviceID")
            }
            return .deviceDetached(deviceIdentifier: deviceID)
        default:
            throw UsbmuxdError.missingRequiredField("Unsupported MessageType: \(messageType)")
        }
    }

    private static func parseDeviceEntry(_ dict: [String: Any]) throws -> UsbmuxdDeviceRecord? {
        let properties = (dict["Properties"] as? [String: Any]) ?? dict
        guard let deviceID = (dict["DeviceID"] as? Int) ?? (properties["DeviceID"] as? Int) else {
            return nil
        }
        let serial = (properties["SerialNumber"] as? String) ?? ""
        let connectionType = (properties["ConnectionType"] as? String) ?? "USB"
        let productID = properties["ProductID"] as? Int
        return UsbmuxdDeviceRecord(
            deviceIdentifier: deviceID,
            serialNumber: serial,
            connectionType: connectionType,
            productIdentifier: productID
        )
    }

    private static func appendUInt32LittleEndian(_ value: UInt32, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    public static func readUInt32LittleEndian(_ bytes: [UInt8], offset: Int) -> UInt32 {
        let b0 = UInt32(bytes[offset])
        let b1 = UInt32(bytes[offset + 1]) << 8
        let b2 = UInt32(bytes[offset + 2]) << 16
        let b3 = UInt32(bytes[offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }
}

public struct UsbmuxdStreamDecoder {
    private var buffer = Data()

    public init() {}

    public var bufferedByteCount: Int {
        buffer.count
    }

    public mutating func append(_ chunk: Data) throws -> [UsbmuxdInboundMessage] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        var results: [UsbmuxdInboundMessage] = []

        while buffer.count >= UsbmuxdPacketCodec.headerByteCount {
            let start = buffer.startIndex
            let headerBytes = Array(buffer[start..<(start + 4)])
            let totalLength = UsbmuxdPacketCodec.readUInt32LittleEndian(headerBytes, offset: 0)
            guard totalLength >= UInt32(UsbmuxdPacketCodec.headerByteCount),
                  totalLength <= UsbmuxdPacketCodec.maximumPacketByteCount else {
                throw UsbmuxdError.invalidHeaderLength(totalLength)
            }
            guard buffer.count >= Int(totalLength) else {
                break
            }
            let packetSlice = Data(buffer[start..<(start + Int(totalLength))])
            buffer.removeSubrange(start..<(start + Int(totalLength)))
            if buffer.isEmpty {
                buffer = Data()
            }
            results.append(try UsbmuxdPacketCodec.parseInboundMessage(from: packetSlice))
        }
        return results
    }
}
