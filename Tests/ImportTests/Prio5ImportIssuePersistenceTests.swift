import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

/// Prio 5 (§18): Gründe fehlgeschlagener Importzeilen bleiben nach dem Commit
/// nachvollziehbar – ohne neue Schema-Version, im bestehenden Blob
/// `mutationsJSON` (Altform: Array, neue Form: Objekt mit Version).
@Suite("Prio5 Import Issue Persistence")
struct Prio5ImportIssuePersistenceTests {
    private final class BundleMarker {}

    private func makeStore() throws -> (SwiftDataStore, AppDependencies) {
        let store = try SwiftDataStore(inMemory: true)
        return (store, AppDependencies.make(container: store.container, baseCurrency: .eur))
    }

    private func fixture(_ name: String) throws -> ImportFile {
        let url = try #require(Bundle(for: BundleMarker.self).url(forResource: name, withExtension: "csv"))
        return ImportFile(fileName: "\(name).csv", data: try Data(contentsOf: url))
    }

    private func makePipeline(_ dependencies: AppDependencies) -> ImportPipeline {
        ImportPipeline(
            providers: [GenericCSVProvider(fallbackCurrency: .eur)],
            transactionRepository: dependencies.transactionRepository,
            ruleRepository: dependencies.ruleRepository,
            importBatchRepository: dependencies.importBatchRepository
        )
    }

    private func transaction(accountID: UUID) -> Transaction {
        Transaction(
            accountID: accountID,
            source: .genericCSV,
            kind: .purchase,
            amount: Money(amount: -7, currency: .eur),
            bookedAt: Date(timeIntervalSince1970: 1_790_000_000),
            rawDescription: "Prio5",
            rawMerchantName: "Prio5"
        )
    }

    private func batch(
        failedCount: Int,
        mutations: [ImportMutation] = [],
        rowIssues: [ImportBatchRowIssue] = []
    ) -> ImportBatch {
        ImportBatch(
            providerIdentifier: "generic_csv", sourceRaw: "genericCSV", fileName: "p5.csv", fileHashSHA256: "p5",
            startedAt: Date(timeIntervalSince1970: 1_790_000_000), completedAt: Date(timeIntervalSince1970: 1_790_000_001),
            totalRows: 1 + failedCount, importedCount: mutations.count, updatedCount: 0, duplicateCount: 0,
            failedCount: failedCount, mutations: mutations, rowIssues: rowIssues
        )
    }

    private func storedEntity(_ store: SwiftDataStore) throws -> SDImportBatchEntity {
        try #require(try ModelContext(store.container).fetch(FetchDescriptor<SDImportBatchEntity>()).first)
    }

    // MARK: - Blob-Format

    @Test("Altform (reines Array) liest sich ohne Gründe, Rückgängig funktioniert weiter")
    func legacyArrayBlobDecodesAndRollsBack() async throws {
        let (store, dependencies) = try makeStore()
        let txn = transaction(accountID: UUID())
        try await dependencies.transactionRepository.upsert([txn])
        let mutation = ImportMutation(transactionID: txn.id, kind: .inserted, previousSnapshot: nil)

        // So schreibt 0.8 die Zeile: Array der Mutationen, kein Objekt.
        let context = ModelContext(store.container)
        let entity = SDImportBatchEntity(from: batch(failedCount: 3))
        entity.importedCount = 1
        entity.mutationsJSON = try JSONEncoder().encode([mutation])
        context.insert(entity)
        try context.save()

        let loaded = try #require(try await dependencies.importBatchRepository.batches().first)
        #expect(loaded.mutations == [mutation])
        #expect(loaded.rowIssues.isEmpty)
        #expect(loaded.failedCount == 3)
        #expect(loaded.hasUnrecordedRowIssueDetails)

        try await dependencies.importBatchRepository.rollbackImportBatch(id: loaded.id)
        #expect(try await dependencies.transactionRepository.count() == 0)
        #expect(try await dependencies.importBatchRepository.batches().isEmpty)
    }

