import CryptoKit
import Foundation

enum SyncEncryptionError: LocalizedError, Equatable, Sendable {
    case invalidKeyLength
    case unsupportedFormat
    case decryptionFailed

    var errorDescription: String? {
        switch self {
        case .invalidKeyLength:
            String(localized: "Der Sync-Schlüssel hat ein ungültiges Format.")
        case .unsupportedFormat:
            String(localized: "Ein synchronisierter Datensatz stammt aus einer neueren Version der App.")
        case .decryptionFailed:
            String(localized: "Ein synchronisierter Datensatz konnte nicht entschlüsselt werden. Prüfe, ob beide Geräte denselben iCloud-Schlüsselbund nutzen.")
        }
    }
}

/// Clientseitige Ende-zu-Ende-Verschlüsselung für den iCloud-Sync.
///
/// Jeder Datensatz (und jede Belegdatei) wird vor dem Hochladen mit einem
/// 256-Bit-Schlüssel aus dem iCloud-Schlüsselbund per AES-256-GCM
/// verschlüsselt. Die Record-Kennung (`recordName`) und die Formatversion
/// sind als Additional Authenticated Data (AAD) gebunden, sodass Datensätze
/// auf dem Server weder vertauscht noch verändert werden können. Apple sieht
/// ausschließlich Ciphertext – auch ohne „Erweiterten Datenschutz“.
///
/// Aufbau: `FTSYNC1` (7 Bytes) · Version (1 Byte) · AES-GCM Combined (Nonce 12 · Ciphertext · Tag 16).
enum SyncEncryption: Sendable {
    static let magic = Data("FTSYNC1".utf8)
    static let version: UInt8 = 1
    static let keyLength = 32
    private static let headerLength = 7 + 1

    static func generateMasterKey() -> Data {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { Data($0) }
    }

    static func seal(_ plaintext: Data, key: Data, recordName: String) throws -> Data {
        try seal(plaintext, key: key, aadPrefix: "FTSYNC1", recordName: recordName)
    }

    static func open(_ ciphertext: Data, key: Data, recordName: String) throws -> Data {
        try open(ciphertext, key: key, aadPrefix: "FTSYNC1", recordName: recordName)
    }

    static func sealAttachment(_ plaintext: Data, key: Data, recordName: String) throws -> Data {
        try seal(plaintext, key: key, aadPrefix: "FTSYNC1-ASSET", recordName: recordName)
    }

    static func openAttachment(_ ciphertext: Data, key: Data, recordName: String) throws -> Data {
        try open(ciphertext, key: key, aadPrefix: "FTSYNC1-ASSET", recordName: recordName)
    }

    private static func seal(
        _ plaintext: Data,
        key: Data,
        aadPrefix: String,
        recordName: String
    ) throws -> Data {
        guard key.count == keyLength else { throw SyncEncryptionError.invalidKeyLength }
        let symmetricKey = SymmetricKey(data: key)
        let aad = Data("\(aadPrefix)|\(version)|\(recordName)".utf8)
        let sealed = try AES.GCM.seal(plaintext, using: symmetricKey, authenticating: aad)
        guard let combined = sealed.combined else { throw SyncEncryptionError.decryptionFailed }
        var output = Data(capacity: headerLength + combined.count)
        output.append(magic)
        output.append(version)
        output.append(combined)
        return output
    }

    private static func open(
        _ ciphertext: Data,
        key: Data,
        aadPrefix: String,
        recordName: String
    ) throws -> Data {
        guard key.count == keyLength else { throw SyncEncryptionError.invalidKeyLength }
        let bytes = Data(ciphertext)
        guard bytes.count >= headerLength + 12 + 16,
              bytes.prefix(magic.count) == magic else {
            throw SyncEncryptionError.decryptionFailed
        }
        guard bytes[magic.count] == version else {
            throw SyncEncryptionError.unsupportedFormat
        }
        let symmetricKey = SymmetricKey(data: key)
        let aad = Data("\(aadPrefix)|\(version)|\(recordName)".utf8)
        do {
            let box = try AES.GCM.SealedBox(combined: Data(bytes.dropFirst(headerLength)))
            return try AES.GCM.open(box, using: symmetricKey, authenticating: aad)
        } catch {
            throw SyncEncryptionError.decryptionFailed
        }
    }
}
