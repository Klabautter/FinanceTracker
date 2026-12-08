import CryptoKit
import Foundation

struct ImportBatch: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    var providerIdentifier: String
    var sourceRaw: String
    var fileName: String?
    var fileHashSHA256: String
    var startedAt: Date
    var completedAt: Date
    var totalRows: Int
    var importedCount: Int
    var updatedCount: Int
    var duplicateCount: Int
    var failedCount: Int
    var mutations: [ImportMutation]
    /// Gründe der fehlgeschlagenen Zeilen (§18), höchstens
    /// `maxStoredRowIssues` Stück. `failedCount` bleibt die wahre Gesamtzahl.
    /// Leer bei `failedCount > 0` heißt: Der Import stammt aus einer Version,
    /// die die Gründe noch nicht gespeichert hat.
    var rowIssues: [ImportBatchRowIssue]

    init(
        id: UUID = UUID(),
        providerIdentifier: String,
        sourceRaw: String,
        fileName: String?,
        fileHashSHA256: String,
        startedAt: Date,
        completedAt: Date,
        totalRows: Int,
        importedCount: Int,
        updatedCount: Int,
        duplicateCount: Int,
        failedCount: Int,
        mutations: [ImportMutation] = [],
        rowIssues: [ImportBatchRowIssue] = []
    ) {
        self.id = id
        self.providerIdentifier = providerIdentifier
        self.sourceRaw = sourceRaw
        self.fileName = fileName
        self.fileHashSHA256 = fileHashSHA256
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.totalRows = totalRows
        self.importedCount = importedCount
        self.updatedCount = updatedCount
        self.duplicateCount = duplicateCount
        self.failedCount = failedCount
        self.mutations = mutations
        self.rowIssues = Self.capped(rowIssues)
    }

    private enum CodingKeys: String, CodingKey {
        case id, providerIdentifier, sourceRaw, fileName, fileHashSHA256, startedAt, completedAt
        case totalRows, importedCount, updatedCount, duplicateCount, failedCount, mutations, rowIssues
    }

    /// `rowIssues` fehlt in Backups, Sync-Datensätzen und Geräten älterer
    /// Versionen und ist dann leer; alle übrigen Felder bleiben Pflicht.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        providerIdentifier = try container.decode(String.self, forKey: .providerIdentifier)
        sourceRaw = try container.decode(String.self, forKey: .sourceRaw)
        fileName = try container.decodeIfPresent(String.self, forKey: .fileName)
        fileHashSHA256 = try container.decode(String.self, forKey: .fileHashSHA256)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        completedAt = try container.decode(Date.self, forKey: .completedAt)
        totalRows = try container.decode(Int.self, forKey: .totalRows)
        importedCount = try container.decode(Int.self, forKey: .importedCount)
        updatedCount = try container.decode(Int.self, forKey: .updatedCount)
        duplicateCount = try container.decode(Int.self, forKey: .duplicateCount)
        failedCount = try container.decode(Int.self, forKey: .failedCount)
        mutations = try container.decode([ImportMutation].self, forKey: .mutations)
        rowIssues = Self.capped(try container.decodeIfPresent([ImportBatchRowIssue].self, forKey: .rowIssues) ?? [])
    }

    /// Obergrenze gespeicherter Zeilengründe pro Import (Größe von Store,
    /// Backup und Sync-Datensatz bleibt beschränkt).
    static let maxStoredRowIssues = 200

    static func capped(_ issues: [ImportBatchRowIssue]) -> [ImportBatchRowIssue] {
        issues.count > maxStoredRowIssues ? Array(issues.prefix(maxStoredRowIssues)) : issues
    }

    /// Fehlgeschlagene Zeilen, deren Grund nicht gespeichert ist (gekürzt).
    var unrecordedRowIssueCount: Int {
        max(0, failedCount - rowIssues.count)
    }

    /// Der Import hatte Fehler, aber keine gespeicherten Gründe (ältere Version).
    var hasUnrecordedRowIssueDetails: Bool {
        failedCount > 0 && rowIssues.isEmpty
    }
}

/// Eine beim Import fehlgeschlagene Zeile, wie die Vorschau sie zeigte:
/// Zeilennummer und Grund, keine Rohdaten der Zeile.
struct ImportBatchRowIssue: Hashable, Codable, Sendable {
    /// Längere Gründe werden gekürzt gespeichert.
    static let maxReasonLength = 300

    let rowIndex: Int
    let reason: String

    init(rowIndex: Int, reason: String) {
        self.rowIndex = rowIndex
        self.reason = reason.count > Self.maxReasonLength
            ? String(reason.prefix(Self.maxReasonLength - 1)) + "…"
            : reason
    }
}

protocol ImportBatchRepository: Sendable {
    func batches() async throws -> [ImportBatch]
    func latestBatch() async throws -> ImportBatch?
    func batch(id: UUID) async throws -> ImportBatch?
    func upsert(_ batches: [ImportBatch]) async throws
    func delete(id: UUID) async throws
    /// WP2 (§14): Alle Import-Batches entfernen.
    func deleteAll() async throws
    func commitImport(batch: ImportBatch, inserts: [Transaction], updates: [Transaction]) async throws
    func rollbackImportBatch(id: UUID) async throws
}

extension ImportBatch {
    static func fileHash(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
