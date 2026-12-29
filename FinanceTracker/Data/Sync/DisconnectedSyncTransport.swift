import Foundation

/// Transport ohne iCloud, für Demo, Vorschauen und Tests: meldet sich als nicht
/// verfügbar und erreicht CloudKit nie. Erfundene Daten gelangen so auch dann
/// nicht in die iCloud, wenn dort jemand den Sync einschaltet.
struct DisconnectedSyncTransport: CloudSyncTransporting {
    func checkAvailability() async -> CloudSyncAvailability {
        .unavailable(String(localized: "iCloud-Sync ist in der Demo nicht verfügbar."))
    }

    func fetchChanges() async throws -> CloudSyncFetchResult {
        CloudSyncFetchResult(savedRecords: [], deletedRecordIDs: [])
    }

    func push(saves: [EncryptedSyncRecord], deletions: [SyncRecordID]) async throws -> CloudSyncPushResult {
        CloudSyncPushResult(savedRecordIDs: [], deletedRecordIDs: [], serverConflicts: [])
    }

    func stop() async {}
}

extension CloudSyncCoordinator {
    /// Ohne iCloud und ohne Schlüsselbund.
    nonisolated static func disconnected() -> CloudSyncCoordinator {
        CloudSyncCoordinator(
            stateStore: .inMemory(),
            keyStore: InMemorySyncKeyStore(),
            transport: DisconnectedSyncTransport()
        )
    }
}
