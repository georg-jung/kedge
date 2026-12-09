// SPDX-License-Identifier: GPL-2.0-or-later
//
// The JSON keys a Codable type writes, whatever its values: a minimal Encoder
// that records every key its top-level keyed container is asked for, also for
// nil optionals (synthesized Encodable calls encodeIfPresent for each). Unlike
// Mirror, it sees renames through CodingKeys.
import Foundation

/// The keys `value` encodes at its top level, set members or not.
func jsonKeys<T: Encodable>(of value: T) throws -> Set<String> {
    let recorder = KeyRecorder()
    try value.encode(to: recorder)
    return recorder.keys.value
}

private final class Keys {
    var value: Set<String> = []
}

private struct KeyRecorder: Encoder {
    let keys = Keys()
    var codingPath: [any CodingKey] { [] }
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        KeyedEncodingContainer(Container(keys: keys))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        preconditionFailure("jsonKeys(of:) is for types that encode as a JSON object")
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        preconditionFailure("jsonKeys(of:) is for types that encode as a JSON object")
    }

    /// Records keys; values aren't encoded (only the top level counts).
    private struct Container<Key: CodingKey>: KeyedEncodingContainerProtocol {
        let keys: Keys
        var codingPath: [any CodingKey] { [] }

        private func record(_ key: Key) { keys.value.insert(key.stringValue) }

        mutating func encodeNil(forKey key: Key) throws { record(key) }
        mutating func encode(_ value: Bool, forKey key: Key) throws { record(key) }
        mutating func encode(_ value: String, forKey key: Key) throws { record(key) }
        mutating func encode(_ value: Double, forKey key: Key) throws { record(key) }
        mutating func encode(_ value: Float, forKey key: Key) throws { record(key) }
        mutating func encode(_ value: Int, forKey key: Key) throws { record(key) }
        mutating func encode(_ value: Int8, forKey key: Key) throws { record(key) }
        mutating func encode(_ value: Int16, forKey key: Key) throws { record(key) }
        mutating func encode(_ value: Int32, forKey key: Key) throws { record(key) }
        mutating func encode(_ value: Int64, forKey key: Key) throws { record(key) }
        mutating func encode(_ value: UInt, forKey key: Key) throws { record(key) }
        mutating func encode(_ value: UInt8, forKey key: Key) throws { record(key) }
        mutating func encode(_ value: UInt16, forKey key: Key) throws { record(key) }
        mutating func encode(_ value: UInt32, forKey key: Key) throws { record(key) }
        mutating func encode(_ value: UInt64, forKey key: Key) throws { record(key) }
        mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws { record(key) }

        mutating func encodeIfPresent(_ value: Bool?, forKey key: Key) throws { record(key) }
        mutating func encodeIfPresent(_ value: String?, forKey key: Key) throws { record(key) }
        mutating func encodeIfPresent(_ value: Double?, forKey key: Key) throws { record(key) }
        mutating func encodeIfPresent(_ value: Float?, forKey key: Key) throws { record(key) }
        mutating func encodeIfPresent(_ value: Int?, forKey key: Key) throws { record(key) }
        mutating func encodeIfPresent(_ value: Int8?, forKey key: Key) throws { record(key) }
        mutating func encodeIfPresent(_ value: Int16?, forKey key: Key) throws { record(key) }
        mutating func encodeIfPresent(_ value: Int32?, forKey key: Key) throws { record(key) }
        mutating func encodeIfPresent(_ value: Int64?, forKey key: Key) throws { record(key) }
        mutating func encodeIfPresent(_ value: UInt?, forKey key: Key) throws { record(key) }
        mutating func encodeIfPresent(_ value: UInt8?, forKey key: Key) throws { record(key) }
        mutating func encodeIfPresent(_ value: UInt16?, forKey key: Key) throws { record(key) }
        mutating func encodeIfPresent(_ value: UInt32?, forKey key: Key) throws { record(key) }
        mutating func encodeIfPresent(_ value: UInt64?, forKey key: Key) throws { record(key) }
        mutating func encodeIfPresent<T: Encodable>(_ value: T?, forKey key: Key) throws { record(key) }

        mutating func nestedContainer<NestedKey: CodingKey>(
            keyedBy keyType: NestedKey.Type, forKey key: Key
        ) -> KeyedEncodingContainer<NestedKey> {
            record(key)
            return KeyedEncodingContainer(Container<NestedKey>(keys: Keys()))
        }

        mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
            preconditionFailure("jsonKeys(of:) doesn't follow nested arrays")
        }

        mutating func superEncoder() -> any Encoder { preconditionFailure("jsonKeys(of:) doesn't follow superEncoder") }
        mutating func superEncoder(forKey key: Key) -> any Encoder { preconditionFailure("jsonKeys(of:) doesn't follow superEncoder") }
    }
}
