import Foundation
import Security

enum KeychainError: Error {
    case unexpectedStatus(OSStatus)
}

/// Ablage für Geheimnisse; Tests nutzen eine im Arbeitsspeicher.
protocol KeychainStoring: Sendable {
    func save(_ value: String, account: String) throws
    func readResult(account: String) -> KeychainStore.ReadResult
    func delete(account: String)
    /// Wann der Eintrag zuletzt geschrieben wurde; liest den Wert nicht.
    func modificationDate(account: String) -> Date?
}

/// WP-MacUX (Keychain-Prompt bei Bankverbindungen): Gespeichert wird
/// primär im Data-Protection-Keychain (`kSecUseDataProtectionKeychain`).
/// Dort hängt der Zugriff am Application-Identifier statt an der ACL des
/// jeweiligen Binarys: Re-Signs (Debug-Builds) und Sandbox-Wechsel
/// lösen keine „möchte deine vertraulichen Informationen verwenden“-
/// Prompts mehr aus. Umgebungen ohne passende Keychain-Entitlements
/// (z. B. ad-hoc-Signaturen, CI) fallen auf die klassische Login-Keychain
/// zurück; ein dort gefundener Eintrag wird best-effort in den
/// DP-Keychain migriert, damit Legacy-Installationen einmalig migrieren
/// und danach prompt-frei laufen.
struct KeychainStore: KeychainStoring {
    let service: String
    /// Synchronisiert den Eintrag Ende-zu-Ende-verschlüsselt über den
    /// iCloud-Schlüsselbund (Mac ↔ iPhone). Erfordert Data-Protection-Keychain.
    let synchronizable: Bool

    init(service: String, synchronizable: Bool = false) {
        self.service = service
        self.synchronizable = synchronizable
    }

    /// Speichert per Aktualisieren, nur wenn es noch keinen Eintrag gibt
    /// per Anlegen. Nie erst löschen: Scheiterte danach das Anlegen, wäre
    /// der vorhandene Wert verloren.
    func save(_ value: String, account: String) throws {
        let data = Data(value.utf8)
        let dpStatus = upsert(data, account: account, dataProtection: true)
        if dpStatus == errSecSuccess {
            return
        }
        // Synchronisierbare iCloud-Keychain-Einträge dürfen nie still in den
        // lokalen Legacy-Schlüsselbund fallen (sie würden sonst nicht syncen).
        if synchronizable {
            throw KeychainError.unexpectedStatus(dpStatus)
        }
        // Fallback: klassische Login-Keychain (ohne passende Berechtigung).
        let status = upsert(data, account: account, dataProtection: false)
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    private func upsert(_ data: Data, account: String, dataProtection: Bool) -> OSStatus {
        let match = query(account: account, dataProtection: dataProtection)
        let update = SecItemUpdate(match as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard update == errSecItemNotFound else { return update }
        var add = match
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(add as CFDictionary, nil)
    }

    /// Ergebnis eines Lesezugriffs: „gibt es nicht" ist etwas anderes als
    /// „konnte nicht gelesen werden" (gesperrter Schlüsselbund, fehlende
    /// Berechtigung). Nur im ersten Fall ist der Wert wirklich weg.
    enum ReadResult: Equatable, Sendable {
        case found(String)
        case notFound
        case failed(OSStatus)

        var value: String? {
            if case .found(let value) = self { return value }
            return nil
        }
    }

    func read(account: String) -> String? {
        readResult(account: account).value
    }

    func readResult(account: String) -> ReadResult {
        var result: AnyObject?
        let dpStatus = SecItemCopyMatching(
            query(account: account, dataProtection: true, returnData: true) as CFDictionary,
            &result
        )
        if dpStatus == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) {
            return .found(value)
        }
        if synchronizable {
            return dpStatus == errSecItemNotFound ? .notFound : .failed(dpStatus)
        }

        var legacyResult: AnyObject?
        let legacyStatus = SecItemCopyMatching(
            query(account: account, dataProtection: false, returnData: true) as CFDictionary,
            &legacyResult
        )
        if legacyStatus == errSecSuccess, let data = legacyResult as? Data,
           let value = String(data: data, encoding: .utf8) {
            migrateToDataProtection(value, account: account)
            return .found(value)
        }
        let notFound: Set<OSStatus> = [errSecItemNotFound, errSecMissingEntitlement]
        if notFound.contains(dpStatus), legacyStatus == errSecItemNotFound {
            return .notFound
        }
        return .failed(legacyStatus != errSecItemNotFound ? legacyStatus : dpStatus)
    }

    func delete(account: String) {
        SecItemDelete(query(account: account, dataProtection: true) as CFDictionary)
        if !synchronizable {
            SecItemDelete(query(account: account, dataProtection: false) as CFDictionary)
        }
    }

    func modificationDate(account: String) -> Date? {
        for dataProtection in synchronizable ? [true] : [true, false] {
            var attributes = query(account: account, dataProtection: dataProtection)
            attributes[kSecReturnAttributes as String] = true
            var result: AnyObject?
            guard SecItemCopyMatching(attributes as CFDictionary, &result) == errSecSuccess else { continue }
            return (result as? [String: Any])?[kSecAttrModificationDate as String] as? Date
        }
        return nil
    }

    func query(
        account: String,
        dataProtection: Bool,
        returnData: Bool = false
    ) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if returnData {
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
        }
        // Immer ausdrücklich setzen: Ohne die Angabe wirken SecItemDelete
        // und Co. bei einer App mit eigener Kennung (Provisioning-Profil)
        // auf BEIDE Schlüsselbunde. Das Löschen des alten Eintrags nach dem
        // Umzug hätte sonst auch die neue Kopie entfernt (0.5.3).
        query[kSecUseDataProtectionKeychain as String] = dataProtection
        if synchronizable {
            query[kSecAttrSynchronizable as String] = kCFBooleanTrue
        }
        return query
    }

