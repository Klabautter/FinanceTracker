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
    /// Zeitpunkt des letzten abgeschlossenen Sync-Laufs.
    var lastSyncedAt: Date?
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

    func reset() throws {
        cached = SyncLocalState()
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try FileManager.default.removeItem(at: fileURL)
    }
}
