import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

/// Bewachen die Fehlerpfade selbst, nicht nur Helfer oder den Erfolgsweg.
@Suite("Prio4 Evidence: Data")
struct Prio4EvidenceDataTests {
    private struct InjectedFailure: Error, Equatable {}

    private func transaction(accountID: UUID, amount: Decimal, bookedAt: Date = Date(timeIntervalSince1970: 1_790_000_000)) -> Transaction {
        Transaction(
            accountID: accountID,
            source: .genericCSV,
            kind: .purchase,
            amount: Money(amount: amount, currency: .eur),
            bookedAt: bookedAt,
            rawDescription: "Evidence",
            rawMerchantName: "Evidence"
        )
    }

    // MARK: - S3b: Sync-Zeitstempel eines bearbeiteten Budgets

    @Test("S3b: Ein bearbeitetes Budget trägt im Sync-Schnappschuss updatedAt, nicht createdAt")
    func editedBudgetSnapshotUsesUpdatedAt() async throws {
        let dependencies = try AppDependencies.inMemory()
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let edited = created.addingTimeInterval(86_400)
        let budget = Budget(name: "Lebensmittel", amount: 300, createdAt: created, updatedAt: edited)
        try await dependencies.budgetRepository.upsert([budget])

        let stored = try #require(try await dependencies.budgetRepository.budget(id: budget.id))
        #expect(stored.createdAt == created)
        #expect(stored.updatedAt == edited)

        let mapper = SyncRecordMapper(dependencies: dependencies)
        let snapshot = try await mapper.captureLocalSnapshot(
            fallbackTimestamps: [:],
            now: edited.addingTimeInterval(3_600)
        )
        let id = SyncRecordID(entityKind: .budget, entityKey: budget.id.uuidString.lowercased())
        let record = try #require(snapshot[id])
        #expect(record.modifiedAt == stored.updatedAt)
        #expect(record.modifiedAt != created)
    }

    // MARK: - D8: Unkodierbare Rückgängig-Daten

    /// Ein Vorher-Stand mit NaN-Datum: `JSONEncoder` kann ihn nicht kodieren.
    private func unencodableBatch(for transaction: Transaction) -> ImportBatch {
        var snapshot = TransactionSnapshot(transaction: transaction)
        snapshot.createdAt = Date(timeIntervalSinceReferenceDate: .nan)
        return ImportBatch(
            providerIdentifier: "generic", sourceRaw: "genericCSV", fileName: "bad.csv", fileHashSHA256: "bad",
            startedAt: Date(timeIntervalSince1970: 1_790_000_000), completedAt: Date(timeIntervalSince1970: 1_790_000_001),
            totalRows: 1, importedCount: 0, updatedCount: 1, duplicateCount: 0, failedCount: 0,
            mutations: [ImportMutation(transactionID: transaction.id, kind: .updated, previousSnapshot: snapshot)]
        )
    }

    @Test("D8: Ein Import mit unkodierbaren Rückgängig-Daten scheitert sichtbar und speichert nichts")
    func commitWithUnencodableMutationsThrows() async throws {
        let (store, dependencies) = try AppDependencies.inMemoryWithStore()
        let txn = transaction(accountID: UUID(), amount: -12)
        let batch = unencodableBatch(for: txn)

        await #expect(throws: (any Error).self) {
            try await dependencies.importBatchRepository.commitImport(batch: batch, inserts: [txn], updates: [])
        }

