import CoreFoundation
import Foundation

// MARK: - Type-Erased Encoding/Decoding Utilities

/// Type-erased encoder for Any values
/// Used when interfacing with APIs that require unstructured JSON
@available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
struct AnyEncodable: Encodable {
    let value: Any
    private let stringifyUnsupportedValues: Bool

    init(_ value: Any) {
        self.init(value, stringifyUnsupportedValues: false)
    }

    init(_ value: Any, stringifyUnsupportedValues: Bool) {
        self.value = value
        self.stringifyUnsupportedValues = stringifyUnsupportedValues
    }

    /// Recursively encode arbitrary JSON-compatible values while preserving type fidelity.
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()

        // NSNumber conditionally casts numeric zero/one to Bool; inspect its original type first.
        if type(of: self.value) is NSNumber.Type, let number = self.value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                try container.encode(number.boolValue)
            } else if let decimal = number as? NSDecimalNumber {
                try container.encode(decimal.decimalValue)
            } else if String(cString: number.objCType) == "f" {
                try container.encode(number.floatValue)
            } else if String(cString: number.objCType) == "d" {
                try container.encode(number.doubleValue)
            } else if let integer = number as? Int64 {
                try container.encode(integer)
            } else if let integer = number as? UInt64 {
                try container.encode(integer)
            } else {
                try container.encode(number.doubleValue)
            }
            return
        }

        switch self.value {
        case let bool as Bool:
            try container.encode(bool)
        case let int as Int:
            try container.encode(int)
        case let int8 as Int8:
            try container.encode(int8)
        case let int16 as Int16:
            try container.encode(int16)
        case let int32 as Int32:
            try container.encode(int32)
        case let int64 as Int64:
            try container.encode(int64)
        case let uint as UInt:
            try container.encode(uint)
        case let uint8 as UInt8:
            try container.encode(uint8)
        case let uint16 as UInt16:
            try container.encode(uint16)
        case let uint32 as UInt32:
            try container.encode(uint32)
        case let uint64 as UInt64:
            try container.encode(uint64)
        case let float as Float:
            try container.encode(float)
        case let double as Double:
            try container.encode(double)
        case let string as String:
            try container.encode(string)
        case let array as [Any]:
            try container.encode(array.map {
                AnyEncodable($0, stringifyUnsupportedValues: self.stringifyUnsupportedValues)
            })
        case let dict as [String: Any]:
            try container.encode(dict.mapValues {
                AnyEncodable($0, stringifyUnsupportedValues: self.stringifyUnsupportedValues)
            })
        case is NSNull:
            try container.encodeNil()
        case let encodable as Encodable where !self.stringifyUnsupportedValues:
            try encodable.encode(to: encoder)
        default:
            if self.stringifyUnsupportedValues {
                try container.encode(String(describing: self.value))
                return
            }
            throw EncodingError.invalidValue(
                self.value,
                .init(
                    codingPath: encoder.codingPath,
                    debugDescription: "Cannot encode value of type \(type(of: self.value))",
                ),
            )
        }
    }
}
