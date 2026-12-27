import Foundation

enum SyncKeyStoreError: LocalizedError, Equatable, Sendable {
    case keychainUnavailable(Int32)
    case invalidStoredKey
    /// In iCloud liegen Daten, ihr Schlüssel ist hier noch nicht angekommen.
    case notYetReceived

    var errorDescription: String? {
        switch self {
        case .keychainUnavailable(let status):
            String(localized: "Der iCloud-Schlüsselbund ist derzeit nicht erreichbar (Fehler \(status)).")
        case .invalidStoredKey:
            String(localized: "Der gespeicherte Sync-Schlüssel im Schlüsselbund ist beschädigt.")
        case .notYetReceived:
            String(localized: "In iCloud liegen schon Daten, aber der Schlüssel dafür ist auf diesem Gerät noch nicht angekommen. Aktiviere den iCloud-Schlüsselbund auf beiden Geräten und versuche es in ein paar Minuten erneut.")
        }
    }
}

/// Abstraktion für den E2EE-Master-Key im iCloud-Schlüsselbund.
/// Wichtig: Bei einem Lese-Fehler darf niemals still ein neuer Schlüssel
/// erzeugt werden, da bestehende Cloud-Daten sonst unlesbar würden.
protocol SyncKeyStoring: Sendable {
    func readMasterKey() throws -> Data?
    func saveMasterKey(_ key: Data) throws
}

/// Ergebnis eines Fetch-Schritts vom Cloud-Transport.
struct CloudSyncFetchResult: Sendable {
    let savedRecords: [EncryptedSyncRecord]
    let deletedRecordIDs: [SyncRecordID]
    /// Datensätze, die der Transport nicht vollständig lesen konnte (z. B.
    /// Beleg ohne Datei). Sie fehlen in `savedRecords`, werden gezählt und
    /// dem Nutzer gemeldet; der Rest des Abgleichs läuft weiter.
    let unreadableRecordCount: Int

    init(savedRecords: [EncryptedSyncRecord], deletedRecordIDs: [SyncRecordID], unreadableRecordCount: Int = 0) {
        self.savedRecords = savedRecords
        self.deletedRecordIDs = deletedRecordIDs
        self.unreadableRecordCount = unreadableRecordCount
    }
}

/// Ergebnis eines Push-Schritts an den Cloud-Transport.
struct CloudSyncPushResult: Sendable {
    let savedRecordIDs: [SyncRecordID]
    let deletedRecordIDs: [SyncRecordID]
    /// Server-Datensätze bei Konflikten (`.serverRecordChanged`), die lokal
    /// entschlüsselt und nach Last-Write-Wins aufgelöst werden.
    let serverConflicts: [EncryptedSyncRecord]
}

/// Der entfernte Bestand wurde während des Abgleichs gelöscht. Das Manifest
/// gilt nicht mehr; der Abgleich beginnt von vorn und lädt alles hoch.
struct CloudSyncRemoteStoreReset: Error, Equatable {}

enum CloudSyncAvailability: Equatable, Sendable {
    case available
    case unavailable(String)
}

/// Transport-Abstraktion für den verschlüsselten Sync: in Produktion durch
/// Apples `CKSyncEngine` (CloudKit Private DB) implementiert, in Tests durch
/// ein reines In-Memory-Relay ohne Netzwerk oder Apple-ID.
protocol CloudSyncTransporting: Sendable {
    func checkAvailability() async -> CloudSyncAvailability
    func fetchChanges() async throws -> CloudSyncFetchResult
    /// Die zuletzt geholten Änderungen sind eingespielt und im Manifest
    /// vermerkt; erst jetzt darf der Transport sie als erledigt merken.
    /// `complete == false`: Einzelne waren nicht lesbar, der nächste Lauf
    /// holt den Stand deshalb noch einmal.
    func confirmFetchedChanges(complete: Bool) async throws
    /// Das Einspielen ist gescheitert: Der nächste Lauf holt sie erneut.
    func discardFetchedChanges() async
    /// Wirft `CloudSyncRemoteStoreReset`, wenn der entfernte Bestand fehlt.
    func push(
        saves: [EncryptedSyncRecord],
        deletions: [SyncRecordID]
    ) async throws -> CloudSyncPushResult
    func stop() async
}

extension CloudSyncTransporting {
    func confirmFetchedChanges(complete: Bool) async throws {}
    func discardFetchedChanges() async {}
}
