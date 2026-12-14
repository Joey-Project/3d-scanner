import Foundation

public enum CBORError: Error, LocalizedError, Sendable {
    case unexpectedEOF
    case invalidAdditionalInfo(UInt8)
    case unsupportedIndefiniteLength
    case invalidUTF8
    case unsupportedKeyType
    case typeMismatch(expected: String, actual: String)
    case keyNotFound(String)
    case outOfRange(String)

    public var errorDescription: String? {
        switch self {
        case .unexpectedEOF: return "Unexpected end of CBOR data"
        case .invalidAdditionalInfo(let info): return "Invalid CBOR additional info: \(info)"
        case .unsupportedIndefiniteLength: return "Indefinite-length CBOR items are not supported"
        case .invalidUTF8: return "Invalid UTF-8 string in CBOR payload"
        case .unsupportedKeyType: return "CBOR map keys must be UTF-8 strings"
        case .typeMismatch(let e, let a): return "CBOR type mismatch: expected \(e), got \(a)"
        case .keyNotFound(let k): return "CBOR key not found: \(k)"
        case .outOfRange(let detail): return "CBOR value out of range: \(detail)"
        }
    }
}

public indirect enum CBORValue: Sendable, Equatable {
    case unsignedInt(UInt64)
    case negativeInt(Int64)
    case byteString(Data)
    case textString(String)
    case array([CBORValue])
    case map([(String, CBORValue)])
    case bool(Bool)
    case null
    case double(Double)

    public static func == (lhs: CBORValue, rhs: CBORValue) -> Bool {
        switch (lhs, rhs) {
        case (.unsignedInt(let a), .unsignedInt(let b)): return a == b
        case (.negativeInt(let a), .negativeInt(let b)): return a == b
        case (.byteString(let a), .byteString(let b)): return a == b
        case (.textString(let a), .textString(let b)): return a == b
        case (.array(let a), .array(let b)): return a == b
        case (.map(let a), .map(let b)):
            guard a.count == b.count else { return false }
            return zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        case (.bool(let a), .bool(let b)): return a == b
        case (.null, .null): return true
        case (.double(let a), .double(let b)): return a.bitPattern == b.bitPattern
        default: return false
        }
    }

    /// Converts CBOR into a human-readable JSON object for CLI debugging and inspection.
    public func toJSONObject() -> Any {
        switch self {
        case .unsignedInt(let v): return NSNumber(value: v)
        case .negativeInt(let v): return NSNumber(value: v)
        case .byteString(let d): return "base64:\(d.base64EncodedString())"
        case .textString(let s): return s
        case .array(let items): return items.map { $0.toJSONObject() }
        case .map(let pairs):
            var dict: [String: Any] = [:]
            for (k, v) in pairs {
                dict[k] = v.toJSONObject()
            }
            return dict
        case .bool(let b): return b
        case .null: return NSNull()
        case .double(let d):
            if d.isFinite {
                return NSNumber(value: d)
            }
            return d.isNaN ? "NaN" : (d > 0 ? "Infinity" : "-Infinity")
        }
    }

    public func toPrettyJSONString() throws -> String {
        let obj = toJSONObject()
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        guard let str = String(data: data, encoding: .utf8) else {
            throw CBORError.invalidUTF8
        }
        return str
    }
}

public enum CBORWire {
    public static func encode(_ value: CBORValue) -> Data {
        var out = Data()
        write(value, to: &out)
        return out
    }

    public static func decode(_ data: Data) throws -> CBORValue {
        var offset = 0
        let val = try read(from: data, offset: &offset)
        return val
    }

