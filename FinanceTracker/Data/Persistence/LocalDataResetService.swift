import Foundation

/// Löscht alle lokalen Finanzdaten: die ganze Datenbank in einem
/// Schreibvorgang, dazu die Belegdateien und das Protokoll der
/// Zahlungserfassung. Scheitert das Löschen der Datenbank, sind Zeilen und
/// Dateien vollständig erhalten; ein neuer Versuch läuft immer durch.
///
/// Der Bank-Schlüssel im Schlüsselbund bleibt (eigene Aktion unter Konten).
struct LocalDataResetService: Sendable {
    typealias Dependencies = any HasBackupRestoreService & HasChangeTracker & HasTransactionAttachmentRepository & HasWalletCaptureStore

    let dependencies: Dependencies

    func wipe(attachmentsDirectory: URL? = nil) async throws {
        try await AttachmentCleanup.removingFiles(
            of: dependencies.transactionAttachmentRepository.allAttachments(),
            baseDirectory: attachmentsDirectory ?? dependencies.attachmentsDirectory
        ) {
            try await dependencies.backupRestoreService.deleteAllData()
        }
        await dependencies.changeTracker.markChanged()
        try await dependencies.walletCaptureStore.deleteAll()
    }
}
