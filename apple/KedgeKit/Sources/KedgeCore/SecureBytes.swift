// SPDX-License-Identifier: GPL-2.0-or-later
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Bytes that are zeroed when released, for passwords, key files and other
/// secrets. Unlike `Data` or `[UInt8]` there are no copy-on-write copies we
/// can't reach. Turning the bytes into a `String` makes a copy that can't be
/// zeroed, so do that only for display, and as late as possible.
public final class SecureBytes: @unchecked Sendable {
    public let count: Int
    private let pointer: UnsafeMutableRawPointer

    public init(copying bytes: UnsafeRawBufferPointer) {
        count = bytes.count
        pointer = .allocate(byteCount: Swift.max(count, 1), alignment: 1)
        if let base = bytes.baseAddress, count > 0 {
            pointer.copyMemory(from: base, byteCount: count)
        }
    }

    public convenience init(_ string: String) {
        // The buffer is only valid inside the closure (short strings live
        // inline, so the pointer refers to a temporary), so copy in there.
        var s = string
        self.init(count: s.utf8.count) { dest in
            s.withUTF8 { src in dest.copyMemory(from: UnsafeRawBufferPointer(src)) }
        }
    }

    public convenience init<C: Collection>(bytes: C) where C.Element == UInt8 {
        // Copy straight into our buffer: no intermediate Array that would
        // outlive this call unwiped.
        self.init(count: bytes.count) { dest in
            // nil if the collection has no contiguous storage.
            let copied: Void? = bytes.withContiguousStorageIfAvailable { dest.copyMemory(from: UnsafeRawBufferPointer($0)) }
            if copied == nil {
                for (i, byte) in bytes.enumerated() { dest[i] = byte }
            }
        }
    }

    private init(count: Int, fill: (UnsafeMutableRawBufferPointer) -> Void) {
        self.count = count
        pointer = .allocate(byteCount: Swift.max(count, 1), alignment: 1)
        fill(UnsafeMutableRawBufferPointer(start: pointer, count: count))
    }

    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try body(UnsafeRawBufferPointer(start: pointer, count: count))
    }

    /// The bytes decoded as UTF-8. The result is a normal, non-zeroable String.
    public func utf8String() -> String {
        withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
    }

    deinit {
        // A wipe the optimizer can't remove as a dead store before deallocate.
        #if canImport(Darwin)
        _ = memset_s(pointer, count, 0, count)
        #else
        explicit_bzero(pointer, count)
        #endif
        pointer.deallocate()
    }
}