    @Test("Neue Form trägt Mutationen und Gründe hin und zurück; ohne Gründe bleibt die Altform")
    func newFormRoundTrips() async throws {
        let (store, dependencies) = try makeStore()
        let mutation = ImportMutation(transactionID: UUID(), kind: .inserted, previousSnapshot: nil)
        let issues = [
            ImportBatchRowIssue(rowIndex: 2, reason: "Datum konnte nicht erkannt werden"),
            ImportBatchRowIssue(rowIndex: 4, reason: "Betrag konnte nicht erkannt werden"),
        ]
        let original = batch(failedCount: 2, mutations: [mutation], rowIssues: issues)
        try await dependencies.importBatchRepository.upsert([original])

        let fresh = LocalImportBatchRepository(modelContainer: store.container)
        let loaded = try #require(try await fresh.batch(id: original.id))
        #expect(loaded == original)
        #expect(loaded.rowIssues == issues)
        #expect(loaded.mutations == [mutation])

        let blob = try #require(try storedEntity(store).mutationsJSON)
        let object = try #require(try JSONSerialization.jsonObject(with: blob) as? [String: Any])
        #expect(object["formatVersion"] as? Int == ImportBatchPayload.currentFormatVersion)

        // Ohne Gründe: byte-kompatibel zur Altform (ältere App-Versionen lesen sie).
        let plain = try #require(try ImportBatchPayload.encode(mutations: [mutation], rowIssues: []))
        #expect(try JSONSerialization.jsonObject(with: plain) is [Any])
        #expect(try ImportBatchPayload.encode(mutations: [], rowIssues: []) == nil)
    }

