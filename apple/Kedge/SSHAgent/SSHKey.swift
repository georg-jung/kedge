// SPDX-License-Identifier: GPL-2.0-or-later
//
// OpenSSH private keys, as ssh-keygen writes them ("openssh-key-v1"), and
// signing with them as an SSH agent does (draft-miller-ssh-agent). Ed25519,
// ECDSA (P-256, P-384, P-521) and RSA; unencrypted, or encrypted with a
// passphrase (bcrypt_pbkdf and AES).
import CommonCrypto
import CryptoKit
import Foundation
import KedgeCore
import Security

enum SSHKeyError: Error, Equatable {
    case format
    case unsupported(String)
    case passphrase
}

/// OpenSSH private key files. The public key is read without the
/// passphrase; the private key is decrypted only to sign. What is decoded
/// is wiped afterwards (copies a caller made before stay).
enum OpenSSHKey {
    /// The key blob, as in `authorized_keys` and the agent protocol. Throws
    /// for a file `privateKey` can't open with the right passphrase either.
    static func publicKey(of file: Data) throws -> Data {
        try withContainer(file) { container in
            var key = SSHReader(container.publicKey)
            let type = try key.text()
            guard SSHPrivateKey.types.contains(type) else { throw SSHKeyError.unsupported(type) }
            return Data(container.publicKey)
        }
    }

    /// Decrypts the private key with the passphrase (not needed if the key
    /// isn't encrypted) and checks that it belongs to the file's public key.
    static func privateKey(of file: Data, passphrase: SecureBytes?) throws -> SSHPrivateKey {
        try withContainer(file) { container in
            let key: SSHPrivateKey
            if container.mode == nil {
                key = try parse(container.privateSection, encrypted: false)
            } else {
                var plain = try decrypt(container, passphrase: passphrase)
                defer { plain.wipe() }
                key = try parse(plain[...], encrypted: true)
            }
            guard key.publicKey == Data(container.publicKey) else { throw SSHKeyError.format }
            return key
        }
    }

    /// The fields of the file's binary form, of an encryption Kedge can
    /// decrypt: none, or what ssh-keygen writes (AES-256-CTR, before OpenSSH
    /// 7.6 AES-256-CBC, with bcrypt_pbkdf).
    private struct Container {
        /// The AES mode; nil if not encrypted.
        var mode: Int?
        var salt: ArraySlice<UInt8> = []
        var rounds = 0
        var publicKey: ArraySlice<UInt8>
        var privateSection: ArraySlice<UInt8>

        init(_ raw: [UInt8]) throws {
            var r = SSHReader(raw)
            guard try r.bytes(15).elementsEqual("openssh-key-v1\0".utf8) else { throw SSHKeyError.format }
            let cipher = try r.text()
            switch cipher {
            case "none": mode = nil
            case "aes256-ctr": mode = kCCModeCTR
            case "aes256-cbc": mode = kCCModeCBC
            default: throw SSHKeyError.unsupported(cipher)
            }
            let kdf = try r.text()
            var options = SSHReader(try r.string())
            if mode == nil {
                guard kdf == "none" else { throw SSHKeyError.format }
            } else {
                guard kdf == "bcrypt" else { throw SSHKeyError.unsupported(kdf) }
                salt = try options.string()
                rounds = Int(try options.uint32())
                guard !salt.isEmpty else { throw SSHKeyError.format }
                // ssh-keygen's default is 16. Many more would keep a signature
                // waiting for minutes: a file made to stall Kedge.
                guard (1...1024).contains(rounds) else { throw SSHKeyError.unsupported("\(rounds) KDF rounds") }
            }
            guard try r.uint32() == 1 else { throw SSHKeyError.unsupported("several keys in one file") }
            publicKey = try r.string()
            privateSection = try r.string()
            guard privateSection.count >= 8, mode == nil || privateSection.count % kCCBlockSizeAES128 == 0
            else { throw SSHKeyError.format }
        }
    }

    /// Decodes the file and wipes the decoded bytes after `body`, which must
    /// not keep any of them.
    private static func withContainer<R>(_ file: Data, _ body: (Container) throws -> R) throws -> R {
        let begin = Data("-----BEGIN OPENSSH PRIVATE KEY-----".utf8)
        let end = Data("-----END OPENSSH PRIVATE KEY-----".utf8)
        guard let b = file.range(of: begin), let e = file.range(of: end, in: b.upperBound..<file.endIndex),
              var decoded = Data(base64Encoded: file[b.upperBound..<e.lowerBound], options: .ignoreUnknownCharacters)
        else { throw SSHKeyError.format }
        var raw = [UInt8](decoded)
        decoded.resetBytes(in: 0..<decoded.count)
        defer { raw.wipe() }
        return try body(Container(raw))
    }

