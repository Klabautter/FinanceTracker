import Foundation
import Testing

@testable import FinanceTracker

@Suite("BudgetContributionCalculator")
struct BudgetContributionCalculatorTests {

    private let calculator = BudgetContributionCalculator()

    private let dec50 = Decimal(string: "50.00")!
    private let dec20 = Decimal(string: "20.00")!
    private let dec30 = Decimal(string: "30.00")!
    private let dec90 = Decimal(string: "90.00")!
    private let dec100 = Decimal(string: "100.00")!

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return c
    }()

    private var period: DateInterval {
        let start = calendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!
        let end = calendar.date(byAdding: .month, value: 1, to: start)!
        return DateInterval(start: start, end: end)
    }

    private let categoryID = UUID()

    private var budget: Budget {
        Budget(name: "Test", amount: 500, categoryIDs: [categoryID])
    }

    private func txn(
        merchant: String,
        amount: Decimal,
        day: Int,
        status: TransactionStatus = .booked,
        kind: TransactionKind = .purchase,
        categoryID: UUID? = nil
    ) -> Transaction {
        Transaction(
            id: UUID(),
            accountID: UUID(),
            source: .demo,
            externalID: UUID().uuidString,
            status: status,
            kind: kind,
            amount: Money(amount: amount, currency: .eur),
            bookedAt: calendar.date(from: DateComponents(year: 2026, month: 3, day: day))!,
            rawDescription: merchant,
            rawMerchantName: merchant,
            merchantDisplayName: merchant,
            categoryID: categoryID
        )
    }

    @Test("Header == Trend: Summe der Contributions")
    func totalEqualsSum() {
        let transactions = [
            txn(merchant: "A", amount: -dec50, day: 2, categoryID: categoryID),
            txn(merchant: "B", amount: -dec30, day: 5, categoryID: categoryID),
            txn(merchant: "C", amount: -dec20, day: 9, categoryID: categoryID)
        ]
        let contributions = calculator.contributions(
            budget: budget,
            transactions: transactions,
            splitLines: [],
            period: period
        )
        #expect(contributions.count == 3)
        #expect(calculator.total(contributions) == dec100)
    }

    @Test("Split: Parent zählt nicht zusätzlich, Split-Lines erscheinen einzeln")
    func splitLines() {
        let lineCategory = UUID()
        let parent = txn(merchant: "Großhandel", amount: -dec90, day: 6)
        let splitLines = [
            TransactionSplitLine(parentTransactionID: parent.id, amount: 60, categoryID: lineCategory),
            TransactionSplitLine(parentTransactionID: parent.id, amount: 30, categoryID: nil, note: "Rest")
        ]

        let contributions = calculator.contributions(
            budget: budget,
            transactions: [parent],
            splitLines: splitLines,
            period: period
        )
        // Keine Line trägt die Kategorie des Budgets,
        // und der Parent selbst wird nicht gezählt.
        #expect(contributions.isEmpty)

        // Budget MIT passender Kategorie zählt nur die passende Line:
        let categorizedBudget = Budget(name: "Kat", amount: 500, categoryIDs: [lineCategory])
        let categorizedContributions = calculator.contributions(
            budget: categorizedBudget,
            transactions: [parent],
            splitLines: splitLines,
            period: period
        )
        #expect(categorizedContributions.count == 1)
        #expect(calculator.total(categorizedContributions) == 60)

        // Salary-Cycle-Budget ohne Kategorien zählt alle Split-Lines:
        let salaryBudget = Budget(
            name: "Gehalt-zu-Gehalt",
            amount: 500,
            periodPolicy: .salaryCycle(recurringIncomeID: UUID())
        )
        let salaryContributions = calculator.contributions(
            budget: salaryBudget,
            transactions: [parent],
            splitLines: splitLines,
            period: period
        )
        #expect(salaryContributions.count == 2)
        #expect(calculator.total(salaryContributions) == 90)
        #expect(salaryContributions.allSatisfy { $0.isSplitLine })
    }
}
