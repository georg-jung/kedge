// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Random passwords from the system's cryptographic random number generator,
/// chosen uniformly from the selected characters. Everything is ASCII, so
/// there's nothing for Unicode normalization or URL encoding to trip over.
public struct PasswordGenerator: Codable, Sendable, Equatable {
    /// On the same keys (Shift+1, Shift+4) on US, UK and German layouts, and
    /// left alone by URL and form encoding. Sites that want a special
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

    /// Saved settings: missing fields keep their defaults, and the length is
    /// kept in range.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PasswordGenerator()
        length = min(max(try c.decodeIfPresent(Int.self, forKey: .length) ?? d.length, Self.lengths.lowerBound),
                     Self.lengths.upperBound)
        upper = try c.decodeIfPresent(Bool.self, forKey: .upper) ?? d.upper
        lower = try c.decodeIfPresent(Bool.self, forKey: .lower) ?? d.lower
        digits = try c.decodeIfPresent(Bool.self, forKey: .digits) ?? d.digits
        special = try c.decodeIfPresent(Bool.self, forKey: .special) ?? d.special
        specialCharacters = try c.decodeIfPresent(String.self, forKey: .specialCharacters) ?? d.specialCharacters
        easyToType = try c.decodeIfPresent(Bool.self, forKey: .easyToType) ?? d.easyToType
        oneOfEach = try c.decodeIfPresent(Bool.self, forKey: .oneOfEach) ?? d.oneOfEach
    }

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

    /// Bits of a password drawn uniformly from all selected characters; a
    /// little less with `oneOfEach`, which rules some of them out.
    public var entropyBits: Double {
        let pool = characterSets.reduce(0) { $0 + $1.count }
        return pool == 0 ? 0 : Double(length) * log2(Double(pool))
    }

    /// nil if no kind is selected, a selected kind has no characters left,
    /// or the password is too short to hold one of each kind.
    public func generate() -> String? {
        let sets = characterSets
        let pool = sets.flatMap { $0 }
        guard length >= 1, !sets.isEmpty, !sets.contains(where: \.isEmpty),
              !oneOfEach || length >= sets.count else { return nil }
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
