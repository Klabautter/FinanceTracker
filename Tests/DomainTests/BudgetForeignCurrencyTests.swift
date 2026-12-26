import Foundation
import Testing

@testable import FinanceTracker

/// Budgets, Analytics und Forecast konsumieren dieselbe
/// effektive Transaktions-Semantik. Fremdwährungen werden zum Referenzkurs
/// umgerechnet (Produkt-Entscheid 29.08.2026), ohne Kurs ausgeschlossen
/// und gemeldet (§17: kein stiller Fallback).
@Suite("BudgetForeignCurrency")
struct BudgetForeignCurrencyTests {

    private let calculator = BudgetContributionCalculator()

    private let calendar = Calendar.berlin

    private var period: DateInterval {
        let start = calendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!
        let end = calendar.date(byAdding: .month, value: 1, to: start)!
        return DateInterval(start: start, end: end)
    }

    private let categoryID = UUID()
    private let otherCategoryID = UUID()

    private var eurBudget: Budget {
        Budget(name: "Reisen", amount: 500, currency: .eur, categoryIDs: [categoryID])
    }

    private func txn(
        merchant: String,
        amount: Decimal,
        currency: CurrencyCode,
        day: Int,
        kind: TransactionKind = .purchase,
        categoryID: UUID?
    ) -> Transaction {
        Transaction(
            accountID: UUID(),
            source: .manual,
            externalID: UUID().uuidString,
            kind: kind,
            amount: Money(amount: amount, currency: currency),
            bookedAt: calendar.date(from: DateComponents(year: 2026, month: 3, day: day))!,
            rawDescription: merchant,
            rawMerchantName: merchant,
            merchantDisplayName: merchant,
            categoryID: categoryID
        )
    }

    // MARK: - Umrechnung

    @Test("USD-Ausgabe zählt zum Referenzkurs auf ein EUR-Budget")
    func foreignSpendingCountsConverted() {
        // 300 USD × 0.92 EUR/USD = 276 EUR
        let transactions = [
            txn(merchant: "Hotel", amount: -300, currency: .usd, day: 4, categoryID: categoryID)
        ]

        let result = calculator.result(
            budget: eurBudget,
            transactions: transactions,
            splitLines: [],
            period: period
        )

        #expect(result.contributions.count == 1)
        #expect(calculator.total(result.contributions) == Decimal(276))
        #expect(result.excludedCurrencies.isEmpty)
    }

    @Test("Umgerechnete Beiträge tragen ihre Ursprungswährung")
    func convertedContributionIsMarked() {
        let transactions = [
            txn(merchant: "Hotel", amount: -300, currency: .usd, day: 4, categoryID: categoryID),
            txn(merchant: "Bahn", amount: -50, currency: .eur, day: 5, categoryID: categoryID)
        ]

        let result = calculator.result(
            budget: eurBudget,
            transactions: transactions,
            splitLines: [],
            period: period
        )

        let byMerchant = Dictionary(
            uniqueKeysWithValues: result.contributions.map { ($0.merchantName, $0) }
        )
        #expect(byMerchant["Hotel"]?.convertedFrom == .usd)
        #expect(byMerchant["Bahn"]?.convertedFrom == nil)
    }

    @Test("Split-Lines werden ebenfalls in die Budget-Währung umgerechnet")
    func splitLinesAreConverted() {
        let parent = txn(merchant: "Reisebüro", amount: -200, currency: .usd, day: 7, categoryID: nil)
        let lines = [
            TransactionSplitLine(parentTransactionID: parent.id, amount: 150, categoryID: categoryID),
            TransactionSplitLine(parentTransactionID: parent.id, amount: 50, categoryID: otherCategoryID)
        ]

        let result = calculator.result(
            budget: eurBudget,
            transactions: [parent],
            splitLines: lines,
            period: period
        )

        // Nur die Budget-Kategorie: 150 USD × 0.92 = 138 EUR
        #expect(result.contributions.count == 1)
        #expect(calculator.total(result.contributions) == Decimal(138))
        #expect(result.contributions.first?.convertedFrom == .usd)
    }

    // MARK: - Meldung ohne Referenzkurs (§17)

    @Test("Währung ohne Referenzkurs wird ausgeschlossen UND gemeldet")
    func unknownCurrencyIsReported() {
        let exotic = CurrencyCode("XYZ")
        let transactions = [
            txn(merchant: "Unbekannt", amount: -100, currency: exotic, day: 4, categoryID: categoryID),
            txn(merchant: "Bahn", amount: -50, currency: .eur, day: 5, categoryID: categoryID)
        ]

        let result = calculator.result(
            budget: eurBudget,
            transactions: transactions,
            splitLines: [],
            period: period
        )

        #expect(calculator.total(result.contributions) == Decimal(50))
        #expect(result.excludedCurrencies == [exotic])
    }

    @Test("Umbuchungen und Einnahmen ohne Kurs fehlen dem Budget nicht", arguments: [
        TransactionKind.transfer, .income
    ])
    func neutralForeignTransactionIsNotReported(kind: TransactionKind) {
        var transaction = txn(
            merchant: "Eigenes Konto", amount: 100, currency: CurrencyCode("XYZ"), day: 4, categoryID: categoryID
        )
        transaction.kind = kind
        let result = calculator.result(
            budget: eurBudget, transactions: [transaction], splitLines: [], period: period
        )
        #expect(result.contributions.isEmpty)
        #expect(result.excludedCurrencies.isEmpty)
    }

    @Test("Nicht passende Transaktionen erzeugen keine Fremdwährungs-Meldung")
    func unrelatedForeignTransactionIsNotReported() {
        let exotic = CurrencyCode("XYZ")
        let transactions = [
            // Falsche Kategorie → gehört nicht zu diesem Budget.
            txn(merchant: "Fremd", amount: -100, currency: exotic, day: 4, categoryID: otherCategoryID),
            // Außerhalb der Periode.
            txn(merchant: "Alt", amount: -100, currency: exotic, day: 4, categoryID: categoryID)
                .movedToPreviousYear(calendar: calendar)
        ]

        let result = calculator.result(
            budget: eurBudget,
            transactions: transactions,
            splitLines: [],
            period: period
        )

        #expect(result.contributions.isEmpty)
        #expect(result.excludedCurrencies.isEmpty)
    }
}

private extension Transaction {
    func movedToPreviousYear(calendar: Calendar) -> Transaction {
        var copy = self
        copy.bookedAt = calendar.date(byAdding: .year, value: -1, to: displayDate)
        return copy
    }
}
