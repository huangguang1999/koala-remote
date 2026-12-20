import Foundation

public extension ProtocolConstants {
    static let fileTransferMinimumProtocolVersion: UInt16 = 6
    static let maximumFileTransferByteCount: UInt64 = 2 * 1024 * 1024 * 1024
    static let maximumFileTransferChunkByteCount = 64 * 1024
    static let maximumFileTransferUnacknowledgedByteCount = 256 * 1024
    static let maximumFileNameUTF8ByteCount = 255
    static let maximumFileListEntryCount = 500
}

public enum FileTransferNameError: Error, Equatable, LocalizedError {
    case emptyOrReservedName

    public var errorDescription: String? {
        "文件名不能为空，也不能是 . 或 .."
    }
}

public enum FileTransferNameSanitizer {
    public static func sanitize(_ proposedName: String) throws -> String {
        let normalizedSeparators = proposedName.replacingOccurrences(of: "\\", with: "/")
        let lastComponent = normalizedSeparators.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let filteredScalars = lastComponent.unicodeScalars.filter { scalar in
            scalar != ":" && scalar != "/" && scalar != "\\" && !CharacterSet.controlCharacters.contains(scalar)
        }
        let cleaned = String(String.UnicodeScalarView(filteredScalars))
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else {
            throw FileTransferNameError.emptyOrReservedName
        }
        guard cleaned.utf8.count > ProtocolConstants.maximumFileNameUTF8ByteCount else { return cleaned }

        let maximum = ProtocolConstants.maximumFileNameUTF8ByteCount
        let pathExtension = (cleaned as NSString).pathExtension
        guard !pathExtension.isEmpty else { return truncate(cleaned, maximumUTF8Bytes: maximum) }
        let suffix = "." + pathExtension
        let suffixBytes = suffix.utf8.count
        guard suffixBytes < maximum else { return truncate(cleaned, maximumUTF8Bytes: maximum) }
        let base = (cleaned as NSString).deletingPathExtension
        return truncate(base, maximumUTF8Bytes: maximum - suffixBytes) + suffix
    }

    private static func truncate(_ value: String, maximumUTF8Bytes: Int) -> String {
        var result = ""
        var byteCount = 0
        for character in value {
            let characterBytes = character.utf8.count
            guard byteCount + characterBytes <= maximumUTF8Bytes else { break }
            result.append(character)
            byteCount += characterBytes
        }
        return result
    }
}

/// Offset/window arithmetic shared by both senders. File I/O and transport remain outside this value type.
public struct FileTransferSendWindow {
    public private(set) var nextOffset: UInt64 = 0
    public private(set) var acknowledgedOffset: UInt64 = 0

    public init() {}

    public var unacknowledgedByteCount: UInt64 { nextOffset - acknowledgedOffset }

    public func nextChunkLength(fileSize: UInt64) -> Int {
        guard nextOffset < fileSize else { return 0 }
        let availableWindow = UInt64(ProtocolConstants.maximumFileTransferUnacknowledgedByteCount)
            - unacknowledgedByteCount
        guard availableWindow > 0 else { return 0 }
        return Int(min(
            UInt64(ProtocolConstants.maximumFileTransferChunkByteCount),
            availableWindow,
            fileSize - nextOffset
        ))
    }

    public mutating func markSent(byteCount: Int) {
        nextOffset += UInt64(byteCount)
    }

    public mutating func acknowledge(_ offset: UInt64) -> Bool {
        guard offset >= acknowledgedOffset, offset <= nextOffset else { return false }
        acknowledgedOffset = offset
        return true
    }
}

public struct FileTransferListRequestPayload: Equatable, Sendable {
    public var requestID: UInt64
    public init(requestID: UInt64) { self.requestID = requestID }

    func encode(into encoder: inout BinaryEncoder) { encoder.writeUInt64(requestID) }
    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        .init(requestID: try decoder.readUInt64())
    }
}

public struct FileTransferListEntry: Equatable, Sendable {
    public var name: String
    public var size: UInt64
    public var modificationTimestampNanoseconds: Int64

    public init(name: String, size: UInt64, modificationTimestampNanoseconds: Int64) {
        self.name = name
        self.size = size
        self.modificationTimestampNanoseconds = modificationTimestampNanoseconds
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeString(name)
        encoder.writeUInt64(size)
        encoder.writeInt64(modificationTimestampNanoseconds)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        .init(
            name: try decoder.readString(maximumBytes: ProtocolConstants.maximumFileNameUTF8ByteCount),
            size: try decoder.readUInt64(),
            modificationTimestampNanoseconds: try decoder.readInt64()
        )
    }
}

