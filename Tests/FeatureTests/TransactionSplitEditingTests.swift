import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("TransactionSplitEditing")
struct TransactionSplitEditingTests {
    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    private func parent(amount: Decimal = -85) -> Transaction {
        Transaction(
            accountID: UUID(),
            source: .demo,
            externalID: "split-edit-parent",
            status: .booked,
            kind: .purchase,
            amount: Money(amount: amount, currency: .eur),
            bookedAt: Date(),
            rawDescription: "Einkauf",
            rawMerchantName: "Einkauf",
            merchantDisplayName: "Einkauf"
        )
    }

    @Test("replaceAll ersetzt bestehende, entfernte und neue Split-Positionen atomar")
    func atomicReplaceAllUpdatesDeletesAndInserts() async throws {
        let dependencies = try makeDependencies()
        let transaction = parent(amount: -100)
        let kept = TransactionSplitLine(parentTransactionID: transaction.id, amount: 60, note: "Alt")
        let removed = TransactionSplitLine(parentTransactionID: transaction.id, amount: 40, note: "Weg")
        try await dependencies.transactionRepository.upsert([transaction])
        try await dependencies.transactionSplitRepository.replaceAll([kept, removed])

        let updatedKept = TransactionSplitLine(id: kept.id, parentTransactionID: transaction.id, amount: 70, note: "Neu")
        let added = TransactionSplitLine(parentTransactionID: transaction.id, amount: 30, note: "Dazu")
        try await dependencies.transactionSplitRepository.replaceAll(
            parentTransactionID: transaction.id,
            with: [updatedKept, added]
        )

        let stored = try await dependencies.transactionSplitRepository.splitLines(parentTransactionID: transaction.id)
        #expect(stored.count == 2)
        #expect(stored.first { $0.id == kept.id }?.amount == 70)
        #expect(stored.first { $0.id == kept.id }?.note == "Neu")
        #expect(stored.first { $0.id == added.id }?.amount == 30)
        #expect(!stored.contains { $0.id == removed.id })
    }

    @Test("AppBootstrapper wirft AppBootstrapError.storageUnavailable bei echtem Ladefehler")
    func bootstrapperFailureThrowsStorageUnavailable() async {
        struct Boom: Error {}
        let bootstrapper = AppBootstrapper(factory: { throw Boom() })
        await #expect(throws: AppBootstrapError.storageUnavailable) {
            _ = try await bootstrapper.readyDependencies()
        }
        guard case .failed(let message) = bootstrapper.state else {
            Issue.record("Expected failed state")
            return
        }
        #expect(ErrorStateText(message: message, fallbackTitle: "").detail != nil)
    }
}