    /// Best-effort-Migration: nur bei erfolgreichem Legacy-Lesezugriff
    /// (dann ist der Zugriff erlaubt). Schlägt die DP-Ablage fehl, bleibt
    /// der Legacy-Eintrag erhalten und das Verhalten ist wie bisher.
    private func migrateToDataProtection(_ value: String, account: String) {
        guard upsert(Data(value.utf8), account: account, dataProtection: true) == errSecSuccess else { return }
        // Erst wenn die neue Kopie lesbar ist, den alten Eintrag ausräumen,
        // und zwar nur im klassischen Schlüsselbund.
        let check = query(account: account, dataProtection: true, returnData: true)
        var copied: AnyObject?
        guard SecItemCopyMatching(check as CFDictionary, &copied) == errSecSuccess,
              let data = copied as? Data, String(data: data, encoding: .utf8) == value else { return }
        SecItemDelete(query(account: account, dataProtection: false) as CFDictionary)
    }
}

extension KeychainStore {
    /// Enable Banking: Application ID + privater PEM-Schlüssel
    /// (ausschließlich Keychain, nie Source/Logs).
    static let enableBankingCredentialsService = "de.klabautter.FinanceTracker.enablebanking"

    static var enableBanking: KeychainStore {
        KeychainStore(service: enableBankingCredentialsService)
    }

    /// Synchronisierter Schlüsselbund für Enable-Banking-Zugangsdaten
    /// (optional über iCloud-Schlüsselbund zwischen Mac und iPhone geteilt).
    static let enableBankingSyncService = "de.klabautter.FinanceTracker.enablebanking.sync"

    static var enableBankingSync: KeychainStore {
        KeychainStore(service: enableBankingSyncService, synchronizable: true)
    }

    /// Synchronisierter E2EE-Hauptschlüssel für iCloud-Sync (256-Bit AES-GCM,
    /// verlässt niemals den iCloud-Schlüsselbund).
    static let syncMasterKeyService = "de.klabautter.FinanceTracker.sync"

    static var syncMasterKey: KeychainStore {
        KeychainStore(service: syncMasterKeyService, synchronizable: true)
    }
}