    private static func writeHeader(major: UInt8, argument: UInt64, to out: inout Data) {
        let prefix = major << 5
        if argument < 24 {
            out.append(prefix | UInt8(argument))
        } else if argument <= UInt8.max {
            out.append(prefix | 24)
            out.append(UInt8(argument))
        } else if argument <= UInt16.max {
            out.append(prefix | 25)
            var be = UInt16(argument).bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        } else if argument <= UInt32.max {
            out.append(prefix | 26)
            var be = UInt32(argument).bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        } else {
            out.append(prefix | 27)
            var be = argument.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
    }

    private static func write(_ value: CBORValue, to out: inout Data) {
        switch value {
        case .unsignedInt(let v):
            writeHeader(major: 0, argument: v, to: &out)
        case .negativeInt(let v):
            if v >= 0 {
                writeHeader(major: 0, argument: UInt64(v), to: &out)
            } else {
                // RFC 8949: major 1 encodes -1 - n
                let n = UInt64(bitPattern: -(v + 1))
                writeHeader(major: 1, argument: n, to: &out)
            }
        case .byteString(let d):
            writeHeader(major: 2, argument: UInt64(d.count), to: &out)
            out.append(d)
        case .textString(let s):
            let utf8 = Data(s.utf8)
            writeHeader(major: 3, argument: UInt64(utf8.count), to: &out)
            out.append(utf8)
        case .array(let items):
            writeHeader(major: 4, argument: UInt64(items.count), to: &out)
            for item in items {
                write(item, to: &out)
            }
        case .map(let pairs):
            // Deterministic RFC 8949 key order for reproducible manifest hashes.
            let sorted = pairs.sorted { a, b in
                let au = a.0.utf8.count
                let bu = b.0.utf8.count
                if au != bu { return au < bu }
                return a.0 < b.0
            }
            writeHeader(major: 5, argument: UInt64(sorted.count), to: &out)
            for (k, v) in sorted {
                write(.textString(k), to: &out)
                write(v, to: &out)
            }
        case .bool(let b):
            out.append(b ? 0xF5 : 0xF4)
        case .null:
            out.append(0xF6)
        case .double(let d):
            out.append(0xFB)
            var bits = d.bitPattern.bigEndian
            withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
        }
    }

    private static func readUInt(_ additional: UInt8, from data: Data, offset: inout Int) throws -> UInt64 {
        if additional < 24 {
            return UInt64(additional)
        }
        let width: Int
        switch additional {
        case 24: width = 1
        case 25: width = 2
        case 26: width = 4
        case 27: width = 8
        case 31: throw CBORError.unsupportedIndefiniteLength
        default: throw CBORError.invalidAdditionalInfo(additional)
        }
        guard offset + width <= data.count else { throw CBORError.unexpectedEOF }
        var result: UInt64 = 0
        for i in 0..<width {
            result = (result << 8) | UInt64(data[data.startIndex + offset + i])
        }
        offset += width
        return result
    }

    private static func read(from data: Data, offset: inout Int) throws -> CBORValue {
        guard offset < data.count else { throw CBORError.unexpectedEOF }
        let initial = data[data.startIndex + offset]
        offset += 1
        let major = initial >> 5
        let additional = initial & 0x1F

        switch major {
        case 0:
            let v = try readUInt(additional, from: data, offset: &offset)
            return .unsignedInt(v)
        case 1:
            let n = try readUInt(additional, from: data, offset: &offset)
            if n > UInt64(Int64.max) {
                throw CBORError.outOfRange("negative int overflow")
            }
            return .negativeInt(-1 - Int64(n))
        case 2:
            let rawCount = try readUInt(additional, from: data, offset: &offset)
            let remaining = data.count - offset
            guard let count = Int(exactly: rawCount), count <= remaining else {
                throw CBORError.unexpectedEOF
            }
            let slice = data.subdata(in: (data.startIndex + offset)..<(data.startIndex + offset + count))
            offset += count
            return .byteString(slice)
        case 3:
            let rawCount = try readUInt(additional, from: data, offset: &offset)
            let remaining = data.count - offset
            guard let count = Int(exactly: rawCount), count <= remaining else {
                throw CBORError.unexpectedEOF
            }
            let slice = data.subdata(in: (data.startIndex + offset)..<(data.startIndex + offset + count))
            offset += count
            guard let str = String(data: slice, encoding: .utf8) else {
                throw CBORError.invalidUTF8
            }
            return .textString(str)
        case 4:
            let rawCount = try readUInt(additional, from: data, offset: &offset)
            let remaining = data.count - offset
            // Each CBOR array item consumes at least 1 byte.
            guard let count = Int(exactly: rawCount), count <= remaining else {
                throw CBORError.unexpectedEOF
            }
            var arr: [CBORValue] = []
            arr.reserveCapacity(min(count, 1024))
            for _ in 0..<count {
                arr.append(try read(from: data, offset: &offset))
            }
            return .array(arr)
        case 5:
            let rawCount = try readUInt(additional, from: data, offset: &offset)
            let remaining = data.count - offset
            // Each CBOR map entry consumes at least 2 bytes (key + value).
            guard let count = Int(exactly: rawCount), count <= remaining / 2 else {
                throw CBORError.unexpectedEOF
            }
            var pairs: [(String, CBORValue)] = []
            pairs.reserveCapacity(min(count, 1024))
            for _ in 0..<count {
                let kVal = try read(from: data, offset: &offset)
                guard case .textString(let key) = kVal else {
                    throw CBORError.unsupportedKeyType
                }
                let vVal = try read(from: data, offset: &offset)
                pairs.append((key, vVal))
            }
            return .map(pairs)
        case 7:
            switch additional {
            case 20: return .bool(false)
            case 21: return .bool(true)
            case 22, 23: return .null
            case 25:
                let bits = UInt16(try readUInt(25, from: data, offset: &offset))
                return .double(Double(Float16(bitPattern: bits)))
            case 26:
                let bits = UInt32(try readUInt(26, from: data, offset: &offset))
                return .double(Double(Float(bitPattern: bits)))
            case 27:
                let bits = try readUInt(27, from: data, offset: &offset)
                return .double(Double(bitPattern: bits))
            default:
                throw CBORError.invalidAdditionalInfo(additional)
            }
        default:
            throw CBORError.invalidAdditionalInfo(additional)
        }
    }
}

public struct RoomTwinCBOREncoder: Sendable {
    public init() {}

