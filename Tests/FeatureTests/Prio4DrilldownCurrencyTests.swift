import Foundation
import SwiftData
import Testing
@testable import FinanceTracker

@MainActor
@Suite("Prio4 drilldown currencies")
struct Prio4DrilldownCurrencyTests {
    struct FixedRates: FXRateProvider {
        func snapshot() async -> FXRateSnapshot {
            FXRateSnapshot(eurPerUnit: [.usd: Decimal(string: "0.9")!], source: .live)
        }
    }

    @Test("Both sheets expose signed base and original shares matching their cards", arguments: [false, true])
    func convertedRows(split: Bool) async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur,
                                                fxRateProvider: FixedRates())
        let account = Account(name: "Test", type: .checking, currency: .eur, source: .manual)
        let category = Category(name: "Einkauf", systemIconName: "cart")
        let other = Category(name: "Andere", systemIconName: "star")
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.categoryRepository.upsert([category, other])
        let now = Date()
        let interval = DateInterval(start: now.addingTimeInterval(-3600), duration: 7200)
        func transaction(_ amount: Decimal, currency: CurrencyCode, kind: TransactionKind) -> Transaction {
            Transaction(accountID: account.id, source: .manual, status: .booked, kind: kind,
                        amount: Money(amount: amount, currency: currency), bookedAt: now,
                        rawMerchantName: "Markt", categoryID: category.id)
        }
        let purchase = transaction(-100, currency: .usd, kind: .purchase)
        let refund = transaction(40, currency: .usd, kind: .refund)
        let cashback = transaction(10, currency: .usd, kind: .cashback)
        let domestic = transaction(-20, currency: .eur, kind: .purchase)
        let missing = transaction(-300, currency: CurrencyCode("XYZ"), kind: .purchase)
        let transactions = [purchase, refund, cashback, domestic, missing]
        let lines: [TransactionSplitLine] = split ? transactions.flatMap { transaction in
            [TransactionSplitLine(parentTransactionID: transaction.id,
                                  amount: abs(transaction.amount.amount) / 2, categoryID: category.id),
             TransactionSplitLine(parentTransactionID: transaction.id,
                                  amount: abs(transaction.amount.amount) / 2, categoryID: other.id)]
        } : []
        try await dependencies.transactionRepository.upsert(transactions)
        try await dependencies.transactionSplitRepository.upsert(lines)
        let scope = AnalyticsScope(rangeTitle: "Test",
            query: TransactionQuery(dateInterval: interval, categoryIDs: [category.id]),
            accountNames: [], categoryNames: [], source: nil)
        let calculator = AnalyticsCalculator(baseCurrency: .eur, converter: await FixedRates().converter())
        let snapshot = calculator.snapshot(transactions: transactions, categories: [category, other],
                                           splitLines: lines, categoryIDs: [category.id])
        let card = try #require(snapshot.spendingByCategory.first { $0.categoryID == category.id })
        let merchantCard = try #require(snapshot.spendingByMerchant.first)
        let categoryModel = CategoryDrilldownModel(categoryID: category.id, dateInterval: interval,
            currency: .eur, dependencies: dependencies, pageSize: 1)
        await categoryModel.load()
        while categoryModel.canLoadMore { await categoryModel.loadNextPage() }
        let merchantModel = MerchantDetailModel(merchantName: "Markt", scope: scope, dependencies: dependencies)
        await merchantModel.load()
        #expect(categoryModel.loadState == .loaded)
        #expect(merchantModel.loadState == .loaded)
        #expect(Set(categoryModel.transactions.map(\.id)) == [purchase.id, refund.id, cashback.id, domestic.id])
        #expect(Set(merchantModel.transactions.map(\.id)) == Set(categoryModel.transactions.map(\.id)))
        #expect(merchantModel.convertedCurrencies == [.usd])
        #expect(merchantModel.excludedCurrencies == [CurrencyCode("XYZ")])
        #expect(categoryModel.rowAmounts(for: missing) == nil)
        #expect(merchantModel.rowAmounts(for: missing) == nil)
        let divisor: Decimal = split ? 2 : 1
        for (transaction, expectedBase, expectedOriginal) in [
            (purchase, Decimal(-90), Decimal(-100)),
            (refund, Decimal(36), Decimal(40)),
            (cashback, Decimal(9), Decimal(10))
        ] {
            let categoryAmounts = try #require(categoryModel.rowAmounts(for: transaction))
            let merchantAmounts = try #require(merchantModel.rowAmounts(for: transaction))
            #expect(categoryAmounts == merchantAmounts)
            #expect(categoryAmounts.baseAmount == Money(amount: expectedBase / divisor, currency: .eur))
            #expect(categoryAmounts.originalAmount == Money(amount: expectedOriginal / divisor, currency: .usd))
        }
        let domesticCategory = try #require(categoryModel.rowAmounts(for: domestic))
        let domesticMerchant = try #require(merchantModel.rowAmounts(for: domestic))
        #expect(domesticCategory == domesticMerchant)
        #expect(domesticCategory.baseAmount == Money(amount: -20 / divisor, currency: .eur))
        #expect(domesticCategory.originalAmount == nil)
        let categoryAmounts = try categoryModel.transactions.map { try #require(categoryModel.rowAmounts(for: $0)).baseAmount }
        let merchantAmounts = try merchantModel.transactions.map { try #require(merchantModel.rowAmounts(for: $0)).baseAmount }
        #expect(categoryAmounts.allSatisfy { $0.currency == .eur })
        #expect(merchantAmounts.allSatisfy { $0.currency == .eur })
        #expect(categoryAmounts.reduce(Decimal.zero) { $0 + $1.amount } == -card.amount)
        #expect(categoryModel.totals == [Money(amount: -card.amount, currency: .eur)])
        #expect(merchantModel.total == merchantCard.amount)
        #expect(merchantModel.total == card.amount)
        #expect(merchantAmounts.reduce(Decimal.zero) { $0 + $1.amount } == -(try #require(merchantModel.total)))
    }
}
