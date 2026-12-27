import Foundation
import os

enum CloudSyncEngineError: Error, Equatable, Sendable {
    case unavailable(String)
}

/// Vollständige, Ende-zu-Ende-verschlüsselte Zwei-Wege-Sync-Pipeline:
///
/// 1. Prüft Verfügbarkeit & lädt den 256-Bit-Hauptschlüssel aus dem
///    iCloud-Schlüsselbund (ohne jemals bei Lesefehlern einen neuen zu erzeugen).
/// 2. Holt verschlüsselte Änderungen vom Transport, entschlüsselt sie lokal
///    und übernimmt Gewinner nach deterministischem Last-Write-Wins.
/// 3. Bildet den Diff des lokalen Bestands gegen das SHA-256-Manifest
///    (`SyncStateStore`), verschlüsselt neue/geänderte Datensätze (inkl.
///    Belegdateien) und sendet sie zusammen mit Löschungen.
/// 4. Löst eventuelle Server-Konflikte sofort auf und aktualisiert das Manifest.
actor CloudSyncEngine {
    private static let logger = Logger(subsystem: "de.klabautter.FinanceTracker", category: "cloud-sync")

    private let changeTracker: DataChangeTracker
    private let transactionRepository: any TransactionRepository
    private let splitRepository: any TransactionSplitRepository
    private let sharedExpenseShareRepository: any SharedExpenseShareRepository
    private let mapper: SyncRecordMapper
    private let stateStore: SyncStateStore
    private let keyStore: any SyncKeyStoring
    private let transport: any CloudSyncTransporting
    private let onRemoteDataApplied: (@Sendable () -> Void)?

    init(
        dependencies: any HasAccountRepository & HasBudgetRepository & HasCategoryRepository & HasConnectionRepository & HasImportBatchRepository & HasMerchantRepository & HasRecurringCommitmentRepository & HasRuleRepository & HasSharedExpenseShareRepository & HasTagRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionCollectionOverrideRepository & HasTransactionCollectionRepository & HasTransactionRepository & HasTransactionSplitRepository & HasChangeTracker & HasPreferences,
        stateStore: SyncStateStore,
        keyStore: any SyncKeyStoring,
        transport: any CloudSyncTransporting,
        attachmentsDirectoryURL: URL? = nil,
        onRemoteDataApplied: (@Sendable () -> Void)? = nil
    ) {
        self.changeTracker = dependencies.changeTracker
        self.transactionRepository = dependencies.transactionRepository
        self.splitRepository = dependencies.transactionSplitRepository
        self.sharedExpenseShareRepository = dependencies.sharedExpenseShareRepository
        self.mapper = SyncRecordMapper(
            dependencies: dependencies,
            attachmentsDirectoryURL: attachmentsDirectoryURL
        )
        self.stateStore = stateStore
        self.keyStore = keyStore
        self.transport = transport
        self.onRemoteDataApplied = onRemoteDataApplied
    }

    func synchronize(now: Date = Date()) async throws -> SyncSummary {
        if case .unavailable(let reason) = await transport.checkAvailability() {
            throw CloudSyncEngineError.unavailable(reason)
        }

        let masterKey = try keyStore.readMasterKey()
        do {
            return try await fetchAndMerge(masterKey: masterKey, now: now)
        } catch is CloudSyncRemoteStoreReset {
            return try await fetchAndMerge(masterKey: masterKey, now: now)
        }
    }

    /// 1. Remote-Änderungen holen und gegen den lokalen Bestand abgleichen.
    private func fetchAndMerge(masterKey storedKey: Data?, now: Date) async throws -> SyncSummary {
        do {
            let fetched = try await transport.fetchChanges()
            let masterKey = if let storedKey { storedKey } else { try await createMasterKey(for: fetched) }
            return try await merge(fetched, masterKey: masterKey, now: now)
        } catch {
            // Nach `confirmFetchedChanges` kostet das nur eine neue Engine.
            await transport.discardFetchedChanges()
            throw error
        }
    }

    /// Legt den Schlüssel nur an, wenn es in iCloud noch nichts gibt. Liegen
    /// dort schon Daten, gehören sie zu einem Schlüssel, der über den
    /// iCloud-Schlüsselbund noch unterwegs ist: Ein zweiter machte sie
    /// unlesbar.
    private func createMasterKey(for fetched: CloudSyncFetchResult) async throws -> Data {
        guard fetched.savedRecords.isEmpty, fetched.unreadableRecordCount == 0,
              await stateStore.load().syncedHashes.isEmpty else {
            throw SyncKeyStoreError.notYetReceived
        }
        return try keyStore.loadOrCreateMasterKey()
    }

    /// Gelöscht wurde der Datensatz hier, wenn auch seine Buchung noch da ist
    /// oder selbst hier gelöscht wurde. Fehlt die Buchung aus einem anderen
    /// Grund (in iCloud unlesbar), hat ihn nur das Aufräumen beim Start
    /// entfernt: Er muss wiederkommen, statt überall gelöscht zu werden.
    private static func wasDeletedHere(
        _ recordID: SyncRecordID,
        transactionID: UUID?,
        local: [SyncRecordID: SyncLocalRecord],
        syncedHashes: [String: String]
    ) -> Bool {
        guard recordID != .plannedSpending else { return false }
        guard recordID.entityKind.belongsToTransaction else { return true }
        guard let transactionID else { return false }
        let parent = SyncRecordID(entityKind: .transaction, entityKey: transactionID.uuidString.lowercased())
        return local[parent] != nil || syncedHashes[parent.recordName] != nil
    }

    /// Entschlüsselt die geholten Datensätze. Einzelne unlesbare (beschädigt
    /// oder aus einer neueren App-Version) kommen in `unreadable`, damit sie
    /// den übrigen Abgleich nicht stilllegen.
    private func decrypt(
        _ records: [EncryptedSyncRecord], masterKey: Data
    ) async throws -> (readable: [(SyncRecordID, SyncRecordMapper.DecryptedRecord)], unreadable: Set<SyncRecordID>) {
        var readable: [(SyncRecordID, SyncRecordMapper.DecryptedRecord)] = []
        var unreadable = Set<SyncRecordID>()
        var decryptionError: SyncEncryptionError?
        for record in records.sorted(by: { $0.recordID < $1.recordID }) {
            do {
                readable.append((record.recordID, try mapper.decrypt(record, masterKey: masterKey)))
            } catch let error as SyncEncryptionError where error != .invalidKeyLength {
                if error == .decryptionFailed { decryptionError = error }
                unreadable.insert(record.recordID)
            } catch is DecodingError {
                unreadable.insert(record.recordID)
            }
        }
        if readable.isEmpty, let decryptionError {
            // Nichts lässt sich öffnen: Das spricht für einen falschen
            // Schlüssel. War es nur ein beschädigter Datensatz, zeigt das der
            // nächste Lauf, der deshalb den ganzen Bestand holt.
            try await stateStore.updateEngineState(nil)
            throw decryptionError
        }
        return (readable, unreadable)
    }

    private func merge(_ fetched: CloudSyncFetchResult, masterKey: Data, now: Date) async throws -> SyncSummary {
        // Erst nach dem Abruf laden: Er setzt das Manifest zurück, wenn das
        // iCloud-Konto gewechselt hat oder die Zone fehlt.
        var state = await stateStore.load()
        var summary = SyncSummary()
        let localBefore = try await mapper.captureLocalSnapshot(fallbackTimestamps: state.syncedTimestamps, syncedHashes: state.syncedHashes, now: now)

        var appliedRemoteIDs = Set<SyncRecordID>()
        // Unlesbare Datensätze werden gemeldet und weder eingespielt noch
        // überschrieben oder gelöscht.
        var (decryptedSaves, unreadableIDs) = try await decrypt(fetched.savedRecords, masterKey: masterKey)

        for (recordID, decrypted) in decryptedSaves {
            let local = localBefore[recordID]
            let lastHash = state.syncedHashes[recordID.recordName]
            if local == nil, lastHash == decrypted.contentHash, Self.wasDeletedHere(
                recordID, transactionID: SyncRecordMapper.transactionID(of: decrypted),
                local: localBefore, syncedHashes: state.syncedHashes
            ) {
                // Erneut geholt (auch der eigene Upload kommt zurück), dort
                // unverändert und hier gelöscht: Die Löschung geht unten
                // hinaus, statt rückgängig zu werden.
                continue
            }
            if SyncRecordMapper.remoteWins(
                remoteModifiedAt: decrypted.envelope.modifiedAt,
                remoteHash: decrypted.contentHash,
                local: local,
                lastSyncedHash: lastHash
            ) {
                do {
                    try await mapper.apply(
                        decrypted: decrypted,
                        localSnapshot: localBefore,
                        syncedHashes: state.syncedHashes
                    )
                } catch is DecodingError {
                    unreadableIDs.insert(recordID)
                    continue
                }
                state.syncedHashes[recordID.recordName] = decrypted.contentHash
                state.syncedTimestamps[recordID.recordName] = decrypted.envelope.modifiedAt
                appliedRemoteIDs.insert(recordID)
                summary.downloaded += 1
            } else if let local, local.contentHash == decrypted.contentHash {
                // Identischer Inhalt auf beiden Geräten: im Manifest festhalten,
                // damit der nächste Schritt den Datensatz nicht redundant hochlädt.
                state.syncedHashes[recordID.recordName] = local.contentHash
                state.syncedTimestamps[recordID.recordName] = max(local.modifiedAt, decrypted.envelope.modifiedAt)
            }
        }

        summary.unreadableRemoteRecords = fetched.unreadableRecordCount + unreadableIDs.count
        if !unreadableIDs.isEmpty {
            Self.logger.error("iCloud-Sync: \(unreadableIDs.count, privacy: .public) Datensätze unlesbar, nicht übernommen.")
        }

        var remotelyDeletedIDs = Set<SyncRecordID>()
        var openDeletions: [SyncRecordID] = []
        // Kind-Objekte vor Eltern-Objekten löschen (umgekehrte applyOrder).
        for deletedID in fetched.deletedRecordIDs.sorted(by: >) {
            guard !appliedRemoteIDs.contains(deletedID) else { continue }
            let local = localBefore[deletedID]
            let lastHash = state.syncedHashes[deletedID.recordName]
            // Nur löschen, wenn lokal seit dem letzten Sync nicht verändert wurde.
            if local == nil || local?.contentHash == lastHash {
                if local != nil { openDeletions.append(deletedID) }
                state.syncedHashes.removeValue(forKey: deletedID.recordName)
                state.syncedTimestamps.removeValue(forKey: deletedID.recordName)
                remotelyDeletedIDs.insert(deletedID)
            }
        }
        // Eine Kategorie geht erst nach ihren Unterkategorien, die in
        // derselben Liste später stehen können: wiederholen, solange etwas
        // wegfällt. Was dann noch bleibt, wird hier noch gebraucht (Händler
        // mit Verweisen, Kategorie mit eigener Unterkategorie). Es fehlt im
        // Manifest und wird im selben Lauf erneut hochgeladen: Das andere
        // Gerät erhält es zurück, beide Stände sind danach gleich.
        var removedAny = true
        while removedAny, !openDeletions.isEmpty {
            removedAny = false
            var kept: [SyncRecordID] = []
            for deletedID in openDeletions {
                if try await mapper.applyDeletion(recordID: deletedID) {
                    summary.deletedLocally += 1
                    removedAny = true
                } else {
                    kept.append(deletedID)
                }
            }
            openDeletions = kept
        }

        // Zwischenstand nach dem Einspielen entfernter Änderungen sofort sichern,
        // damit bei einem späteren Upload-Fehler nichts vergessen oder doppelt
        // hochgeladen wird und die UI die neuen Daten sofort sieht.
        if !fetched.savedRecords.isEmpty || !fetched.deletedRecordIDs.isEmpty {
            try await stateStore.updateManifest(
                syncedHashes: state.syncedHashes,
                syncedTimestamps: state.syncedTimestamps,
                lastSyncedAt: nil
            )
        }
        try await transport.confirmFetchedChanges(complete: unreadableIDs.isEmpty)
        if !fetched.savedRecords.isEmpty || !fetched.deletedRecordIDs.isEmpty {
            if summary.downloaded > 0 {
                // Mac-Bankabruf vs. iPhone-Wallet-Kurzbefehl: Falls beide Geräte
                // dieselbe Zahlung vor dem Sync erfasst haben, vor dem Upload
                // zusammenführen, damit beide Geräte danach sauber bleiben.
                _ = try await ReconcileWalletPayments(
                    transactionRepository: transactionRepository,
                    splitRepository: splitRepository,
                    sharedExpenseShareRepository: sharedExpenseShareRepository
                ).run()
            }
            if summary.downloaded > 0 || summary.deletedLocally > 0 {
                onRemoteDataApplied?()
            }
        }

        // 2. Lokalen Stand erneut erfassen und Diff zum Manifest berechnen.
        let revisionBefore = await changeTracker.revision
        let localAfterMerge = try await mapper.captureLocalSnapshot(fallbackTimestamps: state.syncedTimestamps, syncedHashes: state.syncedHashes, now: now)
        let revisionAfter = await changeTracker.revision
        var toUpload: [EncryptedSyncRecord] = []
        var uploadedRecordHashes: [String: (hash: String, modifiedAt: Date)] = [:]

        for recordID in localAfterMerge.keys.sorted() where !unreadableIDs.contains(recordID) {
            guard let local = localAfterMerge[recordID] else { continue }
            if state.syncedHashes[recordID.recordName] != local.contentHash {
                let encrypted = try mapper.encrypt(local, masterKey: masterKey, now: now)
                toUpload.append(encrypted)
                uploadedRecordHashes[recordID.recordName] = (local.contentHash, encrypted.modifiedAt)
            }
        }

        let toDelete = Self.remoteDeletionCandidates(
            syncedRecordNames: Set(state.syncedHashes.keys),
            snapshotRecordIDs: Set(localAfterMerge.keys),
            remotelyDeletedIDs: remotelyDeletedIDs,
            revisionBefore: revisionBefore,
            revisionAfter: revisionAfter
        ).filter { !unreadableIDs.contains($0) }

        // 3. Änderungen verschlüsselt hochladen.
        if !toUpload.isEmpty || !toDelete.isEmpty {
            let pushResult = try await transport.push(saves: toUpload, deletions: toDelete)
            for savedID in pushResult.savedRecordIDs {
                if let meta = uploadedRecordHashes[savedID.recordName] {
                    state.syncedHashes[savedID.recordName] = meta.hash
                    state.syncedTimestamps[savedID.recordName] = meta.modifiedAt
                }
                summary.uploaded += 1
            }
            for deletedID in pushResult.deletedRecordIDs {
                state.syncedHashes.removeValue(forKey: deletedID.recordName)
                state.syncedTimestamps.removeValue(forKey: deletedID.recordName)
                summary.deletedRemotely += 1
            }

            // 4. Konflikte auflösen (Server hat zwischenzeitlich geändert).
            if !pushResult.serverConflicts.isEmpty {
                var reuploads: [EncryptedSyncRecord] = []
                var appliedRemoteConflicts = false
                for conflict in pushResult.serverConflicts.sorted(by: { $0.recordID < $1.recordID }) {
                    let decrypted = try mapper.decrypt(conflict, masterKey: masterKey)
                    let local = localAfterMerge[conflict.recordID]
                    if let local, local.contentHash == decrypted.contentHash {
                        // Inhalt bereits identisch (z. B. fehlender Change-Tag nach Update):
                        // im Manifest festhalten, ohne redundant neu hochzuladen.
                        state.syncedHashes[conflict.recordID.recordName] = local.contentHash
                        state.syncedTimestamps[conflict.recordID.recordName] = max(local.modifiedAt, decrypted.envelope.modifiedAt)
                    } else if SyncRecordMapper.remoteWins(
                        remoteModifiedAt: decrypted.envelope.modifiedAt,
                        remoteHash: decrypted.contentHash,
                        local: local,
                        lastSyncedHash: state.syncedHashes[conflict.recordID.recordName]
                    ) {
                        try await mapper.apply(
                            decrypted: decrypted,
                            localSnapshot: localAfterMerge,
                            syncedHashes: state.syncedHashes
                        )
                        state.syncedHashes[conflict.recordID.recordName] = decrypted.contentHash
                        state.syncedTimestamps[conflict.recordID.recordName] = decrypted.envelope.modifiedAt
                        summary.downloaded += 1
                        appliedRemoteConflicts = true
                    } else if let local {
                        let encrypted = try mapper.encrypt(local, masterKey: masterKey, now: now)
                        reuploads.append(encrypted)
                        uploadedRecordHashes[conflict.recordID.recordName] = (local.contentHash, encrypted.modifiedAt)
                    }
                }
                if appliedRemoteConflicts {
                    onRemoteDataApplied?()
                }
                if !reuploads.isEmpty {
                    // Bisherige Erfolge sichern, bevor Konflikt-Gewinner neu gesendet werden.
                    try await stateStore.updateManifest(
                        syncedHashes: state.syncedHashes,
                        syncedTimestamps: state.syncedTimestamps,
                        lastSyncedAt: nil
                    )
                    let retry = try await transport.push(saves: reuploads, deletions: [])
                    for savedID in retry.savedRecordIDs {
                        if let meta = uploadedRecordHashes[savedID.recordName] {
                            state.syncedHashes[savedID.recordName] = meta.hash
                            state.syncedTimestamps[savedID.recordName] = meta.modifiedAt
                        }
                        summary.uploaded += 1
                    }
                }
            }
        }

        try await stateStore.updateManifest(
            syncedHashes: state.syncedHashes,
            syncedTimestamps: state.syncedTimestamps,
            lastSyncedAt: now
        )
        Self.logger.info(
            "iCloud-Sync abgeschlossen: hoch=\(summary.uploaded, privacy: .public), runter=\(summary.downloaded, privacy: .public), lokalGeloescht=\(summary.deletedLocally, privacy: .public), remoteGeloescht=\(summary.deletedRemotely, privacy: .public)"
        )
        return summary
    }

    /// Offset-paged snapshots are not consistent if local mutations occurred.
    /// A later stable cycle will process genuine deletions; never delete from
    /// an incomplete snapshot in the meantime.
    static func remoteDeletionCandidates(
        syncedRecordNames: Set<String>,
        snapshotRecordIDs: Set<SyncRecordID>,
        remotelyDeletedIDs: Set<SyncRecordID>,
        revisionBefore: Int,
        revisionAfter: Int
    ) -> [SyncRecordID] {
        guard revisionBefore == revisionAfter else { return [] }
        return syncedRecordNames.compactMap(SyncRecordID.init(recordName:))
            .filter { !snapshotRecordIDs.contains($0) && !remotelyDeletedIDs.contains($0) }
            .sorted()
    }
}
