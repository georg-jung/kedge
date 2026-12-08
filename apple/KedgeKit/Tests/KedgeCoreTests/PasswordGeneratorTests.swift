// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Testing
import KedgeCore

@Suite struct PasswordGeneratorTests {
    @Test func defaultsAreLongEasyToTypeAndHaveEveryKind() throws {
        let generator = PasswordGenerator()
        for _ in 0..<200 {
            let password = try #require(generator.generate())
            #expect(password.count == 20)
            #expect(password.contains(where: \.isUppercase) && password.contains(where: \.isLowercase))
            #expect(password.contains(where: \.isNumber) && password.contains(where: "!$".contains))
            #expect(!password.contains(where: PasswordGenerator.hardToType.contains))
        }
        #expect(generator.characterSets.map(\.count) == [22, 23, 8, 2])
        #expect(Int(generator.entropyBits) == 115) // 20 characters from 55
    }

    @Test func usesOnlyTheChosenCharacters() throws {
        var generator = PasswordGenerator()
        generator.upper = false
        generator.lower = false
        generator.specialCharacters = "-ä- _" // non-ASCII, space and letters are dropped
        generator.easyToType = false
        generator.length = 500
        let password = try #require(generator.generate())
        #expect(Set(password).isSubset(of: Set("0123456789-_")))
        #expect(generator.characterSets.map { String($0) } == ["0123456789", "-_"])
    }

    @Test func oneOfEachEvenWhenShort() throws {
        var generator = PasswordGenerator()
        generator.length = 4
        for _ in 0..<200 {
            let password = Array(try #require(generator.generate()))
            #expect(generator.characterSets.allSatisfy { set in password.contains(where: set.contains) })
        }
        generator.length = 3 // too short for four kinds
        #expect(generator.generate() == nil)
        generator.oneOfEach = false
        #expect(generator.generate()?.count == 3)
    }

    @Test func nothingToChooseFrom() {
        var generator = PasswordGenerator()
        generator.upper = false
        generator.lower = false
        generator.digits = false
        generator.specialCharacters = "ab"
        #expect(generator.generate() == nil)
        #expect(generator.entropyBits == 0)
        generator.digits = true // special characters selected, but none usable
        #expect(generator.generate() == nil)
        generator.specialCharacters = "|" // excluded as hard to type
        #expect(generator.generate() == nil)
        generator.special = false
        generator.length = 0
        #expect(generator.generate() == nil)
    }

    @Test func savedSettingsKeepDefaultsAndRange() throws {
        func decode(_ json: String) throws -> PasswordGenerator {
            try JSONDecoder().decode(PasswordGenerator.self, from: Data(json.utf8))
        }
        #expect(try decode("{}") == PasswordGenerator())
        #expect(try decode(#"{"length":100000000,"digits":false}"#).length == 64)
        #expect(try decode(#"{"length":100000000,"digits":false}"#).digits == false)
        #expect(try decode(#"{"length":1}"#).length == 4)
        var generator = PasswordGenerator()
        generator.length = 33
        generator.specialCharacters = "#"
        #expect(try decode(String(decoding: JSONEncoder().encode(generator), as: UTF8.self)) == generator)
    }

    @Test func passwordsDiffer() {
        let generator = PasswordGenerator()
        #expect(generator.generate() != generator.generate())
    }
}