        #expect(try await dependencies.importBatchRepository.batches().isEmpty)
        #expect(try await dependencies.transactionRepository.count() == 0)
        let context = ModelContext(store.container)
        #expect(try context.fetch(FetchDescriptor<SDImportBatchEntity>()).isEmpty)
    }

    @Test("D8: Upsert eines Batches mit unkodierbaren Rückgängig-Daten wirft, ohne Teil-Upsert")
    func upsertWithUnencodableMutationsThrows() async throws {
        let (store, dependencies) = try AppDependencies.inMemoryWithStore()
        let good = ImportBatch(
            providerIdentifier: "generic", sourceRaw: "genericCSV", fileName: "ok.csv", fileHashSHA256: "ok",
            startedAt: Date(timeIntervalSince1970: 1_790_000_000), completedAt: Date(timeIntervalSince1970: 1_790_000_001),
            totalRows: 0, importedCount: 0, updatedCount: 0, duplicateCount: 0, failedCount: 0
        )
        let bad = unencodableBatch(for: transaction(accountID: UUID(), amount: -3))

        await #expect(throws: (any Error).self) {
            try await dependencies.importBatchRepository.upsert([good, bad])
        }

        #expect(try await dependencies.importBatchRepository.batches().isEmpty)
        let context = ModelContext(store.container)
        #expect(try context.fetch(FetchDescriptor<SDImportBatchEntity>()).isEmpty)
    }

    // MARK: - D9: Kontostand nicht speicherbar

    /// Liest und schreibt normal, nur das Speichern des Kontostands scheitert.
    private struct BalanceFailingAccountRepository: AccountRepository {
        let base: any AccountRepository

        func accounts() async throws -> [Account] { try await base.accounts() }
        func account(id: UUID) async throws -> Account? { try await base.account(id: id) }
        func account(providerAccountID: String, connectionID: UUID) async throws -> Account? {
            try await base.account(providerAccountID: providerAccountID, connectionID: connectionID)
        }
        func upsert(_ accounts: [Account]) async throws { try await base.upsert(accounts) }
        func deleteAccountWithTransactions(id: UUID) async throws { try await base.deleteAccountWithTransactions(id: id) }
        func saveReportedBalance(_ balance: ReportedBalance, accountID: UUID) async throws {
            throw InjectedFailure()
        }
    }

    /// Speichert normal, nur das Suchen nach Buchungen scheitert.
    private struct QueryFailingTransactionRepository: ForwardingTransactionRepository {
        let base: any TransactionRepository

        func transactions(matching query: TransactionQuery) async throws -> [Transaction] { throw InjectedFailure() }
    }

    @Test("Scheitert das Verknüpfen von Umbuchungen, gilt der Import als gespeichert und nennt eine Warnung")
    func failedTransferLinkingIsSurfacedInResult() async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .csvImport)
        try await dependencies.accountRepository.upsert([account])
        let pipeline = ImportPipeline(
            providers: [],
            transactionRepository: QueryFailingTransactionRepository(base: dependencies.transactionRepository),
            accountRepository: dependencies.accountRepository
        )
        let balance = ReportedBalance(
            amount: Money(amount: 958, currency: .eur), asOf: Date(timeIntervalSince1970: 1_790_000_000), source: .file
        )
        let result = try await pipeline.commit(PreparedImport(
            targetAccountID: account.id, providerIdentifier: "generic", totalRows: 1,
            transactions: [transaction(accountID: account.id, amount: -42)], updates: [],
            duplicateCount: 0, failedCount: 0, reportedBalance: balance, reportedBalanceIsNew: true
        ))

        #expect(result.failedFollowUps == [.transferLinking])
        // Die weiteren Schritte laufen trotzdem.
        #expect(result.savedBalance == balance)
        #expect(try await dependencies.transactionRepository.count() == 1)
    }

    @Test("D9: Scheitert das Speichern des Kontostands, meldet das Ergebnis eine Warnung")
    func failedReportedBalanceIsSurfacedInResult() async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .csvImport)
        try await dependencies.accountRepository.upsert([account])
        let pipeline = ImportPipeline(
            providers: [],
            transactionRepository: dependencies.transactionRepository,
            accountRepository: BalanceFailingAccountRepository(base: dependencies.accountRepository)
        )
        let txn = transaction(accountID: account.id, amount: -42)
        let balance = ReportedBalance(
            amount: Money(amount: 958, currency: .eur),
            asOf: Date(timeIntervalSince1970: 1_790_000_000),
            source: .file
        )
        let prepared = PreparedImport(
            targetAccountID: account.id,
            providerIdentifier: "generic",
            totalRows: 1,
            transactions: [txn],
            updates: [],
            duplicateCount: 0,
            failedCount: 0,
            reportedBalance: balance,
            reportedBalanceIsNew: true
        )

        let result = try await pipeline.commit(prepared)

        #expect(result.failedFollowUps == [.reportedBalance])
        #expect(result.savedBalance == nil)
        // Nicht fatal: Die Buchung ist gespeichert.
        #expect(result.importedCount == 1)
        #expect(try await dependencies.transactionRepository.count() == 1)
        #expect(try await dependencies.accountRepository.account(id: account.id)?.reportedBalance == nil)
    }
}
