// SPDX-License-Identifier: GPL-2.0-or-later
//
// The encodings SSH keys and the agent protocol use: the SSH wire format
// (RFC 4251), unsigned big-endian integers, and a little DER.
import Foundation

/// Reads the SSH wire format (RFC 4251): big-endian uint32, length-prefixed strings.
struct SSHReader {
    private let bytes: ArraySlice<UInt8>
    private var offset: Int

    /// Reads `bytes` in place, without a copy.
    init(_ bytes: ArraySlice<UInt8>) {
        self.bytes = bytes
        offset = bytes.startIndex
    }

    init(_ bytes: [UInt8]) { self.init(bytes[...]) }

    init(_ data: Data) { self.init(ArraySlice(data)) }

    /// The bytes not read yet.
    mutating func rest() -> ArraySlice<UInt8> {
        defer { offset = bytes.endIndex }
        return bytes[offset...]
    }

    mutating func byte() throws -> UInt8 { try self.bytes(1).first! }

    mutating func uint32() throws -> UInt32 {
        try bytes(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func bytes(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count >= 0, bytes.endIndex - offset >= count else { throw SSHKeyError.format }
        defer { offset += count }
        return bytes[offset..<offset + count]
    }

    mutating func string() throws -> ArraySlice<UInt8> { try bytes(Int(uint32())) }

    mutating func text() throws -> String { String(decoding: try string(), as: UTF8.self) }
}

/// Writes the SSH wire format.
struct SSHWriter {
    private(set) var data = Data()

    mutating func byte(_ value: UInt8) { data.append(value) }

    mutating func uint32(_ value: UInt32) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    mutating func string<C: Collection<UInt8>>(_ bytes: C) {
        uint32(UInt32(bytes.count))
        data.append(contentsOf: bytes)
    }

    mutating func string(_ text: String) { string(Array(text.utf8)) }

    /// An unsigned big-endian integer as an mpint.
    mutating func mpint<C: Collection<UInt8>>(_ unsigned: C) { string(BigEndian.positive(unsigned)) }
}

/// Unsigned big-endian integers.
enum BigEndian {
    /// Without leading zeros.
    static func trimmed<C: Collection<UInt8>>(_ value: C) -> [UInt8] { Array(value.drop { $0 == 0 }) }

    /// The minimal two's complement form of a non-negative number, as SSH
    /// mpints and DER integers use: a zero byte in front if the top bit is set.
    static func positive<C: Collection<UInt8>>(_ value: C) -> [UInt8] {
        let bytes = trimmed(value)
        return (bytes.first ?? 0) & 0x80 != 0 ? [0] + bytes : bytes
    }

    /// value − 1, for an odd value above 1 (an RSA prime): no borrow.
    static func minusOne(_ value: ArraySlice<UInt8>) -> [UInt8] {
        var result = Array(value)
        if let last = result.indices.last { result[last] &-= 1 }
        return result
    }

    /// a mod m, by binary long division. It doesn't branch on the bits of
    /// `a` (a private exponent) itself, though the compiler promises no
    /// constant time.
    static func remainder<C: Collection<UInt8>>(_ a: C, _ m: [UInt8]) -> [UInt8] {
        // r < m before each shift, so r < 2m after it: one byte more than m.
        var modulus = [0] + m
        var r = [UInt8](repeating: 0, count: modulus.count)
        var difference = r
        for byte in a {
            for bit in (0..<8).reversed() {
                var carry = byte >> UInt8(bit) & 1
                for i in r.indices.reversed() {
                    let v = r[i]
                    r[i] = v << 1 | carry
                    carry = v >> 7
                }
                var borrow = 0
                for i in r.indices.reversed() {
                    let v = Int(r[i]) - Int(modulus[i]) - borrow
                    difference[i] = UInt8(truncatingIfNeeded: v)
                    borrow = Int(UInt(bitPattern: v) >> (UInt.bitWidth - 1))
                }
                // No borrow: r ≥ m, so take the difference.
                let take = UInt8(truncatingIfNeeded: borrow &- 1)
                for i in r.indices { r[i] = difference[i] & take | r[i] & ~take }
            }
        }
        difference.wipe()
        modulus.wipe()
        return r
    }
}

/// Just enough DER for a PKCS #1 RSA private key. Built without
/// intermediate copies of the values, so that wiping the result wipes them.
enum DER {
    static func integer(_ unsigned: ArraySlice<UInt8>) -> [UInt8] {
        let digits = unsigned.drop { $0 == 0 }
        let pad = digits.first.map { $0 & 0x80 != 0 } ?? true // a zero is one zero byte
        let header: [UInt8] = [0x02] + length(digits.count + (pad ? 1 : 0)) + (pad ? [0] : [])
        var result = [UInt8]()
        result.reserveCapacity(header.count + digits.count)
        result.append(contentsOf: header)
        result.append(contentsOf: digits)
        return result
    }

    static func sequence(_ items: [[UInt8]]) -> [UInt8] {
        let header: [UInt8] = [0x30] + length(items.reduce(0) { $0 + $1.count })
        var result = [UInt8]()
        result.reserveCapacity(header.count + items.reduce(0) { $0 + $1.count })
        result.append(contentsOf: header)
        for item in items { result.append(contentsOf: item) }
        return result
    }

    private static func length(_ count: Int) -> [UInt8] {
        guard count >= 0x80 else { return [UInt8(count)] }
        let bytes = BigEndian.trimmed(withUnsafeBytes(of: UInt32(count).bigEndian) { Array($0) })
        return [0x80 | UInt8(bytes.count)] + bytes
    }
}

extension Array where Element: FixedWidthInteger {
    /// Overwrites the elements with zeros (best effort: copies made before stay).
    mutating func wipe() {
        withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) }
    }
}
