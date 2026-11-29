import Foundation

/// Persistenter Sync-Zustand pro Gerät (SHA-256-Manifest + CKSyncEngine-State).
/// Liegt als eigene Datei unter `<AppDataDirectory>/Sync/sync-state.json`,
/// sodass keine SwiftData-Schema-Migration nötig ist.
struct SyncLocalState: Codable, Equatable, Sendable {
    static let formatVersion = 1

    var formatVersion: Int = Self.formatVersion
    /// Serialisierter `CKSyncEngine.State.Serialization`-Blob (falls vorhanden).
    var engineStateData: Data?
    /// Zuletzt synchronisierte Inhalts-Hashes je `SyncRecordID.recordName` (SHA-256 Hex).
    var syncedHashes: [String: String] = [:]
    /// Zuletzt synchronisierte Zeitstempel je `SyncRecordID.recordName` (für LWW).
    var syncedTimestamps: [String: Date] = [:]
    /// CloudKit-Systemfelder (`CKRecord.encodeSystemFields`) je `recordName`,
    /// damit Updates und Konflikt-Retries den aktuellen `recordChangeTag` tragen.
    var recordSystemFields: [String: Data] = [:]
    /// Zeitpunkt des letzten abgeschlossenen Sync-Laufs.
    var lastSyncedAt: Date?

    init(
        formatVersion: Int = Self.formatVersion,
        engineStateData: Data? = nil,
        syncedHashes: [String: String] = [:],
        syncedTimestamps: [String: Date] = [:],
        recordSystemFields: [String: Data] = [:],
        lastSyncedAt: Date? = nil
    ) {
        self.formatVersion = formatVersion
        self.engineStateData = engineStateData
        self.syncedHashes = syncedHashes
        self.syncedTimestamps = syncedTimestamps
        self.recordSystemFields = recordSystemFields
        self.lastSyncedAt = lastSyncedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try container.decodeIfPresent(Int.self, forKey: .formatVersion) ?? Self.formatVersion
        engineStateData = try container.decodeIfPresent(Data.self, forKey: .engineStateData)
        syncedHashes = try container.decodeIfPresent([String: String].self, forKey: .syncedHashes) ?? [:]
        syncedTimestamps = try container.decodeIfPresent([String: Date].self, forKey: .syncedTimestamps) ?? [:]
        recordSystemFields = try container.decodeIfPresent([String: Data].self, forKey: .recordSystemFields) ?? [:]
        lastSyncedAt = try container.decodeIfPresent(Date.self, forKey: .lastSyncedAt)
    }
}

actor SyncStateStore {
    private let fileURL: URL?
    private var cached: SyncLocalState?

    init(directoryURL: URL? = nil) {
        if let directoryURL {
            self.fileURL = directoryURL.appendingPathComponent("sync-state.json")
        } else if let root = AppDataDirectory.root() {
            self.fileURL = root
                .appendingPathComponent("Sync", isDirectory: true)
                .appendingPathComponent("sync-state.json")
        } else {
            self.fileURL = nil
        }
    }

    /// Rein flüchtige Variante im Arbeitsspeicher (Tests).
    static func inMemory() -> SyncStateStore {
        SyncStateStore(inMemoryOnly: true)
    }

    private init(inMemoryOnly: Bool) {
        self.fileURL = nil
        self.cached = SyncLocalState()
    }

    func load() -> SyncLocalState {
        if let cached { return cached }
        guard let fileURL,
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(SyncLocalState.self, from: data),
              decoded.formatVersion == SyncLocalState.formatVersion else {
            let fresh = SyncLocalState()
            cached = fresh
            return fresh
        }
        cached = decoded
        return decoded
    }

    func save(_ state: SyncLocalState) throws {
        cached = state
        guard let fileURL else { return }
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONEncoder().encode(state)
        try data.write(to: fileURL, options: .atomic)
    }

    /// Aktualisiert ausschließlich den CKSyncEngine-State, ohne Manifest oder
    /// Systemfelder zu überschreiben.
    func updateEngineState(_ data: Data?) throws {
        var state = load()
        state.engineStateData = data
        try save(state)
    }

    /// Aktualisiert ausschließlich die CloudKit-Systemfelder einzelner Records.
    func updateRecordSystemFields(saved: [String: Data], deleted: [String]) throws {
        guard !saved.isEmpty || !deleted.isEmpty else { return }
        var state = load()
        for (key, value) in saved {
            state.recordSystemFields[key] = value
        }
        for key in deleted {
            state.recordSystemFields.removeValue(forKey: key)
        }
        try save(state)
    }

    /// Aktualisiert ausschließlich Manifest & Zeitstempel, ohne zwischenzeitlich
    /// geschriebenen `engineStateData` oder `recordSystemFields` zu überschreiben.
    /// Mit `lastSyncedAt == nil` wird ein Zwischenstand gesichert, ohne den
    /// Zeitstempel des letzten vollständigen Syncs zu verändern.
    func updateManifest(
        syncedHashes: [String: String],
        syncedTimestamps: [String: Date],
        lastSyncedAt: Date?
    ) throws {
        var state = load()
        state.syncedHashes = syncedHashes
        state.syncedTimestamps = syncedTimestamps
        if let lastSyncedAt {
            state.lastSyncedAt = lastSyncedAt
        }
        try save(state)
    }

    func reset() throws {
        cached = SyncLocalState()
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try FileManager.default.removeItem(at: fileURL)
    }
}
