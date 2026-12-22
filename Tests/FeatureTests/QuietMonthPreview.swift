#if DEBUG
import Foundation
import Testing

@testable import FinanceTracker

/// Laufender Monat ohne Importfehler, offene Prüfungen und Auffälligkeiten:
/// der Normalfall der Übersicht, für Test und Galerie.
@MainActor
func quietMonthPreview() async throws -> AppDependencies {
    let store = try SwiftDataStore(inMemory: true)
    let dependencies = AppDependencies.make(
        container: store.container, baseCurrency: .eur, userDefaultsSuiteName: "QuietMonth-\(UUID().uuidString)"
    )
    let account = Account(name: "Girokonto", type: .checking, currency: .eur, source: .manual)
    try await dependencies.accountRepository.upsert([account])
    let categories = [
        Category(name: "Miete", systemIconName: "house", colorToken: .blue),
        Category(name: "Lebensmittel", systemIconName: "cart", colorToken: .green),
    ]
    try await dependencies.categoryRepository.upsert(categories)
    try await dependencies.budgetRepository.upsert([
        Budget(name: "Lebensmittel", amount: 900, categoryIDs: [categories[1].id])
    ])
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: Date())
    let month = try #require(calendar.dateInterval(of: .month, for: today))
    let previous = try #require(calendar.date(byAdding: .month, value: -1, to: month.start))
    var transactions: [Transaction] = []
    func add(_ merchant: String, _ amount: Decimal, _ category: FinanceTracker.Category, _ date: Date) {
        transactions.append(Transaction(
            accountID: account.id, source: .manual, externalID: "quiet-\(transactions.count)",
            status: .booked, kind: .purchase, amount: Money(amount: -amount, currency: .eur),
            bookedAt: date, rawDescription: merchant, rawMerchantName: merchant, merchantDisplayName: merchant,
            categoryID: category.id
        ))
    }
    for start in [previous, month.start] {
        add("Hausverwaltung", 850, categories[0], start)
        for week in 0..<4 {
            let day = try #require(calendar.date(byAdding: .day, value: week * 6 + 1, to: start))
            if day <= today { add("REWE", 40 + Decimal(week), categories[1], day) }
        }
    }
    try await dependencies.transactionRepository.upsert(transactions)
    return dependencies
}

@MainActor
@Suite("Übersicht ohne Hinweise")
struct QuietMonthTests {
    @Test("Ohne Anlass gibt es weder Knöpfe noch Hinweise")
    func hasNothingToReport() async throws {
        let model = DashboardModel(dependencies: try await quietMonthPreview())
        await model.load()
        #expect(model.lastImportBatch == nil)
        #expect(model.reviewSummary.totalCount == 0)
        #expect(model.homeHighlights.isEmpty)
        #expect(model.insights.isEmpty)
        #expect(model.snapshot?.transactionCount ?? 0 > 0)
    }
}
#endif