    private static func parse(_ section: ArraySlice<UInt8>, encrypted: Bool) throws -> SSHPrivateKey {
        var r = SSHReader(section)
        // Two equal random numbers: a wrong passphrase decrypts to garbage.
        guard try r.uint32() == r.uint32() else { throw encrypted ? SSHKeyError.passphrase : SSHKeyError.format }
        let key = try SSHPrivateKey(reading: &r)
        _ = try r.string() // the comment
        // Padded to the cipher's block size with 1, 2, 3, … (as OpenSSH checks).
        let padding = r.rest()
        guard padding.count < (encrypted ? kCCBlockSizeAES128 : 8),
              padding.elementsEqual((0..<padding.count).map { UInt8($0 + 1) })
        else { throw SSHKeyError.format }
        return key
    }

    private static func decrypt(_ container: Container, passphrase: SecureBytes?) throws -> [UInt8] {
        guard let mode = container.mode else { throw SSHKeyError.format }
        guard let passphrase, passphrase.count > 0 else { throw SSHKeyError.passphrase }
        let input = container.privateSection
        var keyAndIV = passphrase.withUnsafeBytes {
            bcryptPBKDF(password: $0, salt: Array(container.salt), rounds: container.rounds, count: 32 + kCCBlockSizeAES128)
        }
        defer { keyAndIV.wipe() }
        var plain = [UInt8](repeating: 0, count: input.count)
        let decrypted = keyAndIV.withUnsafeBytes { key in
            input.withUnsafeBytes { input in
                plain.withUnsafeMutableBytes { output in
                    aesDecrypt(mode: mode, key: key.prefix(32), iv: key.dropFirst(32), input, into: output)
                }
            }
        }
        guard decrypted else {
            plain.wipe()
            throw SSHKeyError.format
        }
        return plain
    }

    private static func aesDecrypt(mode: Int, key: UnsafeRawBufferPointer.SubSequence, iv: UnsafeRawBufferPointer.SubSequence,
                                   _ input: UnsafeRawBufferPointer, into output: UnsafeMutableRawBufferPointer) -> Bool {
        var cryptor: CCCryptorRef?
        guard CCCryptorCreateWithMode(
                  CCOperation(kCCDecrypt), CCMode(mode), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                  UnsafeRawBufferPointer(rebasing: iv).baseAddress, UnsafeRawBufferPointer(rebasing: key).baseAddress,
                  key.count, nil, 0, 0, CCModeOptions(mode == kCCModeCTR ? kCCModeOptionCTR_BE : 0), &cryptor)
                == CCCryptorStatus(kCCSuccess), let cryptor
        else { return false }
        defer { CCCryptorRelease(cryptor) }
        var moved = 0, last = 0
        guard CCCryptorUpdate(cryptor, input.baseAddress, input.count, output.baseAddress, output.count, &moved)
                == CCCryptorStatus(kCCSuccess),
              CCCryptorFinal(cryptor, output.baseAddress.map { $0 + moved }, output.count - moved, &last)
                == CCCryptorStatus(kCCSuccess)
        else { return false }
        return moved + last == input.count
    }
}

/// A decrypted private key.
enum SSHPrivateKey {
    case ed25519(Curve25519.Signing.PrivateKey)
    case p256(P256.Signing.PrivateKey)
    case p384(P384.Signing.PrivateKey)
    case p521(P521.Signing.PrivateKey)
    case rsa(SecKey, e: [UInt8], n: [UInt8])

    static let types: Set<String> = [
        "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa",
    ]

    /// SSH agent flags: which hash an RSA signature uses.
    static let rsaSHA256: UInt32 = 2
    static let rsaSHA512: UInt32 = 4

    /// Reads a key from the decrypted section of an OpenSSH key file.
    init(reading r: inout SSHReader) throws {
        let type = try r.text()
        switch type {
        case "ssh-ed25519":
            _ = try r.string() // the public key, again
            let secret = try r.string() // seed ‖ public key
            guard secret.count == 64 else { throw SSHKeyError.format }
            self = .ed25519(try .init(rawRepresentation: secret.prefix(32)))
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            _ = try r.string() // curve name
            _ = try r.string() // public point
            var d = try Self.scalar(r.string(), size: type.hasSuffix("256") ? 32 : type.hasSuffix("384") ? 48 : 66)
            defer { d.wipe() }
            switch type {
            case "ecdsa-sha2-nistp256": self = .p256(try .init(rawRepresentation: d))
            case "ecdsa-sha2-nistp384": self = .p384(try .init(rawRepresentation: d))
            default: self = .p521(try .init(rawRepresentation: d))
            }
        case "ssh-rsa":
            let n = try r.string(), e = try r.string(), d = try r.string()
            let iqmp = try r.string(), p = try r.string(), q = try r.string()
            self = .rsa(try Self.rsaKey(n: n, e: e, d: d, p: p, q: q, iqmp: iqmp),
                        e: BigEndian.trimmed(e), n: BigEndian.trimmed(n))
        default:
            throw SSHKeyError.unsupported(type)
        }
    }

