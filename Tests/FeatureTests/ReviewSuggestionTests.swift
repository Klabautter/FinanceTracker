import Foundation
import Testing

@testable import FinanceTracker

/// Verlauf-Vorschläge in der Prüfliste: Offene „REWE“-Buchungen bekommen
/// „Lebensmittel“ per 1 Klick, Bulk räumt alles ab. Eine Händler-Regel
/// entsteht nur mit ausdrücklichem Scope `.merchant`.
@MainActor
@Suite("ReviewSuggestions")
struct ReviewSuggestionTests {
    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    private func seed() async throws -> (AppDependencies, FinanceTracker.Category) {
        let dependencies = try makeDependencies()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let food = Category(name: "Lebensmittel", systemIconName: "cart")
        try await dependencies.categoryRepository.upsert([food])

        func txn(merchant: String, categoryID: UUID?) -> Transaction {
            Transaction(
                accountID: account.id,
                source: .manual,
                status: .booked,
                kind: .purchase,
                amount: Money(amount: -12, currency: .eur),
                bookedAt: Date(),
                rawDescription: merchant,
                rawMerchantName: merchant,
                merchantDisplayName: merchant,
                categoryID: categoryID
            )
        }

        try await dependencies.transactionRepository.upsert([
            txn(merchant: "REWE 111", categoryID: food.id),
            txn(merchant: "REWE 222", categoryID: food.id),
            txn(merchant: "REWE 333", categoryID: food.id),
            txn(merchant: "REWE 444", categoryID: nil),
            txn(merchant: "REWE 555", categoryID: nil),
        ])
        return (dependencies, food)
    }

    @Test("Offene Händler-Buchungen bekommen einen Vorschlag")
    func suggestionsAppear() async throws {
        let (dependencies, food) = try await seed()
        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()

        #expect(model.entries(for: .categorize).count == 2)
        #expect(model.suggestions.count == 2)
        for entry in model.entries(for: .categorize) {
            let suggestion = try #require(model.suggestionCategory(for: entry))
            #expect(suggestion.0.id == food.id)
            #expect(suggestion.1 == 3)
        }
        #expect(model.suggestedCategorizeEntries.count == 2)
    }

    @Test("Alle Vorschläge übernehmen mit Händler-Scope räumt ab und merkt die Regel")
    func acceptAllClearsAndRemembers() async throws {
        let (dependencies, food) = try await seed()
        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        #expect(model.suggestedCategorizeEntries.count == 2)

        await model.acceptAllSuggestions(scope: .merchant)

        #expect(model.entries(for: .categorize).isEmpty)
        let rules = try await dependencies.ruleRepository.rules()
        #expect(rules.contains { $0.origin == .user && $0.categoryID == food.id })

        var query = TransactionQuery()
        query.searchText = "REWE"
        let stored = try await dependencies.transactionRepository.transactions(matching: query)
        #expect(stored.count == 5)
        #expect(stored.allSatisfy { $0.categoryID == food.id })
    }

    @Test("Standard: Einzelner Vorschlag gilt nur für diese Buchung, ohne Regel")
    func acceptSingleOnlyTouchesTransaction() async throws {
        let (dependencies, food) = try await seed()
        let rulesBefore = try await dependencies.ruleRepository.rules()
        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        let entry = try #require(model.entries(for: .categorize).first)
        let sibling = try #require(model.entries(for: .categorize).last)
        #expect(entry.id != sibling.id)

        await model.acceptSuggestion(entry)

        #expect(try await dependencies.transactionRepository.transaction(id: entry.id)?.categoryID == food.id)
        #expect(try await dependencies.transactionRepository.transaction(id: sibling.id)?.categoryID == nil)
        #expect(model.entries(for: .categorize).map(\.id) == [sibling.id])
        #expect(Set(try await dependencies.ruleRepository.rules()) == Set(rulesBefore))
    }

