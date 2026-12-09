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

/// An OpenSSH private key file. Its public key can be read without the
/// passphrase; the private key is decrypted only to sign.
struct OpenSSHKeyFile {
    /// The key blob, as in `authorized_keys` and the agent protocol.
    let publicKey: Data
    private let cipher: String
    private let kdf: String
    private let kdfOptions: [UInt8]
    private let privateSection: [UInt8]

    init(_ file: Data) throws {
        let begin = Data("-----BEGIN OPENSSH PRIVATE KEY-----".utf8)
        let end = Data("-----END OPENSSH PRIVATE KEY-----".utf8)
        guard let b = file.range(of: begin), let e = file.range(of: end, in: b.upperBound..<file.endIndex),
              let raw = Data(base64Encoded: file[b.upperBound..<e.lowerBound], options: .ignoreUnknownCharacters)
        else { throw SSHKeyError.format }
        var r = SSHReader(raw)
        guard try r.bytes(15).elementsEqual("openssh-key-v1\0".utf8) else { throw SSHKeyError.format }
        cipher = try r.text()
        kdf = try r.text()
        kdfOptions = Array(try r.string())
        guard try r.uint32() == 1 else { throw SSHKeyError.unsupported("several keys in one file") }
        publicKey = Data(try r.string())
        privateSection = Array(try r.string())
        var key = SSHReader(publicKey)
        let type = try key.text()
        guard SSHPrivateKey.types.contains(type) else { throw SSHKeyError.unsupported(type) }
    }

    var isEncrypted: Bool { cipher != "none" }

    /// Decrypts the private key with the passphrase (ignored if the key isn't
    /// encrypted) and checks that it belongs to `publicKey`.
    func privateKey(passphrase: SecureBytes?) throws -> SSHPrivateKey {
        var plain = try decrypt(passphrase)
        defer { plain.wipe() }
        var r = SSHReader(plain)
        // Two equal random numbers: a wrong passphrase decrypts to garbage.
        guard try r.uint32() == r.uint32() else { throw isEncrypted ? SSHKeyError.passphrase : SSHKeyError.format }
        let key = try SSHPrivateKey(reading: &r)
        guard key.publicKey == publicKey else { throw SSHKeyError.format }
        return key
    }

    private static let ciphers: [String: (keySize: Int, mode: Int)] = [
        "aes128-ctr": (16, kCCModeCTR), "aes192-ctr": (24, kCCModeCTR), "aes256-ctr": (32, kCCModeCTR),
        "aes128-cbc": (16, kCCModeCBC), "aes192-cbc": (24, kCCModeCBC), "aes256-cbc": (32, kCCModeCBC),
    ]

    private func decrypt(_ passphrase: SecureBytes?) throws -> [UInt8] {
        guard isEncrypted else { return privateSection }
        guard let spec = Self.ciphers[cipher] else { throw SSHKeyError.unsupported(cipher) }
        let (keySize, mode) = spec
        guard kdf == "bcrypt" else { throw SSHKeyError.unsupported(kdf) }
        guard let passphrase, passphrase.count > 0 else { throw SSHKeyError.passphrase }
        var options = SSHReader(kdfOptions)
        let salt = Array(try options.string())
        let rounds = Int(try options.uint32())
        guard rounds > 0, privateSection.count % kCCBlockSizeAES128 == 0 else { throw SSHKeyError.format }
        var keyAndIV = passphrase.withUnsafeBytes {
            bcryptPBKDF(password: $0, salt: salt, rounds: rounds, count: keySize + kCCBlockSizeAES128)
        }
        defer { keyAndIV.wipe() }
        var plain = [UInt8](repeating: 0, count: privateSection.count)
        let ok = keyAndIV.withUnsafeBytes { key in
            plain.withUnsafeMutableBytes { out in
                Self.aesDecrypt(mode: mode, key: key.prefix(keySize), iv: key.dropFirst(keySize),
                                privateSection, into: out)
            }
        }
        guard ok else { plain.wipe(); throw SSHKeyError.format }
        return plain
    }

    private static func aesDecrypt(mode: Int, key: UnsafeRawBufferPointer.SubSequence, iv: UnsafeRawBufferPointer.SubSequence,
                                   _ input: [UInt8], into output: UnsafeMutableRawBufferPointer) -> Bool {
        var cryptor: CCCryptorRef?
        guard CCCryptorCreateWithMode(
                  CCOperation(kCCDecrypt), CCMode(mode), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                  UnsafeRawBufferPointer(rebasing: iv).baseAddress, UnsafeRawBufferPointer(rebasing: key).baseAddress,
                  key.count, nil, 0, 0, CCModeOptions(mode == kCCModeCTR ? kCCModeOptionCTR_BE : 0), &cryptor)
                == CCCryptorStatus(kCCSuccess), let cryptor
        else { return false }
        defer { CCCryptorRelease(cryptor) }
        var moved = 0, last = 0
        guard CCCryptorUpdate(cryptor, input, input.count, output.baseAddress, output.count, &moved)
                == CCCryptorStatus(kCCSuccess),
              CCCryptorFinal(cryptor, output.baseAddress! + moved, output.count - moved, &last)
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
            let d = try r.string()
            switch type {
            case "ecdsa-sha2-nistp256": self = .p256(try .init(rawRepresentation: Self.scalar(d, size: 32)))
            case "ecdsa-sha2-nistp384": self = .p384(try .init(rawRepresentation: Self.scalar(d, size: 48)))
            default: self = .p521(try .init(rawRepresentation: Self.scalar(d, size: 66)))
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
                throw error!.takeRetainedValue() as Error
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
        let value = BigEndian.trimmed(mpint)
        guard value.count <= size else { throw SSHKeyError.format }
        return [UInt8](repeating: 0, count: size - value.count) + value
    }

    /// OpenSSH stores n, e, d, p, q and q⁻¹ mod p; the Security framework
    /// takes PKCS #1, which also has d mod (p−1) and d mod (q−1).
    private static func rsaKey(n: ArraySlice<UInt8>, e: ArraySlice<UInt8>, d: ArraySlice<UInt8>,
                               p: ArraySlice<UInt8>, q: ArraySlice<UInt8>, iqmp: ArraySlice<UInt8>) throws -> SecKey {
        var dp = BigEndian.remainder(d, BigEndian.minusOne(p))
        var dq = BigEndian.remainder(d, BigEndian.minusOne(q))
        var der = DER.sequence([[0], n, e, d, p, q, dp[...], dq[...], iqmp].map(DER.integer))
        defer { dp.wipe(); dq.wipe(); der.wipe() }
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(Data(der) as CFData, attributes as CFDictionary, &error) else {
            throw error!.takeRetainedValue() as Error
        }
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