public struct FileTransferListResultPayload: Equatable, Sendable {
    public var requestID: UInt64
    public var entries: [FileTransferListEntry]
    public var unavailableReason: String?
    /// From protocol 9, why the list is unavailable as a code (`ProtocolReason`); `unavailableReason` keeps the
    /// Chinese text for older phones.
    public var reason: ProtocolReason?

    public init(requestID: UInt64, entries: [FileTransferListEntry]) {
        self.requestID = requestID
        self.entries = entries
        self.unavailableReason = nil
    }

    public init(requestID: UInt64, unavailableReason: String) {
        self.requestID = requestID
        self.entries = []
        self.unavailableReason = unavailableReason
    }

    /// An unavailable list whose `unavailableReason` is the reason's Chinese text.
    public init(requestID: UInt64, reason: ProtocolReason) {
        self.init(requestID: requestID, unavailableReason: reason.chineseText)
        self.reason = reason
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(requestID)
        encoder.writeBool(unavailableReason == nil)
        if unavailableReason == nil {
            encoder.writeArray(entries) { $0.writeString($1.name); $0.writeUInt64($1.size); $0.writeInt64($1.modificationTimestampNanoseconds) }
        } else {
            encoder.writeString(unavailableReason ?? "文件传输不可用")
        }
        reason?.encode(into: &encoder)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        let requestID = try decoder.readUInt64()
        var payload: Self
        if try decoder.readBool() {
            payload = .init(requestID: requestID, entries: try decoder.readArray(maximumCount: ProtocolConstants.maximumFileListEntryCount) {
                try FileTransferListEntry.decode(from: &$0)
            })
        } else {
            payload = .init(requestID: requestID, unavailableReason: try decoder.readString(maximumBytes: 2048))
        }
        payload.reason = try ProtocolReason.decodeIfPresent(from: &decoder)
        return payload
    }
}

public struct FileTransferDownloadRequestPayload: Equatable, Sendable {
    public var transferID: UInt64
    public var name: String
    public var expectedSize: UInt64
    public var expectedModificationTimestampNanoseconds: Int64

    public init(transferID: UInt64, name: String, expectedSize: UInt64, expectedModificationTimestampNanoseconds: Int64) {
        self.transferID = transferID
        self.name = name
        self.expectedSize = expectedSize
        self.expectedModificationTimestampNanoseconds = expectedModificationTimestampNanoseconds
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(transferID)
        encoder.writeString(name)
        encoder.writeUInt64(expectedSize)
        encoder.writeInt64(expectedModificationTimestampNanoseconds)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        let request = Self(
            transferID: try decoder.readUInt64(),
            name: try decoder.readString(maximumBytes: ProtocolConstants.maximumFileNameUTF8ByteCount),
            expectedSize: try decoder.readUInt64(),
            expectedModificationTimestampNanoseconds: try decoder.readInt64()
        )
        guard request.expectedSize <= ProtocolConstants.maximumFileTransferByteCount else {
            throw BinaryCodecError.payloadTooLarge(UInt32.max)
        }
        return request
    }
}

public struct FileTransferStartPayload: Equatable, Sendable {
    public var transferID: UInt64
    public var name: String
    public var size: UInt64

    public init(transferID: UInt64, name: String, size: UInt64) {
        self.transferID = transferID
        self.name = name
        self.size = size
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(transferID)
        encoder.writeString(name)
        encoder.writeUInt64(size)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        let payload = Self(
            transferID: try decoder.readUInt64(),
            name: try decoder.readString(maximumBytes: ProtocolConstants.maximumFileNameUTF8ByteCount),
            size: try decoder.readUInt64()
        )
        guard payload.size <= ProtocolConstants.maximumFileTransferByteCount else {
            throw BinaryCodecError.payloadTooLarge(UInt32.max)
        }
        return payload
    }
}

public struct FileTransferDataPayload: Equatable, Sendable {
    public var transferID: UInt64
    public var offset: UInt64
    public var data: Data

