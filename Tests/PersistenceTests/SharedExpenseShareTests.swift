import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

@MainActor
@Suite("SharedExpenseSharePersistence")
struct SharedExpenseSharePersistenceTests {
    private func makeDependencies() throws -> (AppDependencies, SwiftDataStore) {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        return (dependencies, store)
    }

    private func sampleTransaction(id: UUID = UUID()) -> Transaction {
        Transaction(
            id: id,
            accountID: UUID(),
            source: .manual,
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -90, currency: .eur),
            bookedAt: Date(),
            rawDescription: "Abendessen",
            rawMerchantName: "Ristorante",
            merchantDisplayName: "Ristorante"
        )
    }

    private func sampleShare(
        transactionID: UUID,
        paidBy: String = "Alex",
        owedBy: String = "Mara",
        amount: Decimal = 30,
        currency: CurrencyCode = .eur,
        settled: Bool = false
    ) throws -> SharedExpenseShare {
        try SharedExpenseShare(
            transactionID: transactionID,
            paidBy: paidBy,
            owedBy: owedBy,
            shareAmount: amount,
            shareCurrency: currency,
            settled: settled
        )
    }

    @Test("Roundtrip: speichern, laden, settled umschalten, löschen")
    func roundtrip() async throws {
        let (dependencies, _) = try makeDependencies()
        let txn = sampleTransaction()
        try await dependencies.transactionRepository.upsert([txn])

        let share = try sampleShare(transactionID: txn.id)
        try await dependencies.sharedExpenseShareRepository.upsert([share])

        var loaded = try await dependencies.sharedExpenseShareRepository.shares(transactionID: txn.id)
        #expect(loaded.count == 1)
        #expect(loaded.first?.paidBy == "Alex")
        #expect(loaded.first?.owedBy == "Mara")
        #expect(loaded.first?.shareAmount == 30)
        #expect(loaded.first?.shareCurrency == .eur)
        #expect(loaded.first?.settled == false)

        // Settled-Update via Upsert.
        var settled = try #require(loaded.first)
        settled.settled = true
        settled.updatedAt = Date()
        try await dependencies.sharedExpenseShareRepository.upsert([settled])

        loaded = try await dependencies.sharedExpenseShareRepository.shares(transactionID: txn.id)
        #expect(loaded.first?.settled == true)

        let otherTxnID = UUID()
        let otherShare = try sampleShare(transactionID: otherTxnID, paidBy: "Alex", owedBy: "Jon", amount: 10)
        try await dependencies.sharedExpenseShareRepository.upsert([otherShare])
        let all = try await dependencies.sharedExpenseShareRepository.allShares()
        #expect(all.count == 2)

        // Einzel-Löschung.
        try await dependencies.sharedExpenseShareRepository.delete(id: share.id)
        loaded = try await dependencies.sharedExpenseShareRepository.shares(transactionID: txn.id)
        #expect(loaded.isEmpty)
    }

    @Test("Korrupter Betrag wirft statt 0 zu maskieren (#23)")
    func corruptAmountThrows() async throws {
        let (dependencies, store) = try makeDependencies()
        let txn = sampleTransaction()
        try await dependencies.transactionRepository.upsert([txn])
        let initialShare = try sampleShare(transactionID: txn.id)
        try await dependencies.sharedExpenseShareRepository.upsert([initialShare])

        let context = ModelContext(store.container)
        let rows = try context.fetch(FetchDescriptor<SDSharedExpenseShareEntity>())
        #expect(rows.count == 1)
        rows[0].shareAmountValue = "not-a-number"
        try context.save()

        await #expect(throws: PersistenceDecodingError.self) {
            _ = try await dependencies.sharedExpenseShareRepository.shares(transactionID: txn.id)
        }
    }

    @Test("Null-/Negativ-Betrag in der DB wirft (#23)")
    func nonPositiveAmountThrows() async throws {
        let (dependencies, store) = try makeDependencies()
        let txn = sampleTransaction()
        try await dependencies.transactionRepository.upsert([txn])
        let zeroProbe = try sampleShare(transactionID: txn.id)
        try await dependencies.sharedExpenseShareRepository.upsert([zeroProbe])

        let context = ModelContext(store.container)
        let rows = try context.fetch(FetchDescriptor<SDSharedExpenseShareEntity>())
        rows[0].shareAmountValue = "0"
        try context.save()

        await #expect(throws: PersistenceDecodingError.self) {
            _ = try await dependencies.sharedExpenseShareRepository.shares(transactionID: txn.id)
        }
    }

    @Test("Korrupte Teilnehmer werfen statt zu maskieren (#23)")
    func corruptParticipantsThrow() async throws {
        let (dependencies, store) = try makeDependencies()
        let txn = sampleTransaction()
        try await dependencies.transactionRepository.upsert([txn])
        let participantProbe = try sampleShare(transactionID: txn.id)
        try await dependencies.sharedExpenseShareRepository.upsert([participantProbe])

        let context = ModelContext(store.container)
        let rows = try context.fetch(FetchDescriptor<SDSharedExpenseShareEntity>())
        rows[0].paidBy = "Alex"
        rows[0].owedBy = "Alex"
        try context.save()

        await #expect(throws: PersistenceDecodingError.self) {
            _ = try await dependencies.sharedExpenseShareRepository.shares(transactionID: txn.id)
        }
    }

    @Test("Cascade: Transaktions-Löschung entfernt Anteile")
    func cascadeOnTransactionDelete() async throws {
        let (dependencies, _) = try makeDependencies()
        let txn = sampleTransaction()
        try await dependencies.transactionRepository.upsert([txn])
        let firstShare = try sampleShare(transactionID: txn.id, owedBy: "Mara")
        let secondShare = try sampleShare(transactionID: txn.id, owedBy: "Jon", amount: 20)
        try await dependencies.sharedExpenseShareRepository.upsert([firstShare, secondShare])
        #expect(try await dependencies.sharedExpenseShareRepository.shares(transactionID: txn.id).count == 2)

        try await dependencies.transactionRepository.deleteTransactions(ids: [txn.id])
        #expect(try await dependencies.sharedExpenseShareRepository.allShares().isEmpty)
    }
}
