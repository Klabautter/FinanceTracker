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
        let engine = try await ensureEngine()
        fetchedSaves = []
        fetchedDeletions = []

        try await ensureZone(engine: engine)
        try await engine.fetchChanges(CKSyncEngine.FetchChangesOptions(scope: .zoneIDs([zoneID])))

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
        let engine = try await ensureEngine()
        try await ensureZone(engine: engine)

        pushedSavedIDs = []
        pushedDeletedIDs = []
        pushedConflicts = []
        pendingSavesByID = [:]
        cleanupTempAssets()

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
    }

    // MARK: - CKSyncEngine Lifecycle

    private func ensureEngine() async throws -> CKSyncEngine {
        if let engine { return engine }
        let container = CKContainer(identifier: Self.containerIdentifier)
        let savedState = await stateStore.load()
        let serialization: CKSyncEngine.State.Serialization? = savedState.engineStateData.flatMap {
            try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0)
        }
        let config = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase,
            stateSerialization: serialization,
            delegate: self
        )
        let created = CKSyncEngine(config)
        self.engine = created
        return created
    }

    private func ensureZone(engine: CKSyncEngine) async throws {
        guard !zoneCreated else { return }
        let zone = CKRecordZone(zoneID: zoneID)
        engine.state.add(pendingDatabaseChanges: [.saveZone(zone)])
        try await engine.sendChanges(CKSyncEngine.SendChangesOptions(scope: .all))
        zoneCreated = true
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
                var state = await stateStore.load()
                state.engineStateData = data
                try? await stateStore.save(state)
            }

        case .fetchedRecordZoneChanges(let changes):
            for modification in changes.modifications {
                if let parsed = Self.parseRecord(modification.record) {
                    fetchedSaves.append(parsed)
                }
            }
            for deletion in changes.deletions {
                if let parsed = SyncRecordID(recordName: deletion.recordID.recordName) {
                    fetchedDeletions.append(parsed)
                }
            }

        case .sentRecordZoneChanges(let sent):
            for saved in sent.savedRecords {
                if let id = SyncRecordID(recordName: saved.recordID.recordName) {
                    pushedSavedIDs.append(id)
                }
            }
            for deleted in sent.deletedRecordIDs {
                if let id = SyncRecordID(recordName: deleted.recordName) {
                    pushedDeletedIDs.append(id)
                }
            }
            for failed in sent.failedRecordSaves {
                switch failed.error.code {
                case .serverRecordChanged:
                    if let serverRecord = failed.error.serverRecord,
                       let parsed = Self.parseRecord(serverRecord) {
                        pushedConflicts.append(parsed)
                    }
                case .zoneNotFound:
                    zoneCreated = false
                    syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
                default:
                    Self.logger.error("CloudKit save failed: \(failed.error.code.rawValue, privacy: .public)")
                }
            }

        case .accountChange(let change):
            switch change.changeType {
            case .signOut, .switchAccounts:
                var state = await stateStore.load()
                state.engineStateData = nil
                try? await stateStore.save(state)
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

        let batchChanges = Array(pendingChanges.prefix(200))
        // Verschlüsselte Temp-Dateien vor der `@Sendable`-Closure anlegen.
        var prepared: [CKRecord.ID: (record: EncryptedSyncRecord, assetURL: URL?)] = [:]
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
            prepared[recordID] = (encrypted, assetURL)
        }
        let preparedSnapshot = prepared

        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: batchChanges) { recordID in
            guard let item = preparedSnapshot[recordID] else { return nil }
            let record = CKRecord(recordType: Self.recordType, recordID: recordID)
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
