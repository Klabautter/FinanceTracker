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

    private let stateStore: SyncStateStore
    private let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)

    private var engine: CKSyncEngine?

    // Kurzlebiger Puffer für den laufenden Fetch-/Push-Schritt.
    private var pendingSavesByID: [CKRecord.ID: EncryptedSyncRecord] = [:]
    private var fetchedSaves: [EncryptedSyncRecord] = []
    private var fetchedDeletions: [SyncRecordID] = []
    private var pushedSavedIDs: [SyncRecordID] = []
    private var pushedDeletedIDs: [SyncRecordID] = []
    private var pushedConflicts: [EncryptedSyncRecord] = []
    private var tempAssetURLs: [URL] = []
    private var zoneCreated = false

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
            try? await stateStore.updateEngineState(nil)
            engine = nil
            zoneCreated = false
            return try await performFetchChanges()
        }
    }

    private func performFetchChanges() async throws -> CloudSyncFetchResult {
        try await ensureZone()
        let engine = try await ensureEngine()
        fetchedSaves = []
        fetchedDeletions = []

        try await engine.fetchChanges(CKSyncEngine.FetchChangesOptions(scope: .all))

        let result = CloudSyncFetchResult(
            savedRecords: fetchedSaves,
            deletedRecordIDs: fetchedDeletions
        )
        fetchedSaves = []
        fetchedDeletions = []
        return result
    }

    func push(
        saves: [EncryptedSyncRecord],
        deletions: [SyncRecordID]
    ) async throws -> CloudSyncPushResult {
        guard !saves.isEmpty || !deletions.isEmpty else {
            return CloudSyncPushResult(savedRecordIDs: [], deletedRecordIDs: [], serverConflicts: [])
        }
        try await ensureZone()
        let engine = try await ensureEngine()

        pushedSavedIDs = []
        pushedDeletedIDs = []
        pushedConflicts = []
        pendingSavesByID = [:]
        cleanupTempAssets()

        // Verwaiste Pending-Changes aus früheren Läufen entfernen, bevor wir
        // den aktuellen Batch einreihen (sonst fehlen sie in `pendingSavesByID`).
        let stalePending = engine.state.pendingRecordZoneChanges
        if !stalePending.isEmpty {
            engine.state.remove(pendingRecordZoneChanges: stalePending)
        }

        var changes: [CKSyncEngine.PendingRecordZoneChange] = []
        for record in saves {
            let ckID = CKRecord.ID(recordName: record.recordID.recordName, zoneID: zoneID)
            pendingSavesByID[ckID] = record
            changes.append(.saveRecord(ckID))
        }
        for deleted in deletions {
            let ckID = CKRecord.ID(recordName: deleted.recordName, zoneID: zoneID)
            changes.append(.deleteRecord(ckID))
        }

        engine.state.add(pendingRecordZoneChanges: changes)
        try await engine.sendChanges(CKSyncEngine.SendChangesOptions(scope: .zoneIDs([zoneID])))

        cleanupTempAssets()
        pendingSavesByID = [:]

        return CloudSyncPushResult(
            savedRecordIDs: pushedSavedIDs,
            deletedRecordIDs: pushedDeletedIDs,
            serverConflicts: pushedConflicts
        )
    }

    func stop() async {
        cleanupTempAssets()
        engine = nil
        pendingSavesByID = [:]
        zoneCreated = false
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

    private func ensureZone() async throws {
        guard !zoneCreated else { return }
        let database = CKContainer(identifier: Self.containerIdentifier).privateCloudDatabase
        let zone = CKRecordZone(zoneID: zoneID)
        _ = try await database.save(zone)
        zoneCreated = true
    }

    private static func requiresTokenReset(_ error: CKError) -> Bool {
        switch error.code {
        case .changeTokenExpired, .zoneNotFound, .userDeletedZone:
            true
        default:
            false
        }
    }

    private func cleanupTempAssets() {
        for url in tempAssetURLs {
            try? FileManager.default.removeItem(at: url)
        }
        tempAssetURLs = []
    }

    // MARK: - CKSyncEngineDelegate

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let update):
            if let data = try? JSONEncoder().encode(update.stateSerialization) {
                try? await stateStore.updateEngineState(data)
            }

        case .fetchedRecordZoneChanges(let changes):
            var savedFields: [String: Data] = [:]
            var deletedFieldNames: [String] = []
            for modification in changes.modifications {
                guard modification.record.recordID.zoneID == zoneID else { continue }
                savedFields[modification.record.recordID.recordName] = Self.encodeSystemFields(of: modification.record)
                if let parsed = Self.parseRecord(modification.record) {
                    fetchedSaves.append(parsed)
                }
            }
            for deletion in changes.deletions {
                guard deletion.recordID.zoneID == zoneID else { continue }
                deletedFieldNames.append(deletion.recordID.recordName)
                if let parsed = SyncRecordID(recordName: deletion.recordID.recordName) {
                    fetchedDeletions.append(parsed)
                }
            }
            try? await stateStore.updateRecordSystemFields(saved: savedFields, deleted: deletedFieldNames)

        case .sentRecordZoneChanges(let sent):
            var savedFields: [String: Data] = [:]
            var deletedFieldNames: [String] = []
            for saved in sent.savedRecords {
                savedFields[saved.recordID.recordName] = Self.encodeSystemFields(of: saved)
                if let id = SyncRecordID(recordName: saved.recordID.recordName) {
                    pushedSavedIDs.append(id)
                }
            }
            for deleted in sent.deletedRecordIDs {
                deletedFieldNames.append(deleted.recordName)
                if let id = SyncRecordID(recordName: deleted.recordName) {
                    pushedDeletedIDs.append(id)
                }
            }
            for failed in sent.failedRecordSaves {
                switch failed.error.code {
                case .serverRecordChanged:
                    if let serverRecord = failed.error.serverRecord {
                        savedFields[serverRecord.recordID.recordName] = Self.encodeSystemFields(of: serverRecord)
                        if let parsed = Self.parseRecord(serverRecord) {
                            pushedConflicts.append(parsed)
                        }
                    }
                case .unknownItem:
                    // Veralteter lokaler Change-Tag für einen serverseitig gelöschten Record.
                    deletedFieldNames.append(failed.record.recordID.recordName)
                case .zoneNotFound:
                    zoneCreated = false
                default:
                    Self.logger.error("CloudKit save failed: code=\(failed.error.code.rawValue, privacy: .public)")
                }
            }
            try? await stateStore.updateRecordSystemFields(saved: savedFields, deleted: deletedFieldNames)

        case .accountChange(let change):
            switch change.changeType {
            case .signOut, .switchAccounts:
                try? await stateStore.updateEngineState(nil)
                zoneCreated = false
            case .signIn:
                zoneCreated = false
            @unknown default:
                break
            }

        case .fetchedDatabaseChanges, .sentDatabaseChanges,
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
        let pendingChanges = syncEngine.state.pendingRecordZoneChanges.filter { change in
            context.options.scope.contains(change)
        }
        guard !pendingChanges.isEmpty else { return nil }

        let systemFieldsByName = await stateStore.load().recordSystemFields
        let batchChanges = Array(pendingChanges.prefix(200))
        // Verschlüsselte Temp-Dateien vor der `@Sendable`-Closure anlegen.
        var prepared: [CKRecord.ID: (record: EncryptedSyncRecord, assetURL: URL?, systemFields: Data?)] = [:]
        for change in batchChanges {
            guard case .saveRecord(let recordID) = change,
                  let encrypted = pendingSavesByID[recordID] else { continue }
            var assetURL: URL?
            if let assetData = encrypted.encryptedAttachmentData {
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ft-sync-\(UUID().uuidString).enc")
                if (try? assetData.write(to: tempURL, options: .atomic)) != nil {
                    tempAssetURLs.append(tempURL)
                    assetURL = tempURL
                }
            }
            prepared[recordID] = (encrypted, assetURL, systemFieldsByName[recordID.recordName])
        }
        let preparedSnapshot = prepared

        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: batchChanges) { recordID in
            guard let item = preparedSnapshot[recordID] else { return nil }
            let record = Self.makeRecord(recordID: recordID, systemFieldsData: item.systemFields)
            record[Field.entityKind] = item.record.recordID.entityKind.rawValue as CKRecordValue
            record[Field.formatVersion] = Int64(item.record.formatVersion) as CKRecordValue
            record[Field.modifiedAt] = item.record.modifiedAt as CKRecordValue
            record[Field.encryptedPayload] = item.record.encryptedPayload as CKRecordValue
            if let assetURL = item.assetURL {
                record[Field.encryptedAsset] = CKAsset(fileURL: assetURL)
            }
            return record
        }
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
        guard let ckError = error as? CKError else {
            return String(localized: "Synchronisation fehlgeschlagen. Bitte später erneut versuchen.")
        }
        switch ckError.code {
        case .networkUnavailable, .networkFailure:
            return String(localized: "Keine Verbindung zu iCloud. Bitte Internetverbindung prüfen.")
        case .notAuthenticated:
            return String(localized: "Bitte in den Systemeinstellungen bei iCloud anmelden.")
        case .quotaExceeded:
            return String(localized: "Dein iCloud-Speicher ist voll.")
        case .serviceUnavailable, .requestRateLimited, .zoneBusy:
            return String(localized: "iCloud ist vorübergehend ausgelastet. Bitte gleich erneut versuchen.")
        default:
            return String(localized: "iCloud-Synchronisation fehlgeschlagen (Code \(ckError.code.rawValue)). Bitte später erneut versuchen.")
        }
    }

    private static func parseRecord(_ record: CKRecord) -> EncryptedSyncRecord? {
        guard let recordID = SyncRecordID(recordName: record.recordID.recordName),
              let encryptedPayload = record[Field.encryptedPayload] as? Data else {
            return nil
        }
        let formatVersion = (record[Field.formatVersion] as? Int64).map(Int.init) ?? SyncRecordEnvelope.currentFormatVersion
        let modifiedAt = (record[Field.modifiedAt] as? Date) ?? record.modificationDate ?? Date(timeIntervalSince1970: 0)
        var attachmentData: Data?
        if let asset = record[Field.encryptedAsset] as? CKAsset,
           let fileURL = asset.fileURL {
            attachmentData = try? Data(contentsOf: fileURL)
        }
        return EncryptedSyncRecord(
            recordID: recordID,
            formatVersion: formatVersion,
            modifiedAt: modifiedAt,
            encryptedPayload: encryptedPayload,
            encryptedAttachmentData: attachmentData
        )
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