    var publicKey: Data {
        var w = SSHWriter()
        switch self {
        case .ed25519(let key):
            w.string("ssh-ed25519")
            w.string(key.publicKey.rawRepresentation)
        case .p256(let key):
            w.string("ecdsa-sha2-nistp256"); w.string("nistp256"); w.string(key.publicKey.x963Representation)
        case .p384(let key):
            w.string("ecdsa-sha2-nistp384"); w.string("nistp384"); w.string(key.publicKey.x963Representation)
        case .p521(let key):
            w.string("ecdsa-sha2-nistp521"); w.string("nistp521"); w.string(key.publicKey.x963Representation)
        case .rsa(_, let e, let n):
            w.string("ssh-rsa"); w.mpint(e); w.mpint(n)
        }
        return w.data
    }

    /// The signature an agent returns for SSH_AGENTC_SIGN_REQUEST.
    func signature(for data: Data, flags: UInt32) throws -> Data {
        var w = SSHWriter()
        switch self {
        case .ed25519(let key):
            w.string("ssh-ed25519")
            w.string(try key.signature(for: data))
        case .p256(let key):
            Self.ecdsa(&w, "ecdsa-sha2-nistp256", try key.signature(for: data).rawRepresentation)
        case .p384(let key):
            Self.ecdsa(&w, "ecdsa-sha2-nistp384", try key.signature(for: data).rawRepresentation)
        case .p521(let key):
            Self.ecdsa(&w, "ecdsa-sha2-nistp521", try key.signature(for: data).rawRepresentation)
        case .rsa(let key, _, _):
            let (name, algorithm): (String, SecKeyAlgorithm) =
                flags & Self.rsaSHA512 != 0 ? ("rsa-sha2-512", .rsaSignatureMessagePKCS1v15SHA512)
                : flags & Self.rsaSHA256 != 0 ? ("rsa-sha2-256", .rsaSignatureMessagePKCS1v15SHA256)
                : ("ssh-rsa", .rsaSignatureMessagePKCS1v15SHA1)
            var error: Unmanaged<CFError>?
            guard let signature = SecKeyCreateSignature(key, algorithm, data as CFData, &error) as Data? else {
                throw error.map { $0.takeRetainedValue() as Error } ?? SSHKeyError.format
            }
            w.string(name)
            w.string(signature)
        }
        return w.data
    }

    /// r and s, each half of CryptoKit's raw signature, as SSH mpints.
    private static func ecdsa(_ w: inout SSHWriter, _ name: String, _ raw: Data) {
        var rs = SSHWriter()
        rs.mpint(raw.prefix(raw.count / 2))
        rs.mpint(raw.suffix(raw.count / 2))
        w.string(name)
        w.string(rs.data)
    }

    /// A private scalar (an mpint) as the fixed-size big-endian bytes CryptoKit expects.
    private static func scalar(_ mpint: ArraySlice<UInt8>, size: Int) throws -> [UInt8] {
        let digits = mpint.drop { $0 == 0 }
        guard digits.count <= size else { throw SSHKeyError.format }
        var value = [UInt8](repeating: 0, count: size)
        value.replaceSubrange((size - digits.count)..., with: digits)
        return value
    }

    /// OpenSSH stores n, e, d, p, q and q⁻¹ mod p; the Security framework
    /// takes PKCS #1, which also has d mod (p−1) and d mod (q−1).
    private static func rsaKey(n: ArraySlice<UInt8>, e: ArraySlice<UInt8>, d: ArraySlice<UInt8>,
                               p: ArraySlice<UInt8>, q: ArraySlice<UInt8>, iqmp: ArraySlice<UInt8>) throws -> SecKey {
        // Odd primes above 1, so that minusOne needs no borrow.
        for prime in [p, q] {
            guard prime.last.map({ $0 & 1 == 1 }) == true, BigEndian.trimmed(prime) != [1] else { throw SSHKeyError.format }
        }
        var pMinusOne = BigEndian.minusOne(p), qMinusOne = BigEndian.minusOne(q)
        var dp = BigEndian.remainder(d, pMinusOne), dq = BigEndian.remainder(d, qMinusOne)
        var parts = [[0], n, e, d, p, q, dp[...], dq[...], iqmp].map(DER.integer)
        var der = DER.sequence(parts)
        defer {
            pMinusOne.wipe(); qMinusOne.wipe(); dp.wipe(); dq.wipe(); der.wipe()
            for i in parts.indices { parts[i].wipe() }
        }
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary
        var error: Unmanaged<CFError>?
        // Without a copy that couldn't be wiped. Security copies the key
        // into its own storage (if it didn't, the RSA tests would fail: the
        // bytes are wiped before signing).
        let key = der.withUnsafeBufferPointer { der in
            CFDataCreateWithBytesNoCopy(nil, der.baseAddress, der.count, kCFAllocatorNull)
                .flatMap { SecKeyCreateWithData($0, attributes, &error) }
        }
        guard let key else { throw error.map { $0.takeRetainedValue() as Error } ?? SSHKeyError.format }
        return key
    }
}

extension SecureBytes {
    /// The bytes as `Data` without a copy, valid only inside `body`.
    func withData<R>(_ body: (Data) throws -> R) rethrows -> R {
        try withUnsafeBytes { bytes in
            try body(Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes.baseAddress!), count: bytes.count,
                          deallocator: .none))
        }
    }
}
