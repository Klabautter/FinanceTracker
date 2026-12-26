import Foundation
import Testing

@testable import FinanceTracker

/// Fester Bezugstag statt der echten Uhr: Ergebnisse hängen nicht vom
/// Testtag ab (Monatswechsel, Sommerzeit).
private let budgetSemanticsNow = Calendar(identifier: .gregorian)
    .date(from: DateComponents(year: 2026, month: 3, day: 15, hour: 12))!

struct BudgetSemanticsTests {
    private let calculator = BudgetCalculator()
    private let calendar = Calendar(identifier: .gregorian)

    private var monthInterval: DateInterval {
        let now = budgetSemanticsNow
        let start = calendar.date(from: calendar.dateComponents([.year, .month], from: now))!
        let end = calendar.date(byAdding: .month, value: 1, to: start)!
        return DateInterval(start: start, end: end)
    }

    private let categoryID = UUID()

    private func txn(
        amount: Decimal,
        kind: TransactionKind = .purchase,
        excluded: Bool = false,
        status: TransactionStatus = .booked
    ) -> Transaction {
        var transaction = Transaction(
            accountID: UUID(),
            source: .demo,
            externalID: UUID().uuidString,
            status: status,
            kind: kind,
            amount: Money(amount: amount, currency: .eur),
            bookedAt: budgetSemanticsNow,
            rawDescription: "x",
            rawMerchantName: "X",
            merchantDisplayName: "X"
        )
        transaction.categoryID = categoryID
        transaction.excludedFromAnalytics = excluded
        return transaction
    }

    private func progress(_ transactions: [Transaction]) -> BudgetProgress {
        let budget = Budget(name: "Testbudget", amount: 100, categoryIDs: [categoryID])
        return calculator.progress(
            budgets: [budget],
            transactions: transactions,
            monthInterval: monthInterval,
            calendar: calendar
        ).first!
    }

    @Test("Excluded Transaktion verbraucht Budget nicht (#39)")
    func excludedDoesNotCount() {
        let progress = progress([
            txn(amount: -Decimal(string: "42.50")!),
            txn(amount: -Decimal(string: "30.00")!, excluded: true)
        ])
        #expect(progress.spent == Decimal(string: "42.50")!)
    }

    @Test("Transfer verbraucht Budget nicht, auch mit Kategorie (#38)")
    func transferDoesNotCount() {
        let progress = progress([
            txn(amount: -Decimal(string: "42.50")!),
            txn(amount: -Decimal(string: "500.00")!, kind: .transfer)
        ])
        #expect(progress.spent == Decimal(string: "42.50")!)
    }

    @Test("Refund reduziert den Verbrauch")
    func refundReduces() {
        let progress = progress([
            txn(amount: -Decimal(string: "42.50")!),
            txn(amount: Decimal(string: "10.00")!, kind: .refund)
        ])
        #expect(progress.spent == Decimal(string: "32.50")!)
    }

    @Test("Cancelled/Reversed zählen nicht")
    func cancelledDoesNotCount() {
        let progress = progress([
            txn(amount: -Decimal(string: "42.50")!),
            txn(amount: -Decimal(string: "20.00")!, status: .cancelled),
            txn(amount: -Decimal(string: "15.00")!, status: .reversed)
        ])
        #expect(progress.spent == Decimal(string: "42.50")!)
    }

    @Test("Buchungen außerhalb des Monats zählen nicht")
    func outsideMonthDoesNotCount() {
        var old = txn(amount: -Decimal(string: "77.00")!)
        old.bookedAt = calendar.date(byAdding: .month, value: -2, to: budgetSemanticsNow)

        let progress = progress([txn(amount: -Decimal(string: "42.50")!), old])
        #expect(progress.spent == Decimal(string: "42.50")!)
    }
}

// MARK: - Budget-Scopes (Roadmap #100)

struct BudgetScopeTests {
    private let calculator = BudgetCalculator()
    private let calendar = Calendar(identifier: .gregorian)

    private var monthInterval: DateInterval {
        let now = budgetSemanticsNow
        let start = calendar.date(from: calendar.dateComponents([.year, .month], from: now))!
        let end = calendar.date(byAdding: .month, value: 1, to: start)!
        return DateInterval(start: start, end: end)
    }

    private func txn(accountID: UUID, amount: Decimal) -> Transaction {
        Transaction(
            accountID: accountID,
            source: .demo,
            externalID: UUID().uuidString,
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -amount, currency: .eur),
            bookedAt: budgetSemanticsNow,
            rawDescription: "x",
            rawMerchantName: "X",
            merchantDisplayName: "X"
        )
    }

    @Test("Account-Scope: nur TXNs des zugewiesenen Kontos zählen (#100)")
    func accountScope() {
        let catID = UUID()
        let inScopeAccount = UUID()
        let budget = Budget(name: "Scoped", amount: 100, categoryIDs: [catID], accountIDs: [inScopeAccount])

        var inScope = txn(accountID: inScopeAccount, amount: 40)
        inScope.categoryID = catID

        var outTxn = txn(accountID: UUID(), amount: 60)
        outTxn.categoryID = catID

        let progress = calculator.progress(
            budgets: [budget],
            transactions: [inScope, outTxn],
            monthInterval: monthInterval,
            calendar: calendar
        ).first!

        #expect(progress.spent == Decimal(40))
    }

    @Test("Kategorie-los: matchedCategory schlägt ohne Zuweisung fehl (Dokumentation)")
    func emptyCategoryScopeCountsNothing() {
        let budget = Budget(name: "No-Cat", amount: 100, categoryIDs: [])
        let progress = calculator.progress(
            budgets: [budget],
            transactions: [txn(accountID: UUID(), amount: 50)],
            monthInterval: monthInterval,
            calendar: calendar
        ).first!
        #expect(progress.spent == 0)
    }
}
