import Foundation

public enum BinaryCodecError: Error, Equatable, LocalizedError {
    case truncatedData(needed: Int, remaining: Int)
    case invalidUTF8String
    case invalidEnumRawValue(typeName: String, rawValue: Int)
    case invalidFrameMagic(UInt16)
    case payloadTooLarge(UInt32)
    case negativeOrInvalidLength(Int)
    case invalidValue(field: String)
    case trailingBytes(Int)

    public var errorDescription: String? {
        switch self {
        case .truncatedData(let needed, let remaining):
            return "二进制消息长度不足：需要 \(needed) 字节，剩余 \(remaining) 字节"
        case .invalidUTF8String:
            return "二进制消息包含非法 UTF-8 字符串"
        case .invalidEnumRawValue(let typeName, let rawValue):
            return "枚举 \(typeName) 遇到未知原始值 \(rawValue)"
        case .invalidFrameMagic(let magic):
            return String(format: "协议帧魔数错误：0x%04X", magic)
        case .payloadTooLarge(let length):
            return "协议帧负载过大：\(length) 字节"
        case .negativeOrInvalidLength(let length):
            return "非法长度字段：\(length)"
        case .invalidValue(let field):
            return "协议字段值无效：\(field)"
        case .trailingBytes(let remaining):
            return "协议帧解析后存在多余尾部字节：\(remaining)"
        }
    }
}

public struct BinaryEncoder {
    public private(set) var data: Data

    public init(capacity: Int = 128) {
        self.data = Data()
        self.data.reserveCapacity(capacity)
    }

    public mutating func writeUInt8(_ value: UInt8) {
        data.append(value)
    }

    public mutating func writeBool(_ value: Bool) {
        data.append(value ? 1 : 0)
    }

    public mutating func writeUInt16(_ value: UInt16) {
        var bigEndianValue = value.bigEndian
        withUnsafeBytes(of: &bigEndianValue) { data.append(contentsOf: $0) }
    }

    public mutating func writeUInt32(_ value: UInt32) {
        var bigEndianValue = value.bigEndian
        withUnsafeBytes(of: &bigEndianValue) { data.append(contentsOf: $0) }
    }

    public mutating func writeInt32(_ value: Int32) {
        var bigEndianValue = value.bigEndian
        withUnsafeBytes(of: &bigEndianValue) { data.append(contentsOf: $0) }
    }

    public mutating func writeUInt64(_ value: UInt64) {
        var bigEndianValue = value.bigEndian
        withUnsafeBytes(of: &bigEndianValue) { data.append(contentsOf: $0) }
    }

    public mutating func writeInt64(_ value: Int64) {
        var bigEndianValue = value.bigEndian
        withUnsafeBytes(of: &bigEndianValue) { data.append(contentsOf: $0) }
    }

    public mutating func writeDouble(_ value: Double) {
        writeUInt64(value.bitPattern)
    }

    public mutating func writeData(_ blob: Data) {
        writeUInt32(UInt32(blob.count))
        data.append(blob)
    }

    public mutating func writeString(_ string: String) {
        let utf8Data = Data(string.utf8)
        writeData(utf8Data)
    }

    public mutating func writeArray<Element>(_ elements: [Element], writer: (inout BinaryEncoder, Element) -> Void) {
        writeUInt32(UInt32(elements.count))
        for element in elements {
            writer(&self, element)
        }
    }
}

public struct BinaryDecoder {
    private let bytes: [UInt8]
    private var offset: Int = 0

    public init(data: Data) {
        self.bytes = Array(data)
        self.offset = 0
    }

    public var remainingByteCount: Int {
        bytes.count - offset
    }

    public func ensureFullyConsumed() throws {
        if remainingByteCount != 0 {
            throw BinaryCodecError.trailingBytes(remainingByteCount)
        }
    }

    private mutating func ensureAvailable(_ count: Int) throws {
        guard count >= 0 else {
            throw BinaryCodecError.negativeOrInvalidLength(count)
        }
        guard remainingByteCount >= count else {
            throw BinaryCodecError.truncatedData(needed: count, remaining: remainingByteCount)
        }
    }

    public mutating func readUInt8() throws -> UInt8 {
        try ensureAvailable(1)
        let value = bytes[offset]
        offset += 1
        return value
    }

    public mutating func readBool() throws -> Bool {
        let raw = try readUInt8()
        return raw != 0
    }

    public mutating func readUInt16() throws -> UInt16 {
        try ensureAvailable(2)
        let b0 = UInt16(bytes[offset]) << 8
        let b1 = UInt16(bytes[offset + 1])
        offset += 2
        return b0 | b1
    }

    public mutating func readUInt32() throws -> UInt32 {
        try ensureAvailable(4)
        let b0 = UInt32(bytes[offset]) << 24
        let b1 = UInt32(bytes[offset + 1]) << 16
        let b2 = UInt32(bytes[offset + 2]) << 8
        let b3 = UInt32(bytes[offset + 3])
        offset += 4
        return b0 | b1 | b2 | b3
    }

    public mutating func readInt32() throws -> Int32 {
        let unsigned = try readUInt32()
        return Int32(bitPattern: unsigned)
    }

    public mutating func readUInt64() throws -> UInt64 {
        let high = UInt64(try readUInt32()) << 32
        let low = UInt64(try readUInt32())
        return high | low
    }

    public mutating func readInt64() throws -> Int64 {
        let unsigned = try readUInt64()
        return Int64(bitPattern: unsigned)
    }

    public mutating func readDouble() throws -> Double {
        let bits = try readUInt64()
        return Double(bitPattern: bits)
    }

    public mutating func readData(maximumBytes: Int = 16 * 1024 * 1024) throws -> Data {
        let count = Int(try readUInt32())
        guard count >= 0 && count <= maximumBytes else {
            throw BinaryCodecError.payloadTooLarge(UInt32(clamping: count))
        }
        try ensureAvailable(count)
        let slice = Data(bytes[offset..<(offset + count)])
        offset += count
        return slice
    }

    public mutating func readString(maximumBytes: Int = 64 * 1024) throws -> String {
        let utf8Data = try readData(maximumBytes: maximumBytes)
        guard let text = String(data: utf8Data, encoding: .utf8) else {
            throw BinaryCodecError.invalidUTF8String
        }
        return text
    }

    public mutating func readArray<Element>(
        maximumCount: Int = 4096,
        reader: (inout BinaryDecoder) throws -> Element
    ) throws -> [Element] {
        let count = Int(try readUInt32())
        guard count >= 0 && count <= maximumCount else {
            throw BinaryCodecError.payloadTooLarge(UInt32(clamping: count))
        }
        var items: [Element] = []
        items.reserveCapacity(count)
        for _ in 0..<count {
            items.append(try reader(&self))
        }
        return items
    }
}
