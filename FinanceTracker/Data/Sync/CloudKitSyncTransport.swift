import CloudKit
import Foundation
import os
#if os(macOS)
import Security
#endif

/// CloudKit-Transport auf Basis von Apples `CKSyncEngine` (Private Database).
///
/// Speichert ausschließlich clientseitig verschlüsselte Datensätze in einer
/// eigenen Zone (`FinanceTrackerEncryptedZone`). Prüft vor jedem CloudKit-
/// Zugriff, ob Entitlement und iCloud-Konto vorhanden sind, damit unsignierte
/// lokale Debug-Builds niemals mit einer ObjC-Exception abstürzen.
actor CloudKitSyncTransport: CloudSyncTransporting, CKSyncEngineDelegate {
    static let containerIdentifier = "iCloud.de.klabautter.FinanceTracker"
    static let zoneName = "FinanceTrackerEncryptedZone"
    static let recordType = "EncryptedEntity"

    private static let logger = Logger(subsystem: "de.klabautter.FinanceTracker", category: "cloud-sync")

    private enum Field {
        static let entityKind = "entityKind"
        static let formatVersion = "formatVersion"
        static let modifiedAt = "modifiedAt"
        static let encryptedPayload = "encryptedPayload"
        static let encryptedAsset = "encryptedAsset"
    }

    private static let maxBatchOperationCount = 200

    private let stateStore: SyncStateStore
    private let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)

    private var engine: CKSyncEngine?

    // Kurzlebiger Puffer für den laufenden Fetch-Schritt.
    private var fetchedSaves: [EncryptedSyncRecord] = []
    private var fetchedDeletions: [SyncRecordID] = []
    /// Datensätze dieses Fetch-Schritts, die sich nicht vollständig lesen
    /// ließen (Beleg-Asset fehlt/unlesbar, kein Zeitstempel). Werden
    /// gezählt und als Fehler gemeldet, nie still verworfen (Regel 18).
    private var fetchedUnreadableRecordNames: [String] = []
    /// Fortschritt des laufenden Fetch-Schritts. Gespeichert wird er erst mit
    /// `confirmFetchedChanges()`: Bricht der Lauf vor dem Einspielen ab,
    /// liefert CloudKit dieselben Änderungen beim nächsten Mal erneut.
    private var pendingEngineState: Data?
    private var pendingSavedFields: [String: Data] = [:]
    private var pendingDeletedFieldNames: Set<String> = []
    private var zoneCreated = false
    private var checkedPlannedSpending = false

    init(stateStore: SyncStateStore) {
        self.stateStore = stateStore
    }

    func checkAvailability() async -> CloudSyncAvailability {
        guard Self.hasCloudKitEntitlement() else {
            return .unavailable(String(localized: "iCloud-Sync benötigt eine signierte Version der App mit aktiviertem iCloud-Container."))
        }
        let container = CKContainer(identifier: Self.containerIdentifier)
        do {
            let status = try await container.accountStatus()
            switch status {
            case .available:
                return .available
            case .noAccount:
                return .unavailable(String(localized: "Auf diesem Gerät ist kein iCloud-Konto angemeldet."))
            case .restricted:
                return .unavailable(String(localized: "Der iCloud-Zugriff ist auf diesem Gerät eingeschränkt."))
            case .couldNotDetermine, .temporarilyUnavailable:
                return .unavailable(String(localized: "iCloud ist derzeit vorübergehend nicht erreichbar."))
            @unknown default:
                return .unavailable(String(localized: "Der iCloud-Status konnte nicht ermittelt werden."))
            }
        } catch {
            Self.logger.error("iCloud accountStatus fehlgeschlagen: \(String(reflecting: error), privacy: .private)")
            return .unavailable(String(localized: "iCloud ist derzeit nicht erreichbar."))
        }
    }

    func fetchChanges() async throws -> CloudSyncFetchResult {
        do {
            return try await performFetchChanges()
        } catch let error as CKError where Self.requiresTokenReset(error) {
            Self.logger.warning("CloudKit-Change-Token ungültig (Code \(error.code.rawValue, privacy: .public)); setze Sync-State zurück und lade neu.")
            await discardFetchedChanges()
            if Self.isMissingZone(error) {
                try await stateStore.reset()
            } else {
                try? await stateStore.updateEngineState(nil)
            }
            zoneCreated = false
            return try await performFetchChanges()
        }
    }

    func confirmFetchedChanges(complete: Bool) async throws {
        try await stateStore.updateRecordSystemFields(
            saved: pendingSavedFields,
            deleted: Array(pendingDeletedFieldNames)
        )
        guard complete else {
            await discardFetchedChanges()
            return
        }
        if let pendingEngineState { try await stateStore.updateEngineState(pendingEngineState) }
        clearPendingProgress()
    }

    func discardFetchedChanges() async {
        clearPendingProgress()
        // Die laufende Engine steht schon hinter den Änderungen; die nächste
        // beginnt wieder beim gespeicherten Stand.
        engine = nil
        checkedPlannedSpending = false
    }

    private func clearPendingProgress() {
        pendingEngineState = nil
        pendingSavedFields = [:]
        pendingDeletedFieldNames = []
    }

    private func performFetchChanges() async throws -> CloudSyncFetchResult {
        try await ensureZone()
        let engine = try await ensureEngine()
        fetchedSaves = []
        fetchedDeletions = []
        fetchedUnreadableRecordNames = []

        try await engine.fetchChanges(CKSyncEngine.FetchChangesOptions(scope: .zoneIDs([zoneID])))
        // Kontowechsel oder Zonenlöschung während des Abrufs.
        if try await ensureZone() {
            fetchedSaves = []
            fetchedDeletions = []
            fetchedUnreadableRecordNames = []
        }

        try await fetchPlannedSpendingIfNeeded()

        let unreadableCount = fetchedUnreadableRecordNames.count
        if unreadableCount > 0 {
            // Unlesbare Datensätze (z. B. Beleg ohne Datei) werden nicht
            // eingespielt, blockieren aber den übrigen Abgleich nicht: Ein
            // einzelner defekter Datensatz darf den Sync nicht dauerhaft
            // stilllegen. Change-Token verwerfen, damit der nächste Lauf sie
            // erneut lädt, statt sie dauerhaft zu überspringen. Der Token-Reset
            // muss gelingen, sonst gingen sie still verloren (Regel 18).
            try await stateStore.updateEngineState(nil)
            pendingEngineState = nil
            self.engine = nil
            Self.logger.error("CloudKit: \(unreadableCount, privacy: .public) Datensätze unlesbar, nicht übernommen.")
        }

        let result = CloudSyncFetchResult(
            savedRecords: fetchedSaves,
            deletedRecordIDs: fetchedDeletions,
            unreadableRecordCount: unreadableCount
        )
        fetchedSaves = []
        fetchedDeletions = []
        fetchedUnreadableRecordNames = []
        return result
    }

    func push(
        saves: [EncryptedSyncRecord],
        deletions: [SyncRecordID]
    ) async throws -> CloudSyncPushResult {
        guard !saves.isEmpty || !deletions.isEmpty else {
            return CloudSyncPushResult(savedRecordIDs: [], deletedRecordIDs: [], serverConflicts: [])
        }
        // Leere neue Zone: Der Aufrufer kennt noch das alte Manifest.
        if try await ensureZone() { throw CloudSyncRemoteStoreReset() }

        let database = CKContainer(identifier: Self.containerIdentifier).privateCloudDatabase
        var savedRecordIDs: [SyncRecordID] = []
        var deletedRecordIDs: [SyncRecordID] = []
        var serverConflicts: [EncryptedSyncRecord] = []

        // Änderungen in Teilpaketen (<= 200) direkt über `modifyRecords(..., atomically: false)`
        // senden. Im Gegensatz zu `CKSyncEngine.sendChanges` bricht ein einzelner
        // `serverRecordChanged`-Konflikt (CKError.partialFailure / Code 2) niemals
        // die übrigen Datensätze oder Folgepakete ab.
        var saveOffset = 0
        var deleteOffset = 0
        while saveOffset < saves.count || deleteOffset < deletions.count {
            let saveCount = min(Self.maxBatchOperationCount, saves.count - saveOffset)
            let remainingCapacity = Self.maxBatchOperationCount - saveCount
            let deleteCount = min(remainingCapacity, deletions.count - deleteOffset)

            let saveSlice = Array(saves[saveOffset..<(saveOffset + saveCount)])
            let deleteSlice = Array(deletions[deleteOffset..<(deleteOffset + deleteCount)])
            saveOffset += saveCount
            deleteOffset += deleteCount

            let chunkResult = try await sendChunk(
                saves: saveSlice,
                deletions: deleteSlice,
                database: database,
                allowUnknownItemRetry: true
            )
            savedRecordIDs.append(contentsOf: chunkResult.savedRecordIDs)
            deletedRecordIDs.append(contentsOf: chunkResult.deletedRecordIDs)
            serverConflicts.append(contentsOf: chunkResult.serverConflicts)
        }

        return CloudSyncPushResult(
            savedRecordIDs: savedRecordIDs,
            deletedRecordIDs: deletedRecordIDs,
            serverConflicts: serverConflicts
        )
    }

    /// Teilt ein Paket nach der Gesamtzahl seiner Vorgänge. Ab zwei Vorgängen
    /// sind beide Hälften kleiner als das Paket, gleich wie es gemischt ist.
    static func halves(
        saves: [EncryptedSyncRecord], deletions: [SyncRecordID]
    ) -> (left: (saves: [EncryptedSyncRecord], deletions: [SyncRecordID]),
          right: (saves: [EncryptedSyncRecord], deletions: [SyncRecordID])) {
        let half = (saves.count + deletions.count) / 2
        let leftSaves = saves.prefix(half)
        let leftDeletions = deletions.prefix(half - leftSaves.count)
        return (
            (Array(leftSaves), Array(leftDeletions)),
            (Array(saves.dropFirst(leftSaves.count)), Array(deletions.dropFirst(leftDeletions.count)))
        )
    }

    private func sendChunk(
        saves: [EncryptedSyncRecord],
        deletions: [SyncRecordID],
        database: CKDatabase,
        allowUnknownItemRetry: Bool
    ) async throws -> CloudSyncPushResult {
        guard !saves.isEmpty || !deletions.isEmpty else {
            return CloudSyncPushResult(savedRecordIDs: [], deletedRecordIDs: [], serverConflicts: [])
        }

        let systemFieldsByName = await stateStore.load().recordSystemFields
        var tempURLs: [URL] = []
        defer {
            for url in tempURLs {
                try? FileManager.default.removeItem(at: url)
            }
        }

        var recordsToSave: [CKRecord] = []
        var savesByRecordID: [CKRecord.ID: EncryptedSyncRecord] = [:]
        recordsToSave.reserveCapacity(saves.count)
        for item in saves {
            let recordID = CKRecord.ID(recordName: item.recordID.recordName, zoneID: zoneID)
            let record = Self.makeRecord(
                recordID: recordID,
                systemFieldsData: systemFieldsByName[item.recordID.recordName]
            )
            record[Field.entityKind] = item.recordID.entityKind.rawValue as CKRecordValue
            record[Field.formatVersion] = Int64(item.formatVersion) as CKRecordValue
            record[Field.modifiedAt] = item.modifiedAt as CKRecordValue
            record[Field.encryptedPayload] = item.encryptedPayload as CKRecordValue
            if let assetData = item.encryptedAttachmentData {
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ft-sync-\(UUID().uuidString).enc")
                try assetData.write(to: tempURL, options: .atomic)
                tempURLs.append(tempURL)
                record[Field.encryptedAsset] = CKAsset(fileURL: tempURL)
            }
            recordsToSave.append(record)
            savesByRecordID[recordID] = item
        }

        let recordIDsToDelete = deletions.map {
            CKRecord.ID(recordName: $0.recordName, zoneID: zoneID)
        }

        let response: (saveResults: [CKRecord.ID: Result<CKRecord, Error>], deleteResults: [CKRecord.ID: Result<Void, Error>])
        do {
            response = try await database.modifyRecords(
                saving: recordsToSave,
                deleting: recordIDsToDelete,
                savePolicy: .ifServerRecordUnchanged,
                atomically: false
            )
        } catch let error as CKError where error.code == .limitExceeded && (saves.count + deletions.count) > 1 {
            // Paket war zu groß (z. B. mit Anhängen): halbieren und getrennt senden.
            let halves = Self.halves(saves: saves, deletions: deletions)
            let left = try await sendChunk(
                saves: halves.left.saves,
                deletions: halves.left.deletions,
                database: database,
                allowUnknownItemRetry: allowUnknownItemRetry
            )
            let right = try await sendChunk(
                saves: halves.right.saves,
                deletions: halves.right.deletions,
                database: database,
                allowUnknownItemRetry: allowUnknownItemRetry
            )
            return CloudSyncPushResult(
                savedRecordIDs: left.savedRecordIDs + right.savedRecordIDs,
                deletedRecordIDs: left.deletedRecordIDs + right.deletedRecordIDs,
                serverConflicts: left.serverConflicts + right.serverConflicts
            )
        } catch let error as CKError where Self.isMissingZone(error) {
            zoneCreated = false
            throw CloudSyncRemoteStoreReset()
        }

        var savedRecordIDs: [SyncRecordID] = []
        var deletedRecordIDs: [SyncRecordID] = []
        var serverConflicts: [EncryptedSyncRecord] = []
        var savedSystemFields: [String: Data] = [:]
        var deletedSystemFieldNames: [String] = []
        var unknownItemRetries: [EncryptedSyncRecord] = []
        var fatalError: Error?

        for (ckID, result) in response.saveResults {
            switch result {
            case .success(let savedRecord):
                savedSystemFields[savedRecord.recordID.recordName] = Self.encodeSystemFields(of: savedRecord)
                if let id = SyncRecordID(recordName: savedRecord.recordID.recordName) {
                    savedRecordIDs.append(id)
                }
            case .failure(let error):
                if let ckError = error as? CKError {
                    switch ckError.code {
                    case .serverRecordChanged:
                        if let serverRecord = ckError.serverRecord {
                            savedSystemFields[serverRecord.recordID.recordName] = Self.encodeSystemFields(of: serverRecord)
                            do {
                                if let parsed = try Self.parseRecord(serverRecord) {
                                    serverConflicts.append(parsed)
                                }
                            } catch {
                                fatalError = fatalError ?? CloudKitSyncTransportError.unreadableRecords(count: 1)
                            }
                        } else {
                            // Server-Record nicht mitgeliefert: Change-Tag verwerfen.
                            deletedSystemFieldNames.append(ckID.recordName)
                        }
                    case .unknownItem:
                        // Lokaler Change-Tag veraltet (Record wurde serverseitig gelöscht).
                        deletedSystemFieldNames.append(ckID.recordName)
                        if allowUnknownItemRetry, let original = savesByRecordID[ckID] {
                            unknownItemRetries.append(original)
                        }
                    case .zoneNotFound, .userDeletedZone:
                        zoneCreated = false
                        fatalError = CloudSyncRemoteStoreReset()
                    default:
                        Self.logger.error("CloudKit save failed: code=\(ckError.code.rawValue, privacy: .public)")
                        fatalError = fatalError ?? ckError
                    }
                } else {
                    fatalError = fatalError ?? error
                }
            }
        }

        for (ckID, result) in response.deleteResults {
            switch result {
            case .success:
                deletedSystemFieldNames.append(ckID.recordName)
                if let id = SyncRecordID(recordName: ckID.recordName) {
                    deletedRecordIDs.append(id)
                }
            case .failure(let error):
                if let ckError = error as? CKError {
                    switch ckError.code {
                    case .unknownItem:
                        // Serverseitig bereits gelöscht -> als erfolgreich gelöscht werten.
                        deletedSystemFieldNames.append(ckID.recordName)
                        if let id = SyncRecordID(recordName: ckID.recordName) {
                            deletedRecordIDs.append(id)
                        }
                    case .zoneNotFound, .userDeletedZone:
                        zoneCreated = false
                        fatalError = CloudSyncRemoteStoreReset()
                    default:
                        Self.logger.error("CloudKit delete failed: code=\(ckError.code.rawValue, privacy: .public)")
                        fatalError = fatalError ?? ckError
                    }
                } else {
                    fatalError = fatalError ?? error
                }
            }
        }

        try? await stateStore.updateRecordSystemFields(
            saved: savedSystemFields,
            deleted: deletedSystemFieldNames
        )

        if let fatalError {
            throw fatalError
        }

        if !unknownItemRetries.isEmpty {
            let retried = try await sendChunk(
                saves: unknownItemRetries,
                deletions: [],
                database: database,
                allowUnknownItemRetry: false
            )
            savedRecordIDs.append(contentsOf: retried.savedRecordIDs)
            deletedRecordIDs.append(contentsOf: retried.deletedRecordIDs)
            serverConflicts.append(contentsOf: retried.serverConflicts)
        }

        return CloudSyncPushResult(
            savedRecordIDs: savedRecordIDs,
            deletedRecordIDs: deletedRecordIDs,
            serverConflicts: serverConflicts
        )
    }

    func stop() async {
        engine = nil
        zoneCreated = false
    }

    /// App-Versionen vor dem Planbetrag haben seinen Datensatz übersprungen,
    /// das Change-Token steht danach schon hinter ihm. Deshalb einmal je
    /// App-Start gezielt nachladen.
    private func fetchPlannedSpendingIfNeeded() async throws {
        guard !checkedPlannedSpending else { return }
        let name = SyncRecordID.plannedSpending.recordName
        if !fetchedSaves.contains(where: { $0.recordID == .plannedSpending }),
           !fetchedUnreadableRecordNames.contains(name) {
            let id = CKRecord.ID(recordName: name, zoneID: zoneID)
            let database = CKContainer(identifier: Self.containerIdentifier).privateCloudDatabase
            do {
                let record = try await database.record(for: id)
                pendingSavedFields[name] = Self.encodeSystemFields(of: record)
                if let parsed = try Self.parseRecord(record) { fetchedSaves.append(parsed) }
            } catch let error as CKError where error.code == .unknownItem {
                // Noch auf keinem Gerät festgelegt.
            } catch is RecordParseError {
                fetchedUnreadableRecordNames.append(name)
            }
        }
        checkedPlannedSpending = true
    }

    // MARK: - CKSyncEngine Lifecycle

    private func ensureEngine() async throws -> CKSyncEngine {
        if let engine { return engine }
        let container = CKContainer(identifier: Self.containerIdentifier)
        let savedState = await stateStore.load()
        let serialization: CKSyncEngine.State.Serialization? = savedState.engineStateData.flatMap {
            try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0)
        }
        var config = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase,
            stateSerialization: serialization,
            delegate: self
        )
        // Der Koordinator steuert den Sync explizit (Start, Debounce, Button);
        // automatische Hintergrundläufe von CKSyncEngine würden sonst gegen
        // die Puffer von fetchChanges()/push() laufen.
        config.automaticallySync = false
        let created = CKSyncEngine(config)
        self.engine = created
        return created
    }

    /// - Returns: `true`, wenn die Zone fehlte und neu angelegt wurde; der
    ///   gespeicherte Abgleichstand ist dann zurückgesetzt.
    @discardableResult
    private func ensureZone() async throws -> Bool {
        guard !zoneCreated else { return false }
        var isNew = false
        let database = CKContainer(identifier: Self.containerIdentifier).privateCloudDatabase
        do {
            _ = try await database.recordZone(for: zoneID)
        } catch let error as CKError where Self.isMissingZone(error) {
            // Neue oder gelöschte Zone: Dort liegt nichts, was das Manifest als
            // hochgeladen führt. Ohne Zurücksetzen bliebe sie leer und der
            // Abgleich meldete trotzdem Erfolg.
            try await stateStore.reset()
            clearPendingProgress()
            engine = nil
            _ = try await database.save(CKRecordZone(zoneID: zoneID))
            isNew = true
        }
        zoneCreated = true
        return isNew
    }

    private static func isMissingZone(_ error: CKError) -> Bool {
        if error.code == .zoneNotFound || error.code == .userDeletedZone { return true }
        return error.partialErrorsByItemID?.values.contains { itemError in
            (itemError as? CKError).map(isMissingZone) ?? false
        } ?? false
    }

    static func requiresTokenReset(_ error: CKError) -> Bool {
        switch error.code {
        case .changeTokenExpired, .zoneNotFound, .userDeletedZone:
            return true
        case .partialFailure:
            if let partials = error.partialErrorsByItemID?.values {
                return partials.contains { itemError in
                    guard let ckItem = itemError as? CKError else { return false }
                    return requiresTokenReset(ckItem)
                }
            }
            return false
        default:
            return false
        }
    }

    // MARK: - CKSyncEngineDelegate

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let update):
            if let data = try? JSONEncoder().encode(update.stateSerialization) {
                pendingEngineState = data
            }

        case .fetchedRecordZoneChanges(let changes):
            for modification in changes.modifications {
                guard modification.record.recordID.zoneID == zoneID else { continue }
                let name = modification.record.recordID.recordName
                pendingSavedFields[name] = Self.encodeSystemFields(of: modification.record)
                pendingDeletedFieldNames.remove(name)
                do {
                    if let parsed = try Self.parseRecord(modification.record) {
                        fetchedSaves.append(parsed)
                    }
                } catch {
                    fetchedUnreadableRecordNames.append(modification.record.recordID.recordName)
                }
            }
            for deletion in changes.deletions {
                guard deletion.recordID.zoneID == zoneID else { continue }
                pendingSavedFields.removeValue(forKey: deletion.recordID.recordName)
                pendingDeletedFieldNames.insert(deletion.recordID.recordName)
                if let parsed = SyncRecordID(recordName: deletion.recordID.recordName) {
                    fetchedDeletions.append(parsed)
                }
            }

        case .accountChange(let change):
            switch change.changeType {
            case .signOut, .switchAccounts:
                // Das neue Konto kennt keinen der bisher gesendeten Datensätze:
                // alles vergessen, damit der Bestand dort vollständig ankommt.
                try? await stateStore.reset()
                zoneCreated = false
            case .signIn:
                zoneCreated = false
            @unknown default:
                break
            }

        case .fetchedDatabaseChanges(let changes):
            if changes.deletions.contains(where: { $0.zoneID == zoneID }) { zoneCreated = false }

        case .sentDatabaseChanges, .sentRecordZoneChanges,
             .willFetchChanges, .willFetchRecordZoneChanges,
             .didFetchRecordZoneChanges, .didFetchChanges,
             .willSendChanges, .didSendChanges:
            break

        @unknown default:
            break
        }
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        // Uploads laufen deterministisch in Teilpaketen über `database.modifyRecords`.
        nil
    }

    private static func encodeSystemFields(of record: CKRecord) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    private static func makeRecord(recordID: CKRecord.ID, systemFieldsData: Data?) -> CKRecord {
        if let systemFieldsData,
           let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: systemFieldsData) {
            unarchiver.requiresSecureCoding = true
            defer { unarchiver.finishDecoding() }
            if let restored = CKRecord(coder: unarchiver),
               restored.recordID == recordID,
               restored.recordType == Self.recordType {
                return restored
            }
        }
        return CKRecord(recordType: Self.recordType, recordID: recordID)
    }

    static func userFacingErrorMessage(for error: Error) -> String {
        if let transportError = error as? CloudKitSyncTransportError,
           let message = transportError.errorDescription {
            return message
        }
        guard let ckError = error as? CKError else {
            return String(localized: "Synchronisation fehlgeschlagen. Bitte später erneut versuchen.")
        }
        let effectiveError = unwrapPartialFailure(ckError)
        switch effectiveError.code {
        case .networkUnavailable, .networkFailure:
            return String(localized: "Keine Verbindung zu iCloud. Bitte Internetverbindung prüfen.")
        case .notAuthenticated:
            return String(localized: "Bitte in den Systemeinstellungen bei iCloud anmelden.")
        case .quotaExceeded:
            return String(localized: "Dein iCloud-Speicher ist voll.")
        case .serviceUnavailable, .requestRateLimited, .zoneBusy:
            return String(localized: "iCloud ist vorübergehend ausgelastet. Bitte gleich erneut versuchen.")
        default:
            return String(localized: "iCloud-Synchronisation fehlgeschlagen (Code \(effectiveError.code.rawValue)). Bitte später erneut versuchen.")
        }
    }

    private static func unwrapPartialFailure(_ error: CKError) -> CKError {
        guard error.code == .partialFailure,
              let partials = error.partialErrorsByItemID?.values else {
            return error
        }
        for item in partials {
            if let ckItem = item as? CKError, ckItem.code != .batchRequestFailed {
                return unwrapPartialFailure(ckItem)
            }
        }
        return error
    }

    /// Liest einen CloudKit-Datensatz. `nil` = kein Datensatz dieser App
    /// (fremder Name oder ohne Nutzlast). Wirft, wenn ein eigener Datensatz
    /// unvollständig ist: Ein Beleg-Asset, das nicht lesbar ist, wird nicht
    /// zu `nil` (sonst käme die Beleg-Metadaten ohne Datei an), und ein
    /// fehlender Zeitstempel wird nicht zu 1970.
    static func parseRecord(_ record: CKRecord) throws -> EncryptedSyncRecord? {
        guard let recordID = SyncRecordID(recordName: record.recordID.recordName),
              let encryptedPayload = record[Field.encryptedPayload] as? Data else {
            return nil
        }
        let formatVersion = (record[Field.formatVersion] as? Int64).map(Int.init) ?? SyncRecordEnvelope.currentFormatVersion
        guard let modifiedAt = (record[Field.modifiedAt] as? Date) ?? record.modificationDate else {
            throw RecordParseError.missingModifiedAt
        }
        var attachmentData: Data?
        if let assetValue = record[Field.encryptedAsset] {
            guard let asset = assetValue as? CKAsset, let fileURL = asset.fileURL else {
                throw RecordParseError.unreadableAsset
            }
            do {
                attachmentData = try Data(contentsOf: fileURL)
            } catch {
                throw RecordParseError.unreadableAsset
            }
        }
        return EncryptedSyncRecord(
            recordID: recordID,
            formatVersion: formatVersion,
            modifiedAt: modifiedAt,
            encryptedPayload: encryptedPayload,
            encryptedAttachmentData: attachmentData
        )
    }

    enum RecordParseError: Error, Equatable {
        case unreadableAsset
        case missingModifiedAt
    }

    /// Prüft, ob der aktuelle Prozess den CloudKit-Container-Entitlement trägt.
    /// Verhindert harte ObjC-Exceptions bei unsignierten Debug-Builds.
    private static func hasCloudKitEntitlement() -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let key = "com.apple.developer.icloud-container-identifiers" as CFString
        guard let value = SecTaskCopyValueForEntitlement(task, key, nil) else { return false }
        if let containers = value as? [String] {
            return containers.contains(containerIdentifier)
        }
        return false
        #else
        #if targetEnvironment(simulator)
        return false
        #else
        return true
        #endif
        #endif
    }
}

/// Fehler des CloudKit-Transports, die der Nutzer sehen muss.
enum CloudKitSyncTransportError: LocalizedError, Equatable, Sendable {
    /// Datensätze (z. B. Belege), deren Inhalt nicht geladen werden konnte.
    case unreadableRecords(count: Int)

    var errorDescription: String? {
        switch self {
        case .unreadableRecords(let count):
            String(localized: "\(count) Datensätze aus iCloud waren unvollständig und wurden nicht übernommen. Der nächste Abgleich lädt sie erneut.")
        }
    }
}
