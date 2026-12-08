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
    /// Prüft vor dem Schreiben, dass Rückgängig-Daten und Zeilengründe
    /// kodierbar sind. Still als `nil` gespeichert wäre der Import später
    /// nicht mehr rückgängig zu machen (§18/§23). Alle Schreibpfade (Commit,
    /// Upsert, Restore) rufen das vor `init(from:)`/`update(from:)` auf.
    static func validateMutations(of batch: ImportBatch) throws {
        _ = try ImportBatchPayload.encode(mutations: batch.mutations, rowIssues: batch.rowIssues)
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
            mutationsJSON: Self.encodeValidatedPayload(mutations: batch.mutations, rowIssues: batch.rowIssues)
        )
    }

    func update(from batch: ImportBatch) {
        // Ein Datensatz von einem Gerät älterer Version kennt die
        // Zeilengründe nicht. Er darf die hier gespeicherten nicht löschen,
        // solange er denselben Import (gleiche Fehlerzahl) beschreibt.
        var rowIssues = batch.rowIssues
        if rowIssues.isEmpty, batch.failedCount > 0, batch.failedCount == failedCount,
           let stored = try? ImportBatchPayload.decode(mutationsJSON) {
            rowIssues = stored.rowIssues
        }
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
        mutationsJSON = Self.encodeValidatedPayload(mutations: batch.mutations, rowIssues: rowIssues)
    }

    /// Unlesbare Rückgängig-Daten werfen, statt als „nichts rückgängig zu
    /// machen" in Verlauf und Backup zu erscheinen (§23).
    func toDomain() throws -> ImportBatch {
        let payload = try ImportBatchPayload.decode(mutationsJSON)
        return ImportBatch(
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
            mutations: payload.mutations,
            rowIssues: payload.rowIssues
        )
    }

    /// Nur die Rückgängig-Daten (für den Rollback).
    func decodedMutations() throws -> [ImportMutation] {
        try ImportBatchPayload.decode(mutationsJSON).mutations
    }

    /// JSON-Kodierung ist deterministisch: nach `validateMutations(of:)`
    /// kann sie hier nicht mehr scheitern. Ein ungeprüfter Aufrufer mit
    /// unkodierbaren Daten fällt im Debug-Build sofort auf.
    private static func encodeValidatedPayload(
        mutations: [ImportMutation],
        rowIssues: [ImportBatchRowIssue]
    ) -> Data? {
        do {
            return try ImportBatchPayload.encode(mutations: mutations, rowIssues: rowIssues)
        } catch {
            assertionFailure("ImportBatch-Mutationen ohne validateMutations(of:) geschrieben")
            return nil
        }
    }
}

/// Inhalt der Spalte `mutationsJSON` (kein neues Schema, Entity unverändert).
///
/// - Altform (bis 0.8): JSON-Array von `ImportMutation`, keine Zeilengründe.
///   Wird weiterhin geschrieben, solange ein Import keine Zeilengründe hat,
///   damit solche Zeilen byte-gleich zum bisherigen Format bleiben.
/// - Neue Form (Version 2): `{"formatVersion":2,"mutations":[…],"rowIssues":[…]}`.
/// - `nil`: weder Mutationen noch Zeilengründe.
///
/// Lesen akzeptiert beide Formen; alles andere wirft (§23), nichts wird
/// still zu einer leeren Liste.
enum ImportBatchPayload {
    static let currentFormatVersion = 2
    static let field = "ImportBatch.mutationsJSON"

    struct Decoded: Equatable {
        var mutations: [ImportMutation]
        var rowIssues: [ImportBatchRowIssue]
    }

    private struct Envelope: Codable {
        let formatVersion: Int
        let mutations: [ImportMutation]
        let rowIssues: [ImportBatchRowIssue]
    }

    static func encode(mutations: [ImportMutation], rowIssues: [ImportBatchRowIssue]) throws -> Data? {
        let rowIssues = ImportBatch.capped(rowIssues)
        if rowIssues.isEmpty {
            guard !mutations.isEmpty else { return nil }
            return try JSONEncoder().encode(mutations)
        }
        return try JSONEncoder().encode(
            Envelope(formatVersion: currentFormatVersion, mutations: mutations, rowIssues: rowIssues)
        )
    }

    static func decode(_ data: Data?) throws -> Decoded {
        guard let data else { return Decoded(mutations: [], rowIssues: []) }
        let decoder = JSONDecoder()
        if let legacy = try? decoder.decode([ImportMutation].self, from: data) {
            return Decoded(mutations: legacy, rowIssues: [])
        }
        guard let envelope = try? decoder.decode(Envelope.self, from: data),
              envelope.formatVersion == currentFormatVersion else {
            throw PersistenceDecodingError.invalidJSON(field: field)
        }
        return Decoded(mutations: envelope.mutations, rowIssues: envelope.rowIssues)
    }
}