    @Test("Ein Blob, der weder Alt- noch neue Form ist, wirft statt leer zu werden")
    func corruptBlobThrows() async throws {
        let field = PersistenceDecodingError.invalidJSON(field: "ImportBatch.mutationsJSON")
        let corrupt: [Data] = [
            Data("kein json".utf8),
            Data(#"{"formatVersion":2}"#.utf8),
            Data(#"{"formatVersion":99,"mutations":[],"rowIssues":[]}"#.utf8),
            Data(#"{"formatVersion":2,"mutations":[],"rowIssues":[{"rowIndex":"x"}]}"#.utf8),
        ]
        for data in corrupt {
            #expect(throws: field) { _ = try ImportBatchPayload.decode(data) }
        }

        let (store, dependencies) = try makeStore()
        let txn = transaction(accountID: UUID())
        try await dependencies.transactionRepository.upsert([txn])
        let context = ModelContext(store.container)
        let entity = SDImportBatchEntity(from: batch(failedCount: 1))
        entity.mutationsJSON = corrupt[1]
        context.insert(entity)
        try context.save()

        await #expect(throws: field) { _ = try await dependencies.importBatchRepository.batches() }
        await #expect(throws: field) { try await dependencies.importBatchRepository.rollbackImportBatch(id: entity.id) }
        // Nichts wurde verworfen.
        #expect(try await dependencies.transactionRepository.count() == 1)
        #expect(try ModelContext(store.container).fetch(FetchDescriptor<SDImportBatchEntity>()).count == 1)
    }

    // MARK: - Pipeline (Fixture)

    @Test("CSV mit fehlerhaften Zeilen: Gründe werden gespeichert und frisch gelesen; Rückgängig entfernt sie")
    func committedCSVPersistsIssues() async throws {
        let (store, dependencies) = try makeStore()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])

        let result = try await makePipeline(dependencies).run(try fixture("fixture_failing_rows"), into: account.id)
        #expect(result.totalRows == 5)
        #expect(result.importedCount == 3)
        #expect(result.failedCount == 2)

        // Neuer Actor auf demselben Store, wie nach einem Neustart.
        let fresh = LocalImportBatchRepository(modelContainer: store.container)
        let stored = try #require(try await fresh.batches().first)
        #expect(stored.failedCount == 2)
        #expect(stored.rowIssues.map(\.rowIndex) == [2, 4])
        #expect(stored.rowIssues.allSatisfy { !$0.reason.isEmpty })
        #expect(!stored.hasUnrecordedRowIssueDetails)
        #expect(stored.unrecordedRowIssueCount == 0)

        try await fresh.rollbackImportBatch(id: stored.id)
        #expect(try await dependencies.transactionRepository.count() == 0)
        #expect(try ModelContext(store.container).fetch(FetchDescriptor<SDImportBatchEntity>()).isEmpty)
    }

    @Test("Das Import-Model lädt die Gründe eines gespeicherten Imports; ein fehlender Import ist leer")
    @MainActor
    func modelLoadsIssueDetail() async throws {
        let (_, dependencies) = try makeStore()
        let issues = [ImportBatchRowIssue(rowIndex: 3, reason: "Gebühr konnte nicht erkannt werden")]
        let stored = batch(failedCount: 1, rowIssues: issues)
        try await dependencies.importBatchRepository.upsert([stored])

        let model = ImportModel(dependencies: dependencies)
        await model.loadIssueDetail(batchID: stored.id)
        #expect(model.issueDetailLoadState == .loaded)
        #expect(model.issueDetailBatch?.rowIssues == issues)

        await model.loadIssueDetail(batchID: UUID())
        #expect(model.issueDetailLoadState == .loaded)
        #expect(model.issueDetailBatch == nil)
        #expect(ScreenState(load: model.issueDetailLoadState, hasContent: model.issueDetailBatch != nil) == .empty)
    }

    // MARK: - Begrenzung

    @Test("Gekürzt werden nur die gespeicherten Gründe; failedCount bleibt die wahre Zahl")
    func truncationKeepsTotal() async throws {
        let (store, dependencies) = try makeStore()
        let total = ImportBatch.maxStoredRowIssues + 50
        let issues = (1...total).map { ImportBatchRowIssue(rowIndex: $0, reason: "Grund \($0)") }
        let original = batch(failedCount: total, rowIssues: issues)
        #expect(original.rowIssues.count == ImportBatch.maxStoredRowIssues)
        try await dependencies.importBatchRepository.upsert([original])

        let loaded = try #require(try await LocalImportBatchRepository(modelContainer: store.container).batch(id: original.id))
        #expect(loaded.failedCount == total)
        #expect(loaded.rowIssues.count == ImportBatch.maxStoredRowIssues)
        #expect(loaded.rowIssues.first?.rowIndex == 1)
        #expect(loaded.unrecordedRowIssueCount == 50)
        #expect(!loaded.hasUnrecordedRowIssueDetails)

        let long = ImportBatchRowIssue(rowIndex: 1, reason: String(repeating: "x", count: 1_000))
        #expect(long.reason.count == ImportBatchRowIssue.maxReasonLength)
    }

    // MARK: - Backup / Sync

    @Test("ImportBatch-JSON ohne rowIssues (älteres Backup/Gerät) dekodiert mit leeren Gründen")
    func batchJSONWithoutIssuesDecodes() throws {
        let original = batch(
            failedCount: 1,
            mutations: [ImportMutation(transactionID: UUID(), kind: .inserted, previousSnapshot: nil)],
            rowIssues: [ImportBatchRowIssue(rowIndex: 2, reason: "Datum konnte nicht erkannt werden")]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var object = try #require(try JSONSerialization.jsonObject(with: encoder.encode(original)) as? [String: Any])
        #expect(object["rowIssues"] != nil)
        object.removeValue(forKey: "rowIssues")
        let legacyJSON = try JSONSerialization.data(withJSONObject: object)

        let decoded = try decoder.decode(ImportBatch.self, from: legacyJSON)
        #expect(decoded.rowIssues.isEmpty)
        #expect(decoded.mutations == original.mutations)
        #expect(decoded.failedCount == 1)

        // Neue Form hin und zurück; Pflichtfelder bleiben Pflicht.
        #expect(try decoder.decode(ImportBatch.self, from: encoder.encode(original)) == original)
        object.removeValue(forKey: "mutations")
        let missingMutations = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: (any Error).self) { _ = try decoder.decode(ImportBatch.self, from: missingMutations) }
    }

    @Test("Ein Datensatz ohne Gründe (älteres Gerät) löscht gespeicherte Gründe nicht")
    func olderSyncRecordKeepsStoredIssues() async throws {
        let (_, dependencies) = try makeStore()
        let issues = [ImportBatchRowIssue(rowIndex: 5, reason: "Status „X“ ist unbekannt")]
        let withIssues = batch(failedCount: 1, rowIssues: issues)
        try await dependencies.importBatchRepository.upsert([withIssues])

        var fromOlderDevice = withIssues
        fromOlderDevice.rowIssues = []
        try await dependencies.importBatchRepository.upsert([fromOlderDevice])

        let loaded = try #require(try await dependencies.importBatchRepository.batch(id: withIssues.id))
        #expect(loaded.rowIssues == issues)
    }

    @Test("Backup enthält die Gründe und bleibt gültig")
    func backupCarriesIssues() async throws {
        let (_, dependencies) = try makeStore()
        let issues = [ImportBatchRowIssue(rowIndex: 2, reason: "Datum konnte nicht erkannt werden")]
        try await dependencies.importBatchRepository.upsert([batch(failedCount: 1, rowIssues: issues)])

        let backup = try await BackupService.makeBackup(dependencies: dependencies)
        try BackupRestoreService.validate(backup)
        #expect(backup.importBatches.first?.rowIssues == issues)
    }
}
