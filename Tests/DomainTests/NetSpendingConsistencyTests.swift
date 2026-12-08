import Foundation
import Testing

@testable import FinanceTracker

/// Regel 28: Übersicht (Hero/Tempo), Kennzahlen, Analyse-Aufschlüsselungen
/// und Budgets zeigen dieselben Nettoausgaben nach Erstattungen.
struct NetSpendingConsistencyTests {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return c
    }()
    private let calculator = AnalyticsCalculator(baseCurrency: .eur)
    private let accountID = UUID()

    private var month: DateInterval {
        let start = calendar.date(from: DateComponents(year: 2026, month: 8, day: 1))!
        return DateInterval(start: start, end: calendar.date(byAdding: .month, value: 1, to: start)!)
    }

    private func txn(
        _ kind: TransactionKind,
        _ amount: Decimal,
        day: Int,
        categoryID: UUID?,
        merchant: String = "Shop",
        currency: CurrencyCode = .eur
    ) -> Transaction {
        var transaction = Transaction(
            accountID: accountID,
            source: .demo,
            externalID: UUID().uuidString,
            status: .booked,
            kind: kind,
            amount: Money(amount: amount, currency: currency),
            bookedAt: calendar.date(from: DateComponents(year: 2026, month: 8, day: day, hour: 10)),
            rawDescription: merchant,
            rawMerchantName: merchant,
            merchantDisplayName: merchant
        )
        transaction.categoryID = categoryID
        return transaction
    }

    private func pace(_ snapshot: AnalyticsSnapshot) -> SpendingPace {
        SpendingPace.make(
            currentDaily: snapshot.dailySpending,
            currentInterval: month,
            previousDaily: [],
            previousInterval: nil,
            now: calendar.date(from: DateComponents(year: 2026, month: 8, day: 31, hour: 12))!,
            calendar: calendar
        )
    }

    private func budgetSpent(_ budget: Budget, _ transactions: [Transaction], splits: [TransactionSplitLine] = []) -> Decimal {
        let calculator = BudgetContributionCalculator()
        return calculator.total(calculator.contributions(
            budget: budget,
            transactions: transactions,
            splitLines: splits,
            period: month,
            calendar: calendar
        ))
    }

    @Test("Kauf −100 € und Erstattung +40 €: überall 60 €")
    func purchaseAndRefundAreNetEverywhere() {
        let category = Category(name: "Kleidung", systemIconName: "tshirt")
        let transactions = [
            txn(.purchase, -100, day: 3, categoryID: category.id),
            txn(.refund, 40, day: 12, categoryID: category.id)
        ]

        let snapshot = calculator.snapshot(transactions: transactions, categories: [category], calendar: calendar)
        let budget = Budget(name: "Kleidung", amount: 200, categoryIDs: [category.id])

        #expect(snapshot.totalSpending == 60)
        #expect(snapshot.spendingByCategory.map(\.amount) == [60])
        #expect(snapshot.spendingByMerchant.map(\.amount) == [60])
        #expect(budgetSpent(budget, transactions) == 60)
        #expect(snapshot.dailySpending.reduce(Decimal(0)) { $0 + $1.amount } == 60)
        #expect(pace(snapshot).currentTotal == 60)
        // Der Erstattungstag mindert den Verlauf, statt ihn zu ignorieren.
        #expect(snapshot.dailySpending.map(\.amount) == [100, -40])
    }

    @Test("Cashback mindert Aufschlüsselung, Budget und Tempo gleichermaßen")
    func cashbackIsNetEverywhere() {
        let category = Category(name: "Lebensmittel", systemIconName: "cart")
        let transactions = [
            txn(.purchase, -50, day: 2, categoryID: category.id),
            txn(.cashback, 5, day: 2, categoryID: category.id)
        ]

        let snapshot = calculator.snapshot(transactions: transactions, categories: [category], calendar: calendar)
        let budget = Budget(name: "Lebensmittel", amount: 300, categoryIDs: [category.id])

        #expect(snapshot.totalSpending == 45)
        #expect(snapshot.spendingByCategory.first?.amount == 45)
        #expect(budgetSpent(budget, transactions) == 45)
        #expect(snapshot.dailySpending.map(\.amount) == [45])
        #expect(pace(snapshot).currentTotal == 45)
    }

    @Test("Split-Kauf und Erstattung bleiben je Kategorie konsistent mit Budgets")
    func splitPurchaseAndRefundStayConsistent() {
        let food = Category(name: "Lebensmittel", systemIconName: "cart")
        let household = Category(name: "Haushalt", systemIconName: "house")
        let purchase = txn(.purchase, -100, day: 4, categoryID: food.id)
        let refund = txn(.refund, 30, day: 9, categoryID: food.id)
        let splits = [
            TransactionSplitLine(parentTransactionID: purchase.id, amount: 70, categoryID: food.id),
            TransactionSplitLine(parentTransactionID: purchase.id, amount: 30, categoryID: household.id),
            TransactionSplitLine(parentTransactionID: refund.id, amount: 20, categoryID: food.id),
            TransactionSplitLine(parentTransactionID: refund.id, amount: 10, categoryID: household.id)
        ]
        let transactions = [purchase, refund]

        let snapshot = calculator.snapshot(
            transactions: transactions,
            categories: [food, household],
            calendar: calendar,
            splitLines: splits
        )

        #expect(snapshot.totalSpending == 70)
        #expect(snapshot.spendingByCategory.first { $0.categoryID == food.id }?.amount == 50)
        #expect(snapshot.spendingByCategory.first { $0.categoryID == household.id }?.amount == 20)
        #expect(budgetSpent(Budget(name: "F", amount: 500, categoryIDs: [food.id]), transactions, splits: splits) == 50)
        #expect(budgetSpent(Budget(name: "H", amount: 500, categoryIDs: [household.id]), transactions, splits: splits) == 20)
        #expect(pace(snapshot).currentTotal == 70)
    }

    @Test("Fremdwährungs-Erstattung wird wie im Budget umgerechnet und netto gezählt")
    func foreignRefundIsConvertedAndNet() {
        let converter = CurrencyConverter(eurPerUnit: [.usd: Decimal(string: "0.90")!])
        let calculator = AnalyticsCalculator(baseCurrency: .eur, converter: converter)
        let category = Category(name: "Reisen", systemIconName: "airplane")
        let transactions = [
            txn(.purchase, -100, day: 5, categoryID: category.id, currency: .usd),
            txn(.refund, 50, day: 6, categoryID: category.id, currency: .usd)
        ]

        let snapshot = calculator.snapshot(transactions: transactions, categories: [category], calendar: calendar)
        let budgetCalculator = BudgetContributionCalculator(converter: converter)
        let budgetSpent = budgetCalculator.total(budgetCalculator.contributions(
            budget: Budget(name: "Reisen", amount: 500, categoryIDs: [category.id]),
            transactions: transactions,
            splitLines: [],
            period: month,
            calendar: calendar
        ))

        #expect(snapshot.totalSpending == 45)
        #expect(snapshot.spendingByCategory.first?.amount == 45)
        #expect(budgetSpent == 45)
        #expect(pace(snapshot).currentTotal == 45)
    }

    @Test("Erstattungsüberschuss: kein negativer Posten in Diagramm/Top-Listen, Tempo bleibt = Summe")
    func refundSurplusIsHiddenInBreakdownsButKeptInTotals() {
        let clothing = Category(name: "Kleidung", systemIconName: "tshirt")
        let food = Category(name: "Lebensmittel", systemIconName: "cart")
        let transactions = [
            txn(.purchase, -80, day: 3, categoryID: food.id, merchant: "Markt"),
            // Erstattung eines Kaufs aus dem Vormonat.
            txn(.refund, 30, day: 10, categoryID: clothing.id, merchant: "Mode")
        ]

        let snapshot = calculator.snapshot(transactions: transactions, categories: [clothing, food], calendar: calendar)

        #expect(snapshot.totalSpending == 50)
        #expect(snapshot.spendingByCategory.map(\.categoryID) == [food.id])
        #expect(snapshot.spendingByCategory.allSatisfy { $0.amount > 0 })
        #expect(snapshot.spendingByMerchant.map(\.name) == ["Markt"])
        #expect(pace(snapshot).currentTotal == snapshot.totalSpending)
    }

    @Test("Erstattung und Kauf am selben Tag gleichen sich aus: kein Null-Tag")
    func fullyRefundedDayHasNoEntry() {
        let category = Category(name: "Kleidung", systemIconName: "tshirt")
        let transactions = [
            txn(.purchase, -40, day: 7, categoryID: category.id),
            txn(.refund, 40, day: 7, categoryID: category.id)
        ]

        let snapshot = calculator.snapshot(transactions: transactions, categories: [category], calendar: calendar)

        #expect(snapshot.totalSpending == 0)
        #expect(snapshot.dailySpending.isEmpty)
        #expect(snapshot.spendingByCategory.isEmpty)
        #expect(pace(snapshot).currentTotal == 0)
    }

    @Test("Kategorie-Filter zählt Erstattungen der gewählten Kategorie mit")
    func categoryScopeKeepsRefunds() {
        let food = Category(name: "Lebensmittel", systemIconName: "cart")
        let other = Category(name: "Sonstiges", systemIconName: "tag")
        let transactions = [
            txn(.purchase, -60, day: 2, categoryID: food.id),
            txn(.refund, 15, day: 4, categoryID: food.id),
            txn(.purchase, -99, day: 5, categoryID: other.id)
        ]

        let snapshot = calculator.snapshot(
            transactions: transactions,
            categories: [food, other],
            calendar: calendar,
            categoryIDs: [food.id]
        )

        #expect(snapshot.totalSpending == 45)
        #expect(snapshot.spendingByCategory.map(\.amount) == [45])
        #expect(pace(snapshot).currentTotal == 45)
    }
}
