import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("Tags")
struct TagsTests {
    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    @Test("Tag CRUD: erstellen, laden, umbenennen, Farbe ändern")
    func tagCRUD() async throws {
        let dependencies = try makeDependencies()

        let tag = Tag(name: "Urlaub 2026", colorToken: .teal)
        try await dependencies.tagRepository.upsert([tag])

        var loaded = try await dependencies.tagRepository.tags()
        #expect(loaded.count == 1)
        #expect(loaded.first?.name == "Urlaub 2026")
        #expect(loaded.first?.colorToken == .teal)

        var updated = tag
        updated.name = "Urlaub Italien"
        updated.colorToken = .purple
        try await dependencies.tagRepository.upsert([updated])

        loaded = try await dependencies.tagRepository.tags()
        #expect(loaded.first?.name == "Urlaub Italien")
        #expect(loaded.first?.colorToken == .purple)
    }
}

@MainActor
@Suite("TagFilterMode")
struct TagFilterModeTests {
    @Test("ALL-Modus verlangt alle gewählten Tags, ANY nur eines")
    func anyVsAll() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let model = TransactionsModel(dependencies: dependencies)

        try await dependencies.accountRepository.upsert([
            Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        ])
        let account = try #require(await dependencies.accountRepository.accounts().first)

        let tagA = Tag(name: "A", colorToken: .blue)
        let tagB = Tag(name: "B", colorToken: .green)
        try await dependencies.tagRepository.upsert([tagA, tagB])

        func txn(_ id: String, _ tagIDs: [UUID]) -> Transaction {
            Transaction(
                id: UUID(),
                accountID: account.id,
                source: .demo,
                externalID: id,
                status: .booked,
                kind: .purchase,
                amount: Money(amount: -Decimal(1), currency: .eur),
                bookedAt: Date(),
                rawDescription: id,
                rawMerchantName: id,
                merchantDisplayName: id,
                tagIDs: tagIDs
            )
        }
        let rows = [
            txn("a+b", [tagA.id, tagB.id]),
            txn("nur-a", []),
            txn("ohne", [])
        ]
        try await dependencies.transactionRepository.upsert(rows)
        // Dieser Tag kommt aus einer Annotation.
        var annotation = TransactionAnnotation.legacyFallback(for: rows[1])
        annotation.tagIDs = [tagA.id]
        try await dependencies.transactionAnnotationRepository.upsert([annotation])

        await model.refresh()
        #expect(model.visibleTransactions.count == 3)

        model.filterTagIDs = [tagA.id]
        #expect(Set(model.visibleTransactions.compactMap(\.externalID)) == ["a+b", "nur-a"])
        model.filterTagIDs = [tagB.id]
        #expect(model.visibleTransactions.map(\.externalID) == ["a+b"])

        model.filterTagIDs = [tagA.id, tagB.id]

        model.tagFilterMode = .any
        #expect(model.visibleTransactions.count == 2)

        model.tagFilterMode = .all
        #expect(model.visibleTransactions.count == 1)
        #expect(model.visibleTransactions.first?.externalID == "a+b")
    }
}
