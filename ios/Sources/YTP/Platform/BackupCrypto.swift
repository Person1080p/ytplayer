#if os(iOS)
import CommonCrypto
import CryptoKit
import Foundation
import Security
import YTPData

/// Password protection for `secrets.enc`: PBKDF2-HMAC-SHA256 (300k rounds, random 16-byte salt) → AES-256-GCM.
/// Layout: "YTPS" · version 1 · rounds (u32 BE) · salt (16) · AES.GCM combined (nonce 12 · ciphertext · tag 16).
/// The header is authenticated as AES-GCM additional data, so changing the rounds or salt fails the open.
struct AppleBackupCrypto: BackupCrypto {
    static let rounds: UInt32 = 300_000
    private static let magic = Data("YTPS".utf8) + Data([1])
    private static let headerLength = 5 + 4 + 16

    func seal(_ plaintext: Data, password: String) throws -> Data {
        var salt = Data(count: 16)
        let rc = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard rc == errSecSuccess else { throw BackupError.writeFailed("no randomness") }
        let rounds = Self.rounds
        let header = Self.magic + Self.be32(rounds) + salt
        let key = try Self.derive(password, salt: salt, rounds: rounds)
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: header)
        guard let combined = box.combined else { throw BackupError.writeFailed("seal failed") }
        return header + combined
    }

    func open(_ sealed: Data, password: String) throws -> Data {
        guard sealed.count > Self.headerLength + 28, sealed.prefix(5) == Self.magic else { throw BackupError.wrongPassword }
        let header = sealed.prefix(Self.headerLength)
        let r = sealed.dropFirst(5).prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard r >= 200_000, r <= 5_000_000 else { throw BackupError.wrongPassword }
        let salt = Data(sealed.dropFirst(9).prefix(16))
        let key = try Self.derive(password, salt: salt, rounds: r)
        do {
            let box = try AES.GCM.SealedBox(combined: sealed.dropFirst(Self.headerLength))
            return try AES.GCM.open(box, using: key, authenticating: header)
        } catch { throw BackupError.wrongPassword }
    }

    private static func be32(_ v: UInt32) -> Data { Data([UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]) }

    private static func derive(_ password: String, salt: Data, rounds: UInt32) throws -> SymmetricKey {
        let pw = Array(password.precomposedStringWithCanonicalMapping.utf8)
        var out = [UInt8](repeating: 0, count: 32)
        let status = salt.withUnsafeBytes { s in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pw.map { Int8(bitPattern: $0) }, pw.count,
                                 s.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds, &out, out.count)
        }
        guard status == Int32(kCCSuccess) else { throw BackupError.writeFailed("key derivation failed") }
        return SymmetricKey(data: out)
    }
}
#endif
