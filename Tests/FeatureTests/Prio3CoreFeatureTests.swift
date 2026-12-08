import Foundation
import SwiftData
import Testing
@testable import FinanceTracker

@MainActor
@Suite("Prio3 core feature consistency")
struct Prio3CoreFeatureTests {
    @Test("Category shares handle zero totals and round decimal percentages")
    func categoryShares() {
        #expect(SpendingShare.fraction(25, total: 100) == 0.25)
        #expect(SpendingShare.fraction(10, total: 0) == 0)
        #expect(SpendingShare.percent(1, total: 6) == 17)
        #expect(SpendingShare.percent(1, total: -1) == 0)
    }

    @Test("Foreign refund rows use the same explicit conversion as category totals")
    func convertedRefundRows() throws {
        let category = Category(name: "Reise", systemIconName: "airplane")
        let purchase = Transaction(accountID: UUID(), source: .manual, kind: .purchase,
                                   amount: Money(amount: -100, currency: .usd), categoryID: category.id)
        let refund = Transaction(accountID: purchase.accountID, source: .manual, kind: .refund,
                                 amount: Money(amount: 40, currency: .usd), categoryID: category.id)
        let calculator = AnalyticsCalculator(baseCurrency: .eur,
            converter: CurrencyConverter(eurPerUnit: [.usd: Decimal(string: "0.9")!]))
        let rows = calculator.spendingRowsContributing(to: [category.id], transactions: [purchase, refund])
        let snapshot = calculator.snapshot(transactions: [purchase, refund], categories: [category])
        #expect(rows.allSatisfy { $0.amount.currency == .eur })
        #expect(rows.reduce(Decimal.zero) { $0 + $1.amount.amount } == snapshot.spendingByCategory.first?.amount)
        #expect(rows.first { $0.id == refund.id }?.amount.amount == -36)
    }

    @Test("Refund and cashback drilldown sums equal category and merchant cards")
    func netDrilldownsMatchCards() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let deps = AppDependencies.make(container: store.container, baseCurrency: .eur,
            fxRateProvider: ECBFXRateProvider(transport: MerchantDetailModelTests.FailingTransport(), cacheURL: nil))
        let category = Category(name: "Einkauf", systemIconName: "cart")
        let other = Category(name: "Andere", systemIconName: "star")
        let account = Account(name: "Test", type: .checking, currency: .eur, source: .manual)
        try await deps.categoryRepository.upsert([category, other])
        try await deps.accountRepository.upsert([account])
        let now = Date()
        let interval = DateInterval(start: now.addingTimeInterval(-3600), duration: 7200)
        func row(_ amount: Decimal, kind: TransactionKind) -> Transaction {
            Transaction(accountID: account.id, source: .manual, status: .booked, kind: kind,
                        amount: Money(amount: amount, currency: .eur), bookedAt: now,
                        rawMerchantName: "Markt", categoryID: other.id)
        }
        let purchase = row(-100, kind: .purchase)
        let refund = row(40, kind: .refund)
        let cashback = row(10, kind: .cashback)
        let transactions = [purchase, refund, cashback]
        let splits = transactions.flatMap { transaction in
            [TransactionSplitLine(parentTransactionID: transaction.id,
                                  amount: abs(transaction.amount.amount) / 2, categoryID: category.id),
             TransactionSplitLine(parentTransactionID: transaction.id,
                                  amount: abs(transaction.amount.amount) / 2, categoryID: other.id)]
        }
        try await deps.transactionRepository.upsert(transactions)
        try await deps.transactionSplitRepository.upsert(splits)
        let calculator = AnalyticsCalculator(baseCurrency: .eur)
        let snapshot = calculator.snapshot(transactions: transactions, categories: [category, other],
                                           splitLines: splits, categoryIDs: [category.id])
        let categoryTotal = try #require(snapshot.spendingByCategory.first { $0.categoryID == category.id })
        let merchantTotal = try #require(snapshot.spendingByMerchant.first)
        let scope = AnalyticsScope(rangeTitle: "Test", query: TransactionQuery(dateInterval: interval,
                                   categoryIDs: [category.id]), accountNames: [], categoryNames: [], source: nil)
        let categoryDetail = CategoryDrilldownModel(categoryID: category.id, dateInterval: interval,
                                                   currency: .eur, dependencies: deps, pageSize: 1)
        await categoryDetail.load()
        while categoryDetail.canLoadMore { await categoryDetail.loadNextPage() }
        #expect(categoryDetail.transactions.count == 3)
        #expect(categoryDetail.totals == [Money(amount: -categoryTotal.amount, currency: .eur)])
        #expect(categoryDetail.displayTransaction(for: refund).amount.amount == 20)
        #expect(categoryDetail.displayTransaction(for: purchase).amount.amount == -50)
        #expect(calculator.transactionIDsContributing(to: [category.id], transactions: transactions,
                                                      splitLines: splits) == Set(transactions.map(\.id)))
        let merchantDetail = MerchantDetailModel(merchantName: "Markt", scope: scope, dependencies: deps)
        await merchantDetail.load()
        #expect(merchantDetail.total == merchantTotal.amount)
        #expect(merchantDetail.total == categoryTotal.amount)
        #expect(merchantDetail.total == 25)
        let amounts = try merchantDetail.transactions.map {
            try #require(merchantDetail.rowAmounts(for: $0)).baseAmount
        }
        #expect(amounts.allSatisfy { $0.currency == .eur })
        #expect(amounts.reduce(Decimal.zero) { $0 + $1.amount } == -merchantTotal.amount)
    }
}