    public func encode<T: Encodable>(_ value: T) throws -> Data {
        let storage = _CBOREncoderBox()
        try value.encode(to: storage)
        return CBORWire.encode(storage.materialize())
    }
}

public struct RoomTwinCBORDecoder: Sendable {
    public init() {}

    public func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let value = try CBORWire.decode(data)
        let decoder = _CBORDecoderBox(value: value, codingPath: [])
        return try T(from: decoder)
    }

    public func dumpPrettyJSON(from data: Data) throws -> String {
        let value = try CBORWire.decode(data)
        return try value.toPrettyJSONString()
    }
}

// MARK: - Codable Encoder internals

private final class _CBORKeyedStorage {
    var entries: [(String, _CBOREncoderBox)] = []
}

private final class _CBORUnkeyedStorage {
    var boxes: [_CBOREncoderBox] = []
}

private final class _CBOREncoderBox: Encoder {
    var codingPath: [CodingKey]
    var userInfo: [CodingUserInfoKey: Any] = [:]

    enum Storage {
        case empty
        case single(CBORValue)
        case keyed(_CBORKeyedStorage)
        case unkeyed(_CBORUnkeyedStorage)
    }

    var storage: Storage = .empty

    init(codingPath: [CodingKey] = []) {
        self.codingPath = codingPath
    }

    func materialize() -> CBORValue {
        switch storage {
        case .empty:
            return .null
        case .single(let v):
            return v
        case .keyed(let mapBox):
            return .map(mapBox.entries.map { ($0.0, $0.1.materialize()) })
        case .unkeyed(let arrBox):
            return .array(arrBox.boxes.map { $0.materialize() })
        }
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        if case .empty = storage {
            storage = .keyed(_CBORKeyedStorage())
        }
        return KeyedEncodingContainer(_CBORKeyedEncodingContainer<Key>(box: self, codingPath: codingPath))
    }

