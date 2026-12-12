import CryptoKit
import Foundation

private let logger = AppLogger(category: "Handoff")

/// [FEAT-261105-15 M3] Receiving a handoff package:
/// open it (unzip, integrity, decrypt, manifest MAC), decide every item's
/// state against this device, then apply the user's choices through the
/// ordinary importer, with a 7-day undo for "replace".
enum HandoffReceiver {

    enum ReceiveError: LocalizedError {
        case notAHandoff
        case passwordRequired
        case wrongPassword
        case needsPairedDevice
        case integrity([String])
        case unreadable(String)
        /// [edge cases C6] These items changed here while the page was open.
        case localChanged([String])
        /// [edge cases M12] Not enough free space to receive safely.
        case notEnoughSpace(needed: Int64, free: Int64)

        var errorDescription: String? {
            switch self {
            case .notAHandoff:
                return AppLocalized("This file is a backup, not a handoff. Open it from Settings > Backup to restore it.", comment: "Handoff receive error")
            case .passwordRequired:
                return AppLocalized("This handoff is encrypted. Enter its password.", comment: "Handoff receive error")
            case .wrongPassword:
                return AppLocalized("Incorrect password.", comment: "Handoff receive error")
            case .needsPairedDevice:
                return AppLocalized("This handoff was encrypted for a paired device. Open it on that device.", comment: "Handoff receive error")
            case .integrity(let paths):
                let n = paths.count
                return AppLocalized("The handoff file is damaged (\(n) part(s) do not match).", comment: "Handoff receive error")
            case .unreadable(let m):
                return AppLocalized("The handoff file cannot be read: \(m)", comment: "Handoff receive error")
            case .localChanged:
                return AppLocalized("Something here changed just now, so the choices were refreshed. Check them and tap Receive again.", comment: "Handoff receive error")
            case .notEnoughSpace(let needed, let free):
                let neededText = ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
                let freeText = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
                return AppLocalized("Not enough free space: receiving needs about \(neededText), this device has \(freeText).", comment: "Handoff receive error")
            }
        }
    }

    /// An unpacked, verified, decrypted package. `work` is deleted by `close()`.
    struct Opened {
        var work: URL
        var root: URL
        var manifest: BackupManifest
        var block: HandoffManifestBlock
        /// Who sent it, for `handoff_base`: the device fingerprint, or the
        /// transfer for a file from a device this one has not paired with.
        var peerKey: String { block.source.deviceFp ?? "file:\(block.transferId)" }

        func close() { try? FileManager.default.removeItem(at: work) }
    }

    /// Is the file at `url` a handoff package? Reads the plaintext manifest only.
    static func peek(_ url: URL) -> HandoffManifestBlock? {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-peek-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        let manifest = work.appendingPathComponent("manifest.json")
        guard (try? BackupZipExtractor.extractManifest(url, to: manifest)) == true else { return nil }
        return (try? readManifest(work))?.handoff
    }

    static func open(_ url: URL, password: String?, agreementKey: P256.KeyAgreement.PrivateKey? = nil,
                     bundleKey: SymmetricKey? = nil) throws -> Opened {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-in-\(UUID().uuidString)")
        do {
            let root = try unpack(url, to: work)
            let manifest = try readManifest(root)
            guard let block = manifest.handoff else { throw ReceiveError.notAHandoff }
            var failed: [String] = []
            for (rel, expected) in manifest.integrity {
                let f = root.appendingPathComponent(rel)
                if (try? BackupBlobStore.sha256OfFile(at: f)) != expected { failed.append(rel) }
            }
            guard failed.isEmpty else { throw ReceiveError.integrity(failed) }
            if let enc = manifest.encryption {
                let keys = try keys(for: enc, transferId: block.transferId, password: password,
                                    agreementKey: agreementKey, bundleKey: bundleKey)
                guard BackupCrypto.verifierMatches(enc.verifier, keys: keys) else { throw ReceiveError.wrongPassword }
                let raw = try Data(contentsOf: root.appendingPathComponent("manifest.json"))
                if let mac = try? String(contentsOf: root.appendingPathComponent("manifest.mac"), encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines), !mac.isEmpty {
                    try BackupCrypto.verifyManifestMAC(rawBytes: raw, expected: mac, key: keys.macKey)
                } else {
                    try BackupCrypto.verifyManifestMAC(manifest, key: keys.macKey)
                }
                try decryptMembers(root, keys: keys)
            }
            return Opened(work: work, root: root, manifest: manifest, block: block)
        } catch {
            try? FileManager.default.removeItem(at: work)
            throw error
        }
    }

    static func keys(for enc: BackupManifest.Encryption, transferId: String, password: String?,
                     agreementKey: P256.KeyAgreement.PrivateKey?, bundleKey: SymmetricKey?) throws -> BackupCrypto.Keys {
        switch enc.kdf.alg {
        case HandoffOfflineCrypto.eciesAlg:
            guard let agreementKey, let fields = HandoffOfflineCrypto.eciesFields(from: enc.kdf) else { throw ReceiveError.needsPairedDevice }
            return BackupCrypto.keys(bundleKey: try HandoffOfflineCrypto.eciesUnwrap(fields, transferId: transferId, recipientKey: agreementKey))
        case HandoffOfflineCrypto.wrappedAlg:
            guard let bundleKey else { throw ReceiveError.needsPairedDevice }
            return BackupCrypto.keys(bundleKey: bundleKey)
        default:
            guard let password, !password.isEmpty else { throw ReceiveError.passwordRequired }
            do { return try BackupCrypto.deriveKeys(passphrase: password, kdf: enc.kdf) }
            catch BackupCrypto.CryptoError.wrongPassphrase { throw ReceiveError.wrongPassword }
        }
    }

    private static func unpack(_ url: URL, to work: URL) throws -> URL {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let dest = work.appendingPathComponent("unpacked", isDirectory: true)
        do { try BackupZipExtractor.extract(url, to: dest) } catch { throw ReceiveError.unreadable(error.localizedDescription) }
        let children = (try? FileManager.default.contentsOfDirectory(at: dest, includingPropertiesForKeys: nil)) ?? []
        if children.count == 1, FileManager.default.fileExists(atPath: children[0].appendingPathComponent("manifest.json").path) {
            return children[0]
        }
        return dest
    }

    private static func readManifest(_ root: URL) throws -> BackupManifest {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("manifest.json")) else {
            throw ReceiveError.unreadable("manifest.json")
        }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        do { return try dec.decode(BackupManifest.self, from: data) } catch { throw ReceiveError.unreadable(error.localizedDescription) }
    }

    /// Same layout and AAD as the importer: the member's path including `.enc`.
    private static func decryptMembers(_ root: URL, keys: BackupCrypto.Keys) throws {
        let fm = FileManager.default
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path
        var members: [URL] = []
        if let e = fm.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let u as URL in e where u.pathExtension == "enc" { members.append(u) }
        }
        for u in members {
            let full = u.standardizedFileURL.resolvingSymlinksInPath().path
            let rel = full.hasPrefix(base + "/") ? String(full.dropFirst(base.count + 1)) : u.lastPathComponent
            let plain = u.deletingPathExtension()
            try BackupCrypto.decryptFile(at: u, to: plain, key: plain.lastPathComponent == "secrets.json" ? keys.secretsKey : keys.dataKey,
                                         path: rel)
            try fm.removeItem(at: u)
        }
    }
}
