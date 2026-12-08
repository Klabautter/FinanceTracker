import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("Priority 2 workflow and parity")
struct Prio2WorkflowAndParityTests {
    private func dependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    private func transaction(status: TransactionStatus, amount: Decimal, currency: CurrencyCode = .eur) -> Transaction {
        Transaction(accountID: UUID(), source: .demo, status: status,
                    amount: Money(amount: amount, currency: currency), bookedAt: Date())
    }

    @Test("Day and search totals ignore cancelled rows without hiding them")
    func effectiveTotals() {
        let rows = [transaction(status: .booked, amount: -10),
                    transaction(status: .pending, amount: -5),
                    transaction(status: .cancelled, amount: -100),
                    transaction(status: .booked, amount: -7, currency: .usd),
                    transaction(status: .cancelled, amount: -90, currency: .usd)]
        let totals = TransactionDaySection.totals(of: rows)
        #expect(totals == [Money(amount: -15, currency: .eur), Money(amount: -7, currency: .usd)])
        let section = TransactionDaySection.sections(rows).first
        #expect(section?.transactions.count == 5)
        #expect(section?.totals == totals)
        #expect(TransactionDaySection.totals(of: [transaction(status: .cancelled, amount: -1)]).isEmpty)
    }

    @Test("Selected leaf categories remain visible in analytics filter options")
    func analyticsLeafFilter() async throws {
        let deps = try dependencies()
        let parent = Category(name: "Parent", systemIconName: "folder")
        let leaf = Category(name: "Leaf", systemIconName: "leaf", parentID: parent.id)
        try await deps.categoryRepository.upsert([parent, leaf])
        let model = AnalyticsModel(dependencies: deps)
        await model.load()
        #expect(!model.parentCategoriesForFilter.contains { $0.id == leaf.id })
        model.filterCategoryIDs = [leaf.id]
        #expect(model.parentCategoriesForFilter.contains { $0.id == parent.id })
        #expect(model.parentCategoriesForFilter.contains { $0.id == leaf.id })
        model.filterCategoryIDs = []
        #expect(!model.parentCategoriesForFilter.contains { $0.id == leaf.id })
    }

    @Test("Explicit category and period overrides retire the inherited summary")
    func scopeOverrides() async throws {
        let deps = try dependencies()
        let model = TransactionsModel(dependencies: deps)
        let interval = DateInterval(start: Date().addingTimeInterval(-3600), end: Date().addingTimeInterval(3600))
        var query = TransactionQuery()
        query.categoryIDs = [Category.groceries.id]
        query.dateInterval = interval
        let scope = AnalyticsScope(rangeTitle: "Test", query: query, accountNames: [], categoryNames: ["Lebensmittel"], source: nil)
        await model.setAnalyticsScope(scope).value
        #expect(model.inheritedAnalyticsScope != nil)
        model.filterCategoryID = Category.restaurants.id
        #expect(model.inheritedAnalyticsScope == nil)
        #expect(model.monthFilter == interval)
        await model.setAnalyticsScope(scope).value
        model.filterPeriod = .custom
        await model.filterReloadTask?.value
        #expect(model.inheritedAnalyticsScope == nil)
        #expect(model.monthFilter == nil)
    }

    @Test("Month drilldowns preserve explicit category and account filters")
    func monthPreservesExplicitFilters() async throws {
        let deps = try dependencies()
        let model = TransactionsModel(dependencies: deps)
        let accountID = UUID()
        model.filterCategoryID = Category.groceries.id
        model.filterAccountID = accountID
        await model.filterReloadTask?.value
        let interval = DateInterval(start: Date(), duration: 3600)
        await model.setMonthFilter(interval)?.value
        #expect(model.filterCategoryID == Category.groceries.id)
        #expect(model.filterAccountID == accountID)
        await model.setMonthFilter(nil)?.value
        #expect(model.filterCategoryID == Category.groceries.id)
        #expect(model.filterAccountID == accountID)
    }