    func unkeyedContainer() -> UnkeyedEncodingContainer {
        if case .empty = storage {
            storage = .unkeyed(_CBORUnkeyedStorage())
        }
        return _CBORUnkeyedEncodingContainer(box: self, codingPath: codingPath)
    }

    func singleValueContainer() -> SingleValueEncodingContainer {
        _CBORSingleValueEncodingContainer(box: self, codingPath: codingPath)
    }

    func childForKey(_ key: String, codingKey: CodingKey) -> _CBOREncoderBox {
        let child = _CBOREncoderBox(codingPath: codingPath + [codingKey])
        if case .keyed(let mapBox) = storage {
            mapBox.entries.removeAll { $0.0 == key }
            mapBox.entries.append((key, child))
        } else {
            let mapBox = _CBORKeyedStorage()
            mapBox.entries.append((key, child))
            storage = .keyed(mapBox)
        }
        return child
    }

    func appendChild() -> _CBOREncoderBox {
        if case .unkeyed(let arrBox) = storage {
            let child = _CBOREncoderBox(codingPath: codingPath + [_IndexKey(intValue: arrBox.boxes.count)])
            arrBox.boxes.append(child)
            return child
        } else {
            let arrBox = _CBORUnkeyedStorage()
            let child = _CBOREncoderBox(codingPath: codingPath + [_IndexKey(intValue: 0)])
            arrBox.boxes.append(child)
            storage = .unkeyed(arrBox)
            return child
        }
    }
}

private struct _IndexKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init(intValue: Int) {
        self.intValue = intValue
        self.stringValue = "Index \(intValue)"
    }
    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = Int(stringValue)
    }
}