    public init(transferID: UInt64, offset: UInt64, data: Data) {
        self.transferID = transferID
        self.offset = offset
        self.data = data
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(transferID)
        encoder.writeUInt64(offset)
        encoder.writeData(data)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        let payload = Self(
            transferID: try decoder.readUInt64(),
            offset: try decoder.readUInt64(),
            data: try decoder.readData(maximumBytes: ProtocolConstants.maximumFileTransferChunkByteCount)
        )
        guard payload.offset <= ProtocolConstants.maximumFileTransferByteCount,
              UInt64(payload.data.count) <= ProtocolConstants.maximumFileTransferByteCount - payload.offset else {
            throw BinaryCodecError.payloadTooLarge(UInt32.max)
        }
        return payload
    }
}

public struct FileTransferAcknowledgmentPayload: Equatable, Sendable {
    public var transferID: UInt64
    public var receivedByteCount: UInt64
    public init(transferID: UInt64, receivedByteCount: UInt64) {
        self.transferID = transferID
        self.receivedByteCount = receivedByteCount
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(transferID)
        encoder.writeUInt64(receivedByteCount)
    }
    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        let payload = Self(transferID: try decoder.readUInt64(), receivedByteCount: try decoder.readUInt64())
        guard payload.receivedByteCount <= ProtocolConstants.maximumFileTransferByteCount else {
            throw BinaryCodecError.payloadTooLarge(UInt32.max)
        }
        return payload
    }
}

public struct FileTransferEndPayload: Equatable, Sendable {
    public var transferID: UInt64
    public var sha256: Data
    public init(transferID: UInt64, sha256: Data) {
        self.transferID = transferID
        self.sha256 = sha256
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(transferID)
        encoder.writeData(sha256)
    }
    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        let payload = Self(transferID: try decoder.readUInt64(), sha256: try decoder.readData(maximumBytes: 32))
        guard payload.sha256.count == 32 else { throw BinaryCodecError.negativeOrInvalidLength(payload.sha256.count) }
        return payload
    }
}

public struct FileTransferResultPayload: Equatable, Sendable {
    public var transferID: UInt64
    public var sha256: Data?
    public var finalFileName: String?
    public var failureReason: String?
    /// From protocol 9, why the transfer failed as a code (`ProtocolReason`); `failureReason` keeps the Chinese
    /// text for older phones. Only the Mac sets it.
    public var reason: ProtocolReason?

    public init(transferID: UInt64, sha256: Data, finalFileName: String) {
        self.transferID = transferID
        self.sha256 = sha256
        self.finalFileName = finalFileName
        self.failureReason = nil
    }

    public init(transferID: UInt64, failureReason: String) {
        self.transferID = transferID
        self.sha256 = nil
        self.finalFileName = nil
        self.failureReason = failureReason
    }

    /// A failed transfer whose `failureReason` is the reason's Chinese text.
    public init(transferID: UInt64, reason: ProtocolReason) {
        self.init(transferID: transferID, failureReason: reason.chineseText)
        self.reason = reason
    }

    public var isSuccess: Bool { failureReason == nil }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(transferID)
        encoder.writeBool(isSuccess)
        if isSuccess {
            encoder.writeData(sha256 ?? Data())
            encoder.writeString(finalFileName ?? "")
        } else {
            encoder.writeString(failureReason ?? "传输失败")
        }
        reason?.encode(into: &encoder)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        let transferID = try decoder.readUInt64()
        var payload: Self
        if try decoder.readBool() {
            payload = Self(transferID: transferID, sha256: try decoder.readData(maximumBytes: 32), finalFileName: try decoder.readString(maximumBytes: ProtocolConstants.maximumFileNameUTF8ByteCount))
            guard payload.sha256?.count == 32 else { throw BinaryCodecError.negativeOrInvalidLength(payload.sha256?.count ?? 0) }
        } else {
            payload = .init(transferID: transferID, failureReason: try decoder.readString(maximumBytes: 2048))
        }
        payload.reason = try ProtocolReason.decodeIfPresent(from: &decoder)
        return payload
    }
}

public struct FileTransferCancelPayload: Equatable, Sendable {
    public var transferID: UInt64
    public var reason: String
    public init(transferID: UInt64, reason: String = "已取消") {
        self.transferID = transferID
        self.reason = reason
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(transferID)
        encoder.writeString(reason)
    }
    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        .init(transferID: try decoder.readUInt64(), reason: try decoder.readString(maximumBytes: 2048))
    }
}
