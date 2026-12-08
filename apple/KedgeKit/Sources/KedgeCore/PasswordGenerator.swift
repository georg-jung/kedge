// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Random passwords from the system's cryptographic random number generator,
/// chosen uniformly from the selected characters. Everything is ASCII, so
/// there's nothing for Unicode normalization to trip over.
public struct PasswordGenerator: Codable, Sendable, Equatable {
    /// On the same keys (Shift+1, Shift+4) on US, UK and German layouts.
    /// Unlike + % & = #, they mean nothing in a URL or form, so they survive
    /// even sloppy encoding. Sites that want a special
    /// character count these; some don't count "-", "_" or ".".
    public static let defaultSpecialCharacters = "!$"
    /// Look-alikes (O0, Il1|) and the letters QWERTY and QWERTZ swap (y, z).
    public static let hardToType: Set<Character> = ["O", "0", "I", "l", "1", "|", "y", "Y", "z", "Z"]

    public static let lengths = 4...64

    public var length = 20
    public var upper = true
    public var lower = true
    public var digits = true
    public var special = true
    public var specialCharacters = PasswordGenerator.defaultSpecialCharacters
    public var easyToType = true
    /// At least one character of each selected kind, as sites often require.
    public var oneOfEach = true

    public init() {}

    /// The selected kinds of characters, after exclusions. A kind can be
    /// empty, e.g. special characters that are all excluded.
    public var characterSets: [[Character]] {
        var sets: [[Character]] = []
        if upper { sets.append(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")) }
        if lower { sets.append(Array("abcdefghijklmnopqrstuvwxyz")) }
        if digits { sets.append(Array("0123456789")) }
        if special {
            // Printable ASCII only, each once.
            var seen = Set<Character>()
            sets.append(specialCharacters.filter {
                $0.isASCII && ($0.isPunctuation || $0.isSymbol) && seen.insert($0).inserted
            })
        }
        return sets
            .map { easyToType ? $0.filter { !Self.hardToType.contains($0) } : $0 }
    }

    /// The character sets, or nil if they can't make a password: the length
    /// is out of range (e.g. from garbled settings), no kind is selected, or a
    /// selected kind has no characters left.
    private var usableSets: [[Character]]? {
        let sets = characterSets
        guard Self.lengths.contains(length), !sets.isEmpty, !sets.contains(where: \.isEmpty),
              !oneOfEach || length >= sets.count else { return nil }
        return sets
    }

    /// Bits of a password drawn uniformly from all selected characters (a
    /// little less with `oneOfEach`, which rules some of them out); 0 if
    /// there's no password.
    public var entropyBits: Double {
        guard let sets = usableSets else { return 0 }
        return Double(length) * log2(Double(sets.reduce(0) { $0 + $1.count }))
    }

    /// nil if the settings can't make a password, see `usableSets`.
    public func generate() -> String? {
        guard let sets = usableSets else { return nil }
        let pool = sets.flatMap { $0 }
        var random = SystemRandomNumberGenerator()
        // Draw again until every kind is there: all passwords that qualify
        // stay equally likely.
        while true {
            let password = (0..<length).map { _ in pool.randomElement(using: &random)! }
            if !oneOfEach || sets.allSatisfy({ set in password.contains(where: set.contains) }) {
                return String(password)
            }
        }
    }
}