private struct _CBORKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let box: _CBOREncoderBox
    var codingPath: [CodingKey]

    private func set(_ value: CBORValue, forKey key: Key) {
        let child = box.childForKey(key.stringValue, codingKey: key)
        child.storage = .single(value)
    }

    mutating func encodeNil(forKey key: Key) throws { set(.null, forKey: key) }
    mutating func encode(_ value: Bool, forKey key: Key) throws { set(.bool(value), forKey: key) }
    mutating func encode(_ value: String, forKey key: Key) throws { set(.textString(value), forKey: key) }
    mutating func encode(_ value: Double, forKey key: Key) throws { set(.double(value), forKey: key) }
    mutating func encode(_ value: Float, forKey key: Key) throws { set(.double(Double(value)), forKey: key) }
    mutating func encode(_ value: Int, forKey key: Key) throws {
        set(value >= 0 ? .unsignedInt(UInt64(value)) : .negativeInt(Int64(value)), forKey: key)
    }
    mutating func encode(_ value: Int8, forKey key: Key) throws { try encode(Int(value), forKey: key) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { try encode(Int(value), forKey: key) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { try encode(Int(value), forKey: key) }
    mutating func encode(_ value: Int64, forKey key: Key) throws {
        set(value >= 0 ? .unsignedInt(UInt64(value)) : .negativeInt(value), forKey: key)
    }
    mutating func encode(_ value: UInt, forKey key: Key) throws { set(.unsignedInt(UInt64(value)), forKey: key) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { set(.unsignedInt(UInt64(value)), forKey: key) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { set(.unsignedInt(UInt64(value)), forKey: key) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { set(.unsignedInt(UInt64(value)), forKey: key) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { set(.unsignedInt(value), forKey: key) }

    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        if let data = value as? Data {
            set(.byteString(data), forKey: key)
            return
        }
        let child = box.childForKey(key.stringValue, codingKey: key)
        try value.encode(to: child)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<
        NestedKey
    > {
        box.childForKey(key.stringValue, codingKey: key).container(keyedBy: keyType)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> UnkeyedEncodingContainer {
        box.childForKey(key.stringValue, codingKey: key).unkeyedContainer()
    }

    mutating func superEncoder() -> Encoder {
        box.childForKey("super", codingKey: _IndexKey(stringValue: "super")!)
    }

    mutating func superEncoder(forKey key: Key) -> Encoder {
        box.childForKey(key.stringValue, codingKey: key)
    }
}

private struct _CBORUnkeyedEncodingContainer: UnkeyedEncodingContainer {
    let box: _CBOREncoderBox
    var codingPath: [CodingKey]

    var count: Int {
        if case .unkeyed(let arrBox) = box.storage { return arrBox.boxes.count }
        return 0
    }

    private func append(_ value: CBORValue) {
        let child = box.appendChild()
        child.storage = .single(value)
    }

    mutating func encodeNil() throws { append(.null) }
    mutating func encode(_ value: Bool) throws { append(.bool(value)) }
    mutating func encode(_ value: String) throws { append(.textString(value)) }
    mutating func encode(_ value: Double) throws { append(.double(value)) }
    mutating func encode(_ value: Float) throws { append(.double(Double(value))) }
    mutating func encode(_ value: Int) throws { append(value >= 0 ? .unsignedInt(UInt64(value)) : .negativeInt(Int64(value))) }
    mutating func encode(_ value: Int8) throws { try encode(Int(value)) }
    mutating func encode(_ value: Int16) throws { try encode(Int(value)) }
    mutating func encode(_ value: Int32) throws { try encode(Int(value)) }
    mutating func encode(_ value: Int64) throws { append(value >= 0 ? .unsignedInt(UInt64(value)) : .negativeInt(value)) }
    mutating func encode(_ value: UInt) throws { append(.unsignedInt(UInt64(value))) }
    mutating func encode(_ value: UInt8) throws { append(.unsignedInt(UInt64(value))) }
    mutating func encode(_ value: UInt16) throws { append(.unsignedInt(UInt64(value))) }
    mutating func encode(_ value: UInt32) throws { append(.unsignedInt(UInt64(value))) }
    mutating func encode(_ value: UInt64) throws { append(.unsignedInt(value)) }

    mutating func encode<T: Encodable>(_ value: T) throws {
        if let data = value as? Data {
            append(.byteString(data))
            return
        }
        let child = box.appendChild()
        try value.encode(to: child)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        box.appendChild().container(keyedBy: keyType)
    }

    mutating func nestedUnkeyedContainer() -> UnkeyedEncodingContainer {
        box.appendChild().unkeyedContainer()
    }

    mutating func superEncoder() -> Encoder {
        box.appendChild()
    }
}

private struct _CBORSingleValueEncodingContainer: SingleValueEncodingContainer {
    let box: _CBOREncoderBox
    var codingPath: [CodingKey]

    mutating func encodeNil() throws { box.storage = .single(.null) }
    mutating func encode(_ value: Bool) throws { box.storage = .single(.bool(value)) }
    mutating func encode(_ value: String) throws { box.storage = .single(.textString(value)) }
    mutating func encode(_ value: Double) throws { box.storage = .single(.double(value)) }
    mutating func encode(_ value: Float) throws { box.storage = .single(.double(Double(value))) }
    mutating func encode(_ value: Int) throws {
        box.storage = .single(value >= 0 ? .unsignedInt(UInt64(value)) : .negativeInt(Int64(value)))
    }
    mutating func encode(_ value: Int8) throws { try encode(Int(value)) }
    mutating func encode(_ value: Int16) throws { try encode(Int(value)) }
    mutating func encode(_ value: Int32) throws { try encode(Int(value)) }
    mutating func encode(_ value: Int64) throws { box.storage = .single(value >= 0 ? .unsignedInt(UInt64(value)) : .negativeInt(value)) }
    mutating func encode(_ value: UInt) throws { box.storage = .single(.unsignedInt(UInt64(value))) }
    mutating func encode(_ value: UInt8) throws { box.storage = .single(.unsignedInt(UInt64(value))) }
    mutating func encode(_ value: UInt16) throws { box.storage = .single(.unsignedInt(UInt64(value))) }
    mutating func encode(_ value: UInt32) throws { box.storage = .single(.unsignedInt(UInt64(value))) }
    mutating func encode(_ value: UInt64) throws { box.storage = .single(.unsignedInt(value)) }

    mutating func encode<T: Encodable>(_ value: T) throws {
        if let data = value as? Data {
            box.storage = .single(.byteString(data))
            return
        }
        try value.encode(to: box)
    }
}

// MARK: - Codable Decoder internals

private final class _CBORDecoderBox: Decoder {
    let value: CBORValue
    var codingPath: [CodingKey]
    var userInfo: [CodingUserInfoKey: Any] = [:]

    init(value: CBORValue, codingPath: [CodingKey]) {
        self.value = value
        self.codingPath = codingPath
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        guard case .map(let pairs) = value else {
            throw CBORError.typeMismatch(expected: "map", actual: "\(value)")
        }
        var dict: [String: CBORValue] = [:]
        for (k, v) in pairs { dict[k] = v }
        return KeyedDecodingContainer(_CBORKeyedDecodingContainer<Key>(dict: dict, codingPath: codingPath))
    }

    func unkeyedContainer() throws -> UnkeyedDecodingContainer {
        guard case .array(let items) = value else {
            throw CBORError.typeMismatch(expected: "array", actual: "\(value)")
        }
        return _CBORUnkeyedDecodingContainer(items: items, codingPath: codingPath)
    }

    func singleValueContainer() throws -> SingleValueDecodingContainer {
        _CBORSingleValueDecodingContainer(value: value, codingPath: codingPath)
    }
}

private func _extractInt64(_ value: CBORValue) throws -> Int64 {
    switch value {
    case .unsignedInt(let u):
        guard u <= UInt64(Int64.max) else { throw CBORError.outOfRange("UInt64 > Int64.max") }
        return Int64(u)
    case .negativeInt(let n):
        return n
    default:
        throw CBORError.typeMismatch(expected: "int", actual: "\(value)")
    }
}

private func _extractUInt64(_ value: CBORValue) throws -> UInt64 {
    switch value {
    case .unsignedInt(let u):
        return u
    case .negativeInt(let n):
        guard n >= 0 else { throw CBORError.outOfRange("negative for UInt") }
        return UInt64(n)
    default:
        throw CBORError.typeMismatch(expected: "uint", actual: "\(value)")
    }
}

private func _extractSigned<T: FixedWidthInteger & SignedInteger>(_ value: CBORValue, as type: T.Type) throws -> T {
    let raw = try _extractInt64(value)
    guard let narrowed = T(exactly: raw) else {
        throw CBORError.outOfRange("\(raw) out of range for \(type)")
    }
    return narrowed
}

private func _extractUnsigned<T: FixedWidthInteger & UnsignedInteger>(_ value: CBORValue, as type: T.Type) throws -> T {
    let raw = try _extractUInt64(value)
    guard let narrowed = T(exactly: raw) else {
        throw CBORError.outOfRange("\(raw) out of range for \(type)")
    }
    return narrowed
}

private func _extractDouble(_ value: CBORValue) throws -> Double {
    switch value {
    case .double(let d): return d
    case .unsignedInt(let u): return Double(u)
    case .negativeInt(let n): return Double(n)
    default: throw CBORError.typeMismatch(expected: "double", actual: "\(value)")
    }
}

private struct _CBORKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let dict: [String: CBORValue]
    var codingPath: [CodingKey]

    var allKeys: [Key] {
        dict.keys.compactMap { Key(stringValue: $0) }
    }

    func contains(_ key: Key) -> Bool {
        dict[key.stringValue] != nil
    }

    private func require(_ key: Key) throws -> CBORValue {
        guard let v = dict[key.stringValue] else {
            throw CBORError.keyNotFound(key.stringValue)
        }
        return v
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        guard let v = dict[key.stringValue] else { return true }
        if case .null = v { return true }
        return false
    }

    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool {
        let v = try require(key)
        guard case .bool(let b) = v else { throw CBORError.typeMismatch(expected: "bool", actual: "\(v)") }
        return b
    }

    func decode(_ type: String.Type, forKey key: Key) throws -> String {
        let v = try require(key)
        guard case .textString(let s) = v else { throw CBORError.typeMismatch(expected: "string", actual: "\(v)") }
        return s
    }

    func decode(_ type: Double.Type, forKey key: Key) throws -> Double { try _extractDouble(try require(key)) }
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float { Float(try _extractDouble(try require(key))) }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try _extractSigned(try require(key), as: Int.self) }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try _extractSigned(try require(key), as: Int8.self) }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try _extractSigned(try require(key), as: Int16.self) }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try _extractSigned(try require(key), as: Int32.self) }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try _extractInt64(try require(key)) }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try _extractUnsigned(try require(key), as: UInt.self) }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try _extractUnsigned(try require(key), as: UInt8.self) }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try _extractUnsigned(try require(key), as: UInt16.self) }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try _extractUnsigned(try require(key), as: UInt32.self) }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try _extractUInt64(try require(key)) }

    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
        let v = try require(key)
        if type == Data.self, case .byteString(let d) = v, let typed = d as? T {
            return typed
        }
        return try T(from: _CBORDecoderBox(value: v, codingPath: codingPath + [key]))
    }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
        try _CBORDecoderBox(value: try require(key), codingPath: codingPath + [key]).container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> UnkeyedDecodingContainer {
        try _CBORDecoderBox(value: try require(key), codingPath: codingPath + [key]).unkeyedContainer()
    }

    func superDecoder() throws -> Decoder {
        _CBORDecoderBox(value: dict["super"] ?? .null, codingPath: codingPath)
    }

    func superDecoder(forKey key: Key) throws -> Decoder {
        _CBORDecoderBox(value: try require(key), codingPath: codingPath + [key])
    }
}

