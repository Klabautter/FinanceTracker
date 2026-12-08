import Foundation
import SwiftData

@Model
final class SDImportBatchEntity {
    @Attribute(.unique) var id: UUID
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
    var mutationsJSON: Data?

    init(
        id: UUID,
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
        mutationsJSON: Data? = nil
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
        self.mutationsJSON = mutationsJSON
    }
}

extension SDImportBatchEntity {
    /// Prüft vor dem Schreiben, dass die Rückgängig-Daten kodierbar sind.
    /// Still als `nil` gespeichert wäre der Import später nicht mehr
    /// rückgängig zu machen (§18/§23). Alle Schreibpfade (Commit, Upsert,
    /// Restore) rufen das vor `init(from:)`/`update(from:)` auf.
    static func validateMutations(of batch: ImportBatch) throws {
        _ = try encodeMutations(batch.mutations)
    }

    /// Wirft bei nicht kodierbaren Rückgängig-Daten statt sie zu verwerfen.
    convenience init(validating batch: ImportBatch) throws {
        try Self.validateMutations(of: batch)
        self.init(from: batch)
    }

    convenience init(from batch: ImportBatch) {
        self.init(
            id: batch.id,
            providerIdentifier: batch.providerIdentifier,
            sourceRaw: batch.sourceRaw,
            fileName: batch.fileName,
            fileHashSHA256: batch.fileHashSHA256,
            startedAt: batch.startedAt,
            completedAt: batch.completedAt,
            totalRows: batch.totalRows,
            importedCount: batch.importedCount,
            updatedCount: batch.updatedCount,
            duplicateCount: batch.duplicateCount,
            failedCount: batch.failedCount,
            mutationsJSON: Self.encodeValidatedMutations(batch.mutations)
        )
    }

    func update(from batch: ImportBatch) {
        providerIdentifier = batch.providerIdentifier
        sourceRaw = batch.sourceRaw
        fileName = batch.fileName
        fileHashSHA256 = batch.fileHashSHA256
        startedAt = batch.startedAt
        completedAt = batch.completedAt
        totalRows = batch.totalRows
        importedCount = batch.importedCount
        updatedCount = batch.updatedCount
        duplicateCount = batch.duplicateCount
        failedCount = batch.failedCount
        mutationsJSON = Self.encodeValidatedMutations(batch.mutations)
    }

    /// Unlesbare Rückgängig-Daten werfen, statt als „nichts rückgängig zu
    /// machen" in Verlauf und Backup zu erscheinen (§23).
    func toDomain() throws -> ImportBatch {
        ImportBatch(
            id: id,
            providerIdentifier: providerIdentifier,
            sourceRaw: sourceRaw,
            fileName: fileName,
            fileHashSHA256: fileHashSHA256,
            startedAt: startedAt,
            completedAt: completedAt,
            totalRows: totalRows,
            importedCount: importedCount,
            updatedCount: updatedCount,
            duplicateCount: duplicateCount,
            failedCount: failedCount,
            mutations: try Self.decodeMutations(mutationsJSON)
        )
    }

    private static func encodeMutations(_ mutations: [ImportMutation]) throws -> Data? {
        guard !mutations.isEmpty else { return nil }
        return try JSONEncoder().encode(mutations)
    }

    /// JSON-Kodierung ist deterministisch: nach `validateMutations(of:)`
    /// kann sie hier nicht mehr scheitern. Ein ungeprüfter Aufrufer mit
    /// unkodierbaren Daten fällt im Debug-Build sofort auf.
    private static func encodeValidatedMutations(_ mutations: [ImportMutation]) -> Data? {
        do {
            return try encodeMutations(mutations)
        } catch {
            assertionFailure("ImportBatch-Mutationen ohne validateMutations(of:) geschrieben")
            return nil
        }
    }

    private static func decodeMutations(_ data: Data?) throws -> [ImportMutation] {
        guard let data else { return [] }
        do {
            return try JSONDecoder().decode([ImportMutation].self, from: data)
        } catch {
            throw PersistenceDecodingError.invalidJSON(field: "ImportBatch.mutationsJSON")
        }
    }
}
