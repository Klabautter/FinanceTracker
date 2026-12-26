import Foundation
import Testing

@testable import FinanceTracker

@Suite("ImportBatchProvenance")
struct ImportBatchProvenanceTests {
    private var sampleCSV: Data {
        Data("""
        Date,Memo,Merchant,Amount,Currency
        2026-08-05,Coffee,COFFEE SHOP,-5.40,EUR
        2026-08-06,Groceries,GROCER MART,-62.15,EUR
        """.utf8)
    }

    @Test("Import persistiert Batch, Transaktionen tragen die Batch-ID")
    func batchIsPersistedAndLinked() async throws {
        let dependencies = try AppDependencies.inMemory()
        let pipeline = ImportPipeline.withRulesAndBatches(dependencies)

        let accountID = UUID()
        _ = try await pipeline.run(ImportFile(fileName: "export.csv", data: sampleCSV), into: accountID)

        let batches = try await dependencies.importBatchRepository.batches()
        #expect(batches.count == 1)

        let batch = batches[0]
        #expect(batch.providerIdentifier == "generic_csv")
        #expect(batch.sourceRaw == TransactionSource.genericCSV.rawValue)
        #expect(batch.fileName == "export.csv")
        #expect(batch.fileHashSHA256.count == 64)
        #expect(batch.importedCount == 2)

        let stored = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(stored.count == 2)
        #expect(stored.allSatisfy { $0.importBatchID == batch.id })
    }
}