private struct _CBORUnkeyedDecodingContainer: UnkeyedDecodingContainer {
    let items: [CBORValue]
    var codingPath: [CodingKey]
    var currentIndex: Int = 0

    var count: Int? { items.count }
    var isAtEnd: Bool { currentIndex >= items.count }

    private mutating func next() throws -> CBORValue {
        guard !isAtEnd else { throw CBORError.unexpectedEOF }
        let v = items[currentIndex]
        currentIndex += 1
        return v
    }

    mutating func decodeNil() throws -> Bool {
        guard !isAtEnd else { return true }
        if case .null = items[currentIndex] {
            currentIndex += 1
            return true
        }
        return false
    }

    mutating func decode(_ type: Bool.Type) throws -> Bool {
        let v = try next()
        guard case .bool(let b) = v else { throw CBORError.typeMismatch(expected: "bool", actual: "\(v)") }
        return b
    }

    mutating func decode(_ type: String.Type) throws -> String {
        let v = try next()
        guard case .textString(let s) = v else { throw CBORError.typeMismatch(expected: "string", actual: "\(v)") }
        return s
    }

    mutating func decode(_ type: Double.Type) throws -> Double { try _extractDouble(try next()) }
    mutating func decode(_ type: Float.Type) throws -> Float { Float(try _extractDouble(try next())) }
    mutating func decode(_ type: Int.Type) throws -> Int { try _extractSigned(try next(), as: Int.self) }
    mutating func decode(_ type: Int8.Type) throws -> Int8 { try _extractSigned(try next(), as: Int8.self) }
    mutating func decode(_ type: Int16.Type) throws -> Int16 { try _extractSigned(try next(), as: Int16.self) }
    mutating func decode(_ type: Int32.Type) throws -> Int32 { try _extractSigned(try next(), as: Int32.self) }
    mutating func decode(_ type: Int64.Type) throws -> Int64 { try _extractInt64(try next()) }
    mutating func decode(_ type: UInt.Type) throws -> UInt { try _extractUnsigned(try next(), as: UInt.self) }
    mutating func decode(_ type: UInt8.Type) throws -> UInt8 { try _extractUnsigned(try next(), as: UInt8.self) }
    mutating func decode(_ type: UInt16.Type) throws -> UInt16 { try _extractUnsigned(try next(), as: UInt16.self) }
    mutating func decode(_ type: UInt32.Type) throws -> UInt32 { try _extractUnsigned(try next(), as: UInt32.self) }
    mutating func decode(_ type: UInt64.Type) throws -> UInt64 { try _extractUInt64(try next()) }

    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let idx = currentIndex
        let v = try next()
        if type == Data.self, case .byteString(let d) = v, let typed = d as? T {
            return typed
        }
        return try T(from: _CBORDecoderBox(value: v, codingPath: codingPath + [_IndexKey(intValue: idx)]))
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type) throws -> KeyedDecodingContainer<NestedKey> {
        let idx = currentIndex
        return try _CBORDecoderBox(value: try next(), codingPath: codingPath + [_IndexKey(intValue: idx)]).container(keyedBy: type)
    }

    mutating func nestedUnkeyedContainer() throws -> UnkeyedDecodingContainer {
        let idx = currentIndex
        return try _CBORDecoderBox(value: try next(), codingPath: codingPath + [_IndexKey(intValue: idx)]).unkeyedContainer()
    }

    mutating func superDecoder() throws -> Decoder {
        let idx = currentIndex
        return _CBORDecoderBox(value: try next(), codingPath: codingPath + [_IndexKey(intValue: idx)])
    }
}