    @Test("Standard: Sammelaktion ordnet alle Buchungen desselben Händlers zu, vorhandene Regel bleibt")
    func acceptAllKeepsRules() async throws {
        let (dependencies, food) = try await seed()
        let other = Category(name: "Haushalt", systemIconName: "house")
        try await dependencies.categoryRepository.upsert([other])
        let rule = CategoryRule(priority: 0, condition: .merchantContains("REWE"), categoryID: other.id, origin: .user)
        try await dependencies.ruleRepository.upsert([rule])
        let rulesBefore = try await dependencies.ruleRepository.rules()
        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        let ids = Set(model.bulkAcceptableEntries.map(\.id))
        #expect(ids.count == 2)
        let revisionBefore = dependencies.changeTracker.revision

        await model.acceptAllSuggestions()

        let stored = try await dependencies.transactionRepository.transactions(ids: ids)
        #expect(stored.count == 2)
        #expect(stored.allSatisfy { $0.categoryID == food.id })
        #expect(model.entries(for: .categorize).isEmpty)
        #expect(model.actionError == nil)
        #expect(!model.isAcceptingAllSuggestions)
        #expect(Set(try await dependencies.ruleRepository.rules()) == Set(rulesBefore))
        #expect(dependencies.changeTracker.revision == revisionBefore + 1)
    }

    @Test("Gleichzeitig doppelt ausgelöste Sammelaktion ergibt einen Undo-Schritt")
    func concurrentAcceptAllRunsOnce() async throws {
        let (dependencies, _) = try await seed()
        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()

        async let first: Void = model.acceptAllSuggestions()
        async let second: Void = model.acceptAllSuggestions()
        _ = await (first, second)

        #expect(model.entries(for: .categorize).isEmpty)
        await model.undoReview()
        #expect(model.entries(for: .categorize).count == 2)
        #expect(!dependencies.undoService.canUndo)
    }

    @Test("Sammelaktion überschreibt keine inzwischen anders zugeordnete Buchung")
    func acceptAllSkipsStaleEntries() async throws {
        let (dependencies, food) = try await seed()
        let other = Category(name: "Haushalt", systemIconName: "house")
        try await dependencies.categoryRepository.upsert([other])
        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        let entries = model.bulkAcceptableEntries
        let changedID = try #require(entries.first?.id)
        let openID = try #require(entries.last?.id)
        var changed = try #require(await dependencies.transactionRepository.transaction(id: changedID))
        changed.categoryID = other.id
        try await dependencies.transactionRepository.upsert([changed])

        await model.acceptAllSuggestions()

        #expect(try await dependencies.transactionRepository.transaction(id: changedID)?.categoryID == other.id)
        #expect(try await dependencies.transactionRepository.transaction(id: openID)?.categoryID == food.id)
        #expect(model.entries(for: .categorize).isEmpty)
        await model.undoReview()
        #expect(try await dependencies.transactionRepository.transaction(id: changedID)?.categoryID == other.id)
        #expect(try await dependencies.transactionRepository.transaction(id: openID)?.categoryID == nil)
    }

    @Test("Ohne Verlauf kein Vorschlag, Menü bleibt")
    func noHistoryNoSuggestion() async throws {
        let dependencies = try makeDependencies()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.categoryRepository.upsert([
            Category(name: "Lebensmittel", systemIconName: "cart")
        ])
        try await dependencies.transactionRepository.upsert([
            Transaction(
                accountID: account.id,
                source: .manual,
                status: .booked,
                kind: .purchase,
                amount: Money(amount: -12, currency: .eur),
                bookedAt: Date(),
                rawDescription: "Unbekannter Laden 7",
                rawMerchantName: "Unbekannter Laden 7",
                merchantDisplayName: "Unbekannter Laden 7"
            )
        ])

        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        #expect(model.entries(for: .categorize).count == 1)
        #expect(model.suggestions.isEmpty)
        #expect(model.suggestedCategorizeEntries.isEmpty)
    }
}
