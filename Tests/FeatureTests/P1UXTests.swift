import Foundation
import Testing

@testable import FinanceTracker

/// P1 UX (keine UI-Durchklick-Tests):
/// - Detail-Edit-Aktionen laufen über Model-Methoden (Callbacks).
@MainActor
@Suite("P1UX")
struct P1UXTests {
    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    private func seedTransaction(_ dependencies: AppDependencies) async throws -> Transaction {
        try await dependencies.accountRepository.upsert([
            Account(name: "P1 Giro", type: .checking, currency: .eur, source: .demo)
        ])
        let account = try #require(await dependencies.accountRepository.accounts().first)
        let txn = Transaction(
            id: UUID(),
            accountID: account.id,
            source: .demo,
            externalID: "p1-detail-1",
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -Decimal(42), currency: .eur),
            bookedAt: Date(),
            rawDescription: "REWE",
            rawMerchantName: "REWE",
            merchantDisplayName: "REWE"
        )
        try await dependencies.transactionRepository.upsert([txn])
        return txn
    }

    // MARK: - Detail-Edit-Callbacks (Model)

    @Test("Detail: Tag-Toggle ruft Model-Methode (toggleTag)")
    func detailTagToggle() async throws {
        let dependencies = try makeDependencies()
        let seeded = try await seedTransaction(dependencies)
        let tag = Tag(name: "Dienstlich", colorToken: .indigo)
        try await dependencies.tagRepository.upsert([tag])
        let model = TransactionsModel(dependencies: dependencies)
        await model.refresh()

        let txn = try #require(model.transaction(withID: seeded.id))
        await model.toggleTag(tag.id, on: txn)
        #expect(model.transaction(withID: seeded.id)?.tagIDs?.contains(tag.id) == true)

        let reloaded = try #require(model.transaction(withID: seeded.id))
        await model.toggleTag(tag.id, on: reloaded)
        #expect(model.transaction(withID: seeded.id)?.tagIDs?.contains(tag.id) != true)
    }

    @Test("Detail: Geprüft-Toggle ruft Model-Methode (toggleReviewed)")
    func detailReviewedToggle() async throws {
        let dependencies = try makeDependencies()
        let seeded = try await seedTransaction(dependencies)
        let model = TransactionsModel(dependencies: dependencies)
        await model.refresh()

        let txn = try #require(model.transaction(withID: seeded.id))
        await model.toggleReviewed(txn, reviewed: true)
        #expect(model.transaction(withID: seeded.id)?.reviewed == true)

        let reloaded = try #require(model.transaction(withID: seeded.id))
        await model.toggleReviewed(reloaded, reviewed: false)
        #expect(model.transaction(withID: seeded.id)?.reviewed == false)
    }

    @Test("Detail: Ausschließen-Toggle ruft Model-Methode (toggleExcluded)")
    func detailExcludedToggle() async throws {
        let dependencies = try makeDependencies()
        let seeded = try await seedTransaction(dependencies)
        let model = TransactionsModel(dependencies: dependencies)
        await model.refresh()

        let txn = try #require(model.transaction(withID: seeded.id))
        await model.toggleExcluded(txn, excluded: true)
        #expect(model.transaction(withID: seeded.id)?.excludedFromAnalytics == true)

        let reloaded = try #require(model.transaction(withID: seeded.id))
        await model.toggleExcluded(reloaded, excluded: false)
        #expect(model.transaction(withID: seeded.id)?.excludedFromAnalytics == false)
    }
}
