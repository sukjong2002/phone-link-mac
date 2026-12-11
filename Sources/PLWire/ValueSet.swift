import Foundation

public struct ValueEntry: Sendable, Equatable {
    public let key: String
    public let value: LegacyValue
    public init(_ key: String, _ value: LegacyValue) { self.key = key; self.value = value }
}

public indirect enum LegacyValue: Sendable, Equatable {
    case int32(Int32), int64(Int64), double(Double), bool(Bool), string(String), set([ValueEntry]), bytes(Data)
    case int32s([Int32]), uint32s([UInt32]), int64s([Int64]), bools([Bool]), strings([String])

    fileprivate var variant: (Int, Int) {
        switch self {
        case .int32: (4, 5)
        case .int64: (6, 7)
        case .double: (9, 10)
        case .bool: (11, 12)
        case .string: (12, 13)
        case .set: (17, 18)
        case .bytes: (18, 21)
        case .int32s: (21, 24)
        case .uint32s: (22, 25)
        case .int64s: (23, 26)
        case .bools: (28, 31)
        case .strings: (29, 32)
        }
    }
}

public enum ValueSet {
    public static func encode(_ entries: [ValueEntry]) throws -> Data {
        try encode(entries, depth: 0)
    }

    private static func encode(_ entries: [ValueEntry], depth: Int) throws -> Data {
        guard depth < 32 else { throw WireError.limitExceeded }
        var seen = Set<String>()
        let fields = try entries.map { entry -> Proto.Field in
            guard seen.insert(entry.key).inserted else { throw WireError.malformed }
            let (kind, field) = entry.value.variant
            func integer(_ value: UInt64) -> [Proto.Field] {
                value == 0 ? [] : [.init(field, .integer(value))]
            }
            func bytes(_ value: Data) -> [Proto.Field] {
                value.isEmpty ? [] : [.init(field, .bytes(value))]
            }
            func packed(_ values: [UInt64]) -> [Proto.Field] {
                var data = Data()
                for value in values { data += Proto.varint(value) }
                return bytes(data)
            }
            let payload: [Proto.Field]
            switch entry.value {
            case let .int32(value): payload = integer(UInt64(bitPattern: Int64(value)))
            case let .int64(value): payload = integer(UInt64(bitPattern: value))
            case let .double(value): payload = value == 0 ? [] : [.init(field, .fixed64(value.bitPattern))]
            case let .bool(value): payload = integer(value ? 1 : 0)
            case let .string(value): payload = bytes(Data(value.utf8))
            case let .set(value): payload = [.init(field, .bytes(try encode(value, depth: depth + 1)))]
            case let .bytes(value): payload = bytes(value)
            case let .int32s(values): payload = packed(values.map { UInt64(bitPattern: Int64($0)) })
            case let .uint32s(values): payload = packed(values.map(UInt64.init))
            case let .int64s(values): payload = packed(values.map { UInt64(bitPattern: $0) })
            case let .bools(values): payload = packed(values.map { $0 ? 1 : 0 })
            case let .strings(values): payload = values.map { .init(field, .bytes(Data($0.utf8))) }
            }
            let inner = Proto.encode([.init(1, .integer(UInt64(kind)))] + payload)
            return .init(1, .bytes(Proto.encode([.init(1, .bytes(Data(entry.key.utf8))), .init(2, .bytes(inner))])))
        }
        return Proto.encode(fields)
    }

    public static func decode(_ data: Data) throws -> [ValueEntry] {
        try decode(data, depth: 0)
    }

    private static func decode(_ data: Data, depth: Int) throws -> [ValueEntry] {
        guard depth < 32 else { throw WireError.limitExceeded }
        var result: [ValueEntry] = []
        var positions: [String: Int] = [:]
        for field in try Proto.decode(data) where field.number == 1 {
            guard case let .bytes(pair) = field.value else { continue }
            let fields = try Proto.decode(pair)
            guard let keyBytes = fields.bytes(1), let valueBytes = fields.bytes(2),
                  let key = String(data: keyBytes, encoding: .utf8) else { throw WireError.malformed }
            let variant = try Proto.decode(valueBytes)
            func packed(_ number: Int) throws -> [UInt64] {
                var values: [UInt64] = []
                for field in variant where field.number == number {
                    switch field.value {
                    case let .integer(value): values.append(value)
                    case let .bytes(value):
                        var reader = ByteReader(value)
                        while reader.remaining > 0 { values.append(try reader.varint()) }
                    default: break
                    }
                }
                return values
            }
            func text(_ data: Data) throws -> String {
                guard let result = String(data: data, encoding: .utf8) else { throw WireError.malformed }
                return result
            }
            let value: LegacyValue
            switch variant.integer(1) {
            case 1: value = .int32(Int32(UInt8(truncatingIfNeeded: variant.integer(2) ?? 0)))
            case 2: value = .int32(Int32(Int16(truncatingIfNeeded: variant.integer(3) ?? 0)))
            case 3: value = .int32(Int32(UInt16(truncatingIfNeeded: variant.integer(4) ?? 0)))
            case 4: value = .int32(Int32(truncatingIfNeeded: variant.integer(5) ?? 0))
            case 6, 36, 37: value = .int64(Int64(bitPattern: variant.integer(7) ?? variant.integer(19) ?? variant.integer(20) ?? 0))
            case 7: value = .int64(Int64(bitPattern: variant.integer(8) ?? 0))
            case 9:
                if case let .fixed64(bits) = variant.last(where: { $0.number == 10 })?.value {
                    value = .double(Double(bitPattern: bits))
                } else { value = .double(0) }
            case 11: value = .bool(variant.integer(12) != 0 && variant.integer(12) != nil)
            case 12: value = .string(try text(variant.bytes(13) ?? Data()))
            case 13: value = .string(try text(variant.bytes(14) ?? Data()))
            case 17: value = .set(try decode(variant.bytes(18) ?? Data(), depth: depth + 1))
            case 18: value = .bytes(variant.bytes(21) ?? Data())
            case 21: value = .int32s(try packed(24).map { Int32(truncatingIfNeeded: $0) })
            case 22: value = .uint32s(try packed(25).map { UInt32(truncatingIfNeeded: $0) })
            case 23: value = .int64s(try packed(26).map { Int64(bitPattern: $0) })
            case 24: value = .int64s(try packed(27).map { Int64(bitPattern: $0) })
            case 28: value = .bools(try packed(31).map { $0 != 0 })
            case 29:
                value = .strings(try variant.filter { $0.number == 32 }.compactMap {
                    if case let .bytes(value) = $0.value { return try text(value) }
                    return nil
                })
            case 35: value = .bytes(Data())
            default: throw WireError.unsupported
            }
            let entry = ValueEntry(key, value)
            if let index = positions[key] { result[index] = entry }
            else { positions[key] = result.count; result.append(entry) }
        }
        return result
    }
}
