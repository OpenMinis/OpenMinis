import CryptoKit
import Foundation

/// [FEAT-261105-15] How a handoff package's bundle key is carried. The key set itself is unchanged
/// `minisbak-enc/1` (`BackupCrypto.Keys`); only the KEK source is new:
///
/// - `handoff-ecies/1`: P-256 ECDH to the target device's agreement key (EK),
///   HKDF, AES-GCM - platform primitives only, because CryptoKit's HPKE needs
///   iOS 17 and the app supports iOS 16.
/// - `handoff-wrapped`: online transfer, the key arrives wrapped in OFFER
///   (protocol.md 7); handled by the P1 channel.
/// - `pbkdf2-hmac-sha256`: the existing passphrase path.
///
/// Vectors: `crypto.ecies`, `crypto.bundle`.
enum HandoffOfflineCrypto {
    static let eciesAlg = "handoff-ecies/1"
    static let wrappedAlg = "handoff-wrapped"

    enum Failure: LocalizedError {
        case notForThisDevice
        case damaged

        var errorDescription: String? {
            switch self {
            case .notForThisDevice:
                return AppLocalized("This handoff file was made for another device.", comment: "Handoff import error")
            case .damaged:
                return AppLocalized("The handoff file's key is damaged.", comment: "Handoff import error")
            }
        }
    }

    static func randomBundleKey() -> SymmetricKey { SymmetricKey(size: .bits256) }

    /// What `manifest.encryption.kdf` holds for an ECIES package.
    struct EciesFields {
        var eph: Data        // SPKI DER of the sender's one-off key
        var rcpt: String     // hex SHA-256 of the recipient EK SPKI
        var wrapped: Data    // nonce || ciphertext || tag
    }

    static func eciesSalt(ephSPKI: Data, recipientSPKI: Data) -> Data {
        HandoffHash.sha256(HandoffHash.cat(HandoffHash.lp(eciesAlg), HandoffHash.lp(ephSPKI), HandoffHash.lp(recipientSPKI)))
    }

    static func wrapKey(sharedSecret: SharedSecret, ephSPKI: Data, recipientSPKI: Data) -> SymmetricKey {
        sharedSecret.hkdfDerivedSymmetricKey(using: SHA256.self,
                                             salt: eciesSalt(ephSPKI: ephSPKI, recipientSPKI: recipientSPKI),
                                             sharedInfo: Data("\(eciesAlg) wrap".utf8), outputByteCount: 32)
    }

    /// Sender: wrap `bundleKey` to the recipient's EK.
    static func eciesWrap(bundleKey: SymmetricKey, transferId: String,
                          recipient: P256.KeyAgreement.PublicKey,
                          ephemeral: P256.KeyAgreement.PrivateKey = .init(),
                          nonce: AES.GCM.Nonce = .init()) throws -> EciesFields {
        let ephSPKI = ephemeral.publicKey.derRepresentation
        let rcptSPKI = recipient.derRepresentation
        let k = wrapKey(sharedSecret: try ephemeral.sharedSecretFromKeyAgreement(with: recipient),
                        ephSPKI: ephSPKI, recipientSPKI: rcptSPKI)
        let raw = bundleKey.withUnsafeBytes { Data($0) }
        let box = try AES.GCM.seal(raw, using: k, nonce: nonce, authenticating: HandoffHash.lp(transferId))
        return EciesFields(eph: ephSPKI, rcpt: HandoffHash.sha256Hex(rcptSPKI), wrapped: box.combined!)
    }

    /// Recipient: unwrap with this device's EK private key.
    static func eciesUnwrap(_ f: EciesFields, transferId: String,
                            recipientKey: P256.KeyAgreement.PrivateKey) throws -> SymmetricKey {
        let rcptSPKI = recipientKey.publicKey.derRepresentation
        guard HandoffHash.sha256Hex(rcptSPKI) == f.rcpt else { throw Failure.notForThisDevice }
        guard let eph = try? P256.KeyAgreement.PublicKey(derRepresentation: f.eph) else { throw Failure.damaged }
        let k = wrapKey(sharedSecret: try recipientKey.sharedSecretFromKeyAgreement(with: eph),
                        ephSPKI: f.eph, recipientSPKI: rcptSPKI)
        do {
            let box = try AES.GCM.SealedBox(combined: f.wrapped)
            return SymmetricKey(data: try AES.GCM.open(box, using: k, authenticating: HandoffHash.lp(transferId)))
        } catch {
            throw Failure.damaged
        }
    }

    /// The KDF descriptor of an ECIES package. `salt` is a 16-byte placeholder
    /// so older readers still reach their "unsupported KDF" error.
    static func eciesKDF(_ f: EciesFields) -> BackupManifest.Encryption.KDF {
        var kdf = BackupManifest.Encryption.KDF(alg: eciesAlg, mKib: nil, t: nil, p: nil, iterations: nil,
                                                salt: BackupCrypto.makeSalt().base64EncodedString())
        kdf.eph = f.eph.base64EncodedString()
        kdf.rcpt = f.rcpt
        kdf.wrapped = f.wrapped.base64EncodedString()
        return kdf
    }

    static func eciesFields(from kdf: BackupManifest.Encryption.KDF) -> EciesFields? {
        guard kdf.alg == eciesAlg, let e = kdf.eph.flatMap({ Data(base64Encoded: $0) }),
              let r = kdf.rcpt, let w = kdf.wrapped.flatMap({ Data(base64Encoded: $0) }) else { return nil }
        return EciesFields(eph: e, rcpt: r, wrapped: w)
    }
}