private struct _CBORSingleValueDecodingContainer: SingleValueDecodingContainer {
    let value: CBORValue
    var codingPath: [CodingKey]

    func decodeNil() -> Bool {
        if case .null = value { return true }
        return false
    }

    func decode(_ type: Bool.Type) throws -> Bool {
        guard case .bool(let b) = value else { throw CBORError.typeMismatch(expected: "bool", actual: "\(value)") }
        return b
    }

    func decode(_ type: String.Type) throws -> String {
        guard case .textString(let s) = value else { throw CBORError.typeMismatch(expected: "string", actual: "\(value)") }
        return s
    }

    func decode(_ type: Double.Type) throws -> Double { try _extractDouble(value) }
    func decode(_ type: Float.Type) throws -> Float { Float(try _extractDouble(value)) }
    func decode(_ type: Int.Type) throws -> Int { try _extractSigned(value, as: Int.self) }
    func decode(_ type: Int8.Type) throws -> Int8 { try _extractSigned(value, as: Int8.self) }
    func decode(_ type: Int16.Type) throws -> Int16 { try _extractSigned(value, as: Int16.self) }
    func decode(_ type: Int32.Type) throws -> Int32 { try _extractSigned(value, as: Int32.self) }
    func decode(_ type: Int64.Type) throws -> Int64 { try _extractInt64(value) }
    func decode(_ type: UInt.Type) throws -> UInt { try _extractUnsigned(value, as: UInt.self) }
    func decode(_ type: UInt8.Type) throws -> UInt8 { try _extractUnsigned(value, as: UInt8.self) }
    func decode(_ type: UInt16.Type) throws -> UInt16 { try _extractUnsigned(value, as: UInt16.self) }
    func decode(_ type: UInt32.Type) throws -> UInt32 { try _extractUnsigned(value, as: UInt32.self) }
    func decode(_ type: UInt64.Type) throws -> UInt64 { try _extractUInt64(value) }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        if type == Data.self, case .byteString(let d) = value, let typed = d as? T {
            return typed
        }
        return try T(from: _CBORDecoderBox(value: value, codingPath: codingPath))
    }
}