    @Test("Legacy budget parents are visible and removable, never invisibly selected")
    func legacyBudgetCategories() async throws {
        let deps = try dependencies()
        let parent = Category(name: "Legacy", systemIconName: "folder")
        let leaf = Category(name: "Child", systemIconName: "leaf", parentID: parent.id)
        try await deps.categoryRepository.upsert([parent, leaf])
        let budget = Budget(name: "Budget", amount: 100, categoryIDs: [parent.id, leaf.id])
        let model = AddBudgetModel(dependencies: deps, editing: budget)
        await model.load()
        #expect(model.legacyCategoryIDs == [parent.id])
        #expect(model.legacyCategoryName(for: parent.id) == parent.name)
        #expect(!model.leafCategories.contains { $0.id == parent.id })
        model.toggleCategory(parent.id)
        #expect(model.legacyCategoryIDs.isEmpty)
        #expect(await model.save())
        let saved = try await deps.budgetRepository.budgets().first { $0.id == budget.id }
        #expect(saved?.categoryIDs == [leaf.id])
        #expect(model.limitTitle == String(localized: "Monatliches Limit"))
        model.useSalaryCycle = true
        #expect(model.limitTitle == String(localized: "Limit pro Zyklus"))
    }

    @Test("Committed import retains exact row issues until dismissed or a new import starts")
    func committedImportIssues() async throws {
        let deps = try dependencies()
        try await deps.accountRepository.upsert([
            Account(name: "Import", type: .checking, currency: .eur, source: .csvImport)
        ])
        let model = ImportModel(dependencies: deps)
        await model.loadAccounts()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("prio2-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: url) }
        try """
        date,description,amount,currency
        2026-10-01,Valid purchase,-12.50,EUR
        2026-10-02,Invalid purchase,invalid,EUR
        """.write(to: url, atomically: true, encoding: .utf8)
        await model.prepareFile(at: url)
        let prepared = try #require(model.preparedImport)
        #expect(!prepared.issues.isEmpty)
        let issues = prepared.issues
        await model.confirmImport()
        guard case .completed = model.phase else {
            Issue.record("Import should complete")
            return
        }
        #expect(model.preparedImport == nil)
        #expect(model.lastCommittedIssues == issues)
        #expect(model.lastCommittedIssueCount == issues.count)
        model.dismissCommittedIssues()
        #expect(model.lastCommittedIssues.isEmpty)
        // A new import also clears diagnostics without requiring an explicit dismissal.
        try FileManager.default.removeItem(at: url)
        try """
        date,description,amount,currency
        2026-10-03,Another purchase,-15.50,EUR
        2026-10-04,Invalid purchase,invalid,EUR
        """.write(to: url, atomically: true, encoding: .utf8)
        await model.prepareFile(at: url)
        await model.confirmImport()
        #expect(!model.lastCommittedIssues.isEmpty)
        let nextURL = FileManager.default.temporaryDirectory.appendingPathComponent("prio2-next-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: nextURL) }
        try """
        date,description,amount,currency
        2026-10-05,Fresh purchase,-9.90,EUR
        """.write(to: nextURL, atomically: true, encoding: .utf8)
        await model.prepareFile(at: nextURL)
        #expect(model.lastCommittedIssues.isEmpty)
    }

    @Test("Category drilldown rows and summary use only their matching split portion")
    func splitDrilldownPortion() async throws {
        let deps = try dependencies()
        let parent = Category(name: "Parent", systemIconName: "folder")
        let leaf = Category(name: "Child", systemIconName: "leaf", parentID: parent.id)
        let other = Category(name: "Other", systemIconName: "star")
        try await deps.categoryRepository.upsert([parent, leaf, other])
        let account = Account(name: "Split", type: .checking, currency: .eur, source: .demo)
        try await deps.accountRepository.upsert([account])
        let row = Transaction(accountID: account.id, source: .demo, status: .booked,
                              amount: Money(amount: -100, currency: .eur), bookedAt: Date(), categoryID: other.id)
        try await deps.transactionRepository.upsert([row])
        try await deps.transactionSplitRepository.replaceAll(parentTransactionID: row.id, with: [
            TransactionSplitLine(parentTransactionID: row.id, amount: 30, categoryID: leaf.id),
            TransactionSplitLine(parentTransactionID: row.id, amount: 70, categoryID: other.id)
        ])
        let model = CategoryDrilldownModel(categoryID: parent.id,
                                          dateInterval: DateInterval(start: Date().addingTimeInterval(-3600), duration: 7200),
                                          currency: .eur, dependencies: deps)
        await model.load()
        #expect(model.transactions.count == 1)
        #expect(model.hasSplitPortion(row.id))
        #expect(model.displayTransaction(for: row).amount == Money(amount: -30, currency: .eur))
        #expect(model.totals == [Money(amount: -30, currency: .eur)])
        #expect(model.transactions.first?.amount == row.amount)
    }
}
