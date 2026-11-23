import Foundation

/// Speichert den 256-Bit-E2EE-Sync-Schlüssel im iCloud-Schlüsselbund.
///
/// Sicherheitsregel: Bei einem Lese-Fehler (z. B. gesperrter Schlüsselbund)
/// wird niemals still ein neuer Schlüssel angelegt – nur bei `.notFound`.
struct KeychainSyncKeyStore: SyncKeyStoring {
    private static let keyAccount = "e2ee_master_key_v1"
    private let keychain: KeychainStore

    init(keychain: KeychainStore = .syncMasterKey) {
        self.keychain = keychain
    }

    func loadOrCreateMasterKey() throws -> Data {
        if let existing = try readMasterKey() {
            return existing
        }
        let generated = SyncEncryption.generateMasterKey()
        try saveMasterKey(generated)
        return generated
    }

    func readMasterKey() throws -> Data? {
        switch keychain.readResult(account: Self.keyAccount) {
        case .found(let base64):
            guard let data = Data(base64Encoded: base64),
                  data.count == SyncEncryption.keyLength else {
                throw SyncKeyStoreError.invalidStoredKey
            }
            return data
        case .notFound:
            return nil
        case .failed(let status):
            throw SyncKeyStoreError.keychainUnavailable(status)
        }
    }

    func saveMasterKey(_ key: Data) throws {
        guard key.count == SyncEncryption.keyLength else {
            throw SyncEncryptionError.invalidKeyLength
        }
        do {
            try keychain.save(key.base64EncodedString(), account: Self.keyAccount)
        } catch KeychainError.unexpectedStatus(let status) {
            throw SyncKeyStoreError.keychainUnavailable(status)
        }
    }

    func deleteMasterKey() {
        keychain.delete(account: Self.keyAccount)
    }
}

/// Flüchtiger Key-Store für Tests und isolierte Läufe (ohne Schlüsselbund).
final class InMemorySyncKeyStore: SyncKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var key: Data?
    var forcedReadError: SyncKeyStoreError?

    init(masterKey: Data? = nil) {
        self.key = masterKey
    }

    func loadOrCreateMasterKey() throws -> Data {
        if let existing = try readMasterKey() {
            return existing
        }
        let generated = SyncEncryption.generateMasterKey()
        try saveMasterKey(generated)
        return generated
    }

    func readMasterKey() throws -> Data? {
        try lock.withLock {
            if let forcedReadError { throw forcedReadError }
            return key
        }
    }

    func saveMasterKey(_ key: Data) throws {
        guard key.count == SyncEncryption.keyLength else {
            throw SyncEncryptionError.invalidKeyLength
        }
        lock.withLock {
            self.key = key
        }
    }

    func deleteMasterKey() {
        lock.withLock {
            key = nil
        }
    }
}
