import Foundation
import Testing

@testable import FinanceTracker

/// WP7: Forecast-Tests mit fest injiziertem `now`/`calendar`
/// deterministisch, keine `Date()`-Abhängigkeit.
struct ForecastServiceTests {
    private let service = ForecastService()

    private let calendar = Calendar.berlin

    /// Fester Bezugszeitpunkt: 15.03.2026, 12:00.
    private let now = Calendar.berlin.date(from: DateComponents(year: 2026, month: 3, day: 15, hour: 12))!

    /// März 2026.
    private var period: DateInterval {
        let start = calendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!
        let end = calendar.date(byAdding: .month, value: 1, to: start)!
        return DateInterval(start: start, end: end)
    }

    private func expenseTxn(
        _ amount: Decimal,
        merchant: String,
        categoryID: UUID? = nil,
        bookedAt: Date? = nil,
        currency: CurrencyCode = .eur
    ) -> Transaction {
        var txn = Transaction(
            accountID: UUID(),
            source: .demo,
            externalID: UUID().uuidString,
            kind: .purchase,
            amount: Money(amount: -amount, currency: currency),
            bookedAt: bookedAt ?? now,
            rawDescription: merchant,
            rawMerchantName: merchant,
            merchantDisplayName: merchant
        )
        txn.categoryID = categoryID
        return txn
    }

    private func incomeTxn(_ amount: Decimal, merchant: String, bookedAt: Date? = nil) -> Transaction {
        Transaction(
            accountID: UUID(),
            source: .demo,
            externalID: UUID().uuidString,
            kind: .income,
            amount: Money(amount: amount, currency: .eur),
            bookedAt: bookedAt ?? now,
            rawDescription: merchant,
            rawMerchantName: merchant,
            merchantDisplayName: merchant
        )
    }

    @Test("Am Vortag des Monats abgebuchte Miete wird im neuen Monat nicht noch einmal abgezogen")
    func rentPaidOnLastDayOfPreviousMonth() {
        let previousDay = calendar.date(from: DateComponents(year: 2026, month: 2, day: 28, hour: 9))!
        let snapshot = service.forecast(
            period: period,
            transactions: [expenseTxn(900, merchant: "MIETE", bookedAt: previousDay)],
            commitments: [commitment(name: "Miete", amount: 900, nextExpected: period.start)],
            baseCurrency: .eur, calendar: calendar, now: now
        )
        #expect(snapshot.openFixedCosts == 0)
    }

    private func commitment(
        name: String,
        direction: RecurringCommitment.Direction = .expense,
        cadence: RecurringCommitment.Cadence = .monthly,
        amount: Decimal,
        currency: CurrencyCode = .eur,
        categoryID: UUID? = nil,
        nextExpected: Date? = nil
    ) -> RecurringCommitment {
        RecurringCommitment(
            name: name,
            merchantKey: name.uppercased(),
            direction: direction,
            cadence: cadence,
            amountPolicy: .fixed,
            expectedAmount: amount,
            currency: currency,
            categoryID: categoryID,
            nextExpectedDate: nextExpected,
            status: .active
        )
    }

    private func balance(_ snapshot: ForecastSnapshot) -> Decimal {
        snapshot.totalIncome - snapshot.realizedSpending - snapshot.openFixedCosts
    }

    private func date(_ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 9))!
    }

    @Test("Buchungen von heute zählen bis Tagesende, wie in der Übersicht, und nie doppelt")
    func todayCountsUntilEndOfDay() throws {
        let laterToday = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 15, hour: 23, minute: 59)))
        let tomorrow = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 16)))
        let rent = commitment(name: "Miete", amount: 900, nextExpected: date(3, 15))
        let salary = commitment(name: "Gehalt", direction: .income, amount: 2000, nextExpected: date(3, 15))
        let transactions = [
            expenseTxn(900, merchant: "MIETE", bookedAt: laterToday),
            incomeTxn(2000, merchant: "GEHALT", bookedAt: laterToday),
            expenseTxn(50, merchant: "Laden", bookedAt: tomorrow)
        ]
        let snapshot = service.forecast(
            period: period, transactions: transactions,
            commitments: [rent, salary],
            baseCurrency: .eur, calendar: calendar, now: now
        )
        let pace = SpendingPace.make(
            currentDaily: AnalyticsCalculator(baseCurrency: .eur)
                .snapshot(transactions: transactions, categories: [], calendar: calendar).dailySpending,
            currentInterval: period, previousDaily: [], previousInterval: nil,
            now: now, calendar: calendar
        )
        #expect(snapshot.realizedSpending == 900)
        #expect(pace.currentTotal == 900)
        #expect(snapshot.openFixedCosts == 0)
        #expect(snapshot.realizedIncome == 2000)
        #expect(snapshot.expectedIncome == 0)
        #expect(balance(snapshot) == 1100)
    }

    // MARK: - Basis

    @Test("Formel-Basis: Einkommen minus Ausgaben, ohne Commitments")
    func baseFormula() {
        let snapshot = service.forecast(
            period: period,
            transactions: [
                incomeTxn(Decimal(string: "2850.00")!, merchant: "Gehalt", bookedAt: date(3, 5)),
                expenseTxn(Decimal(string: "1000.00")!, merchant: "Miete", bookedAt: date(3, 3)),
                expenseTxn(Decimal(string: "500.00")!, merchant: "Lebensmittel", bookedAt: date(3, 10))
            ],
            commitments: [],
            baseCurrency: .eur,
            calendar: calendar,
            now: now
        )

        #expect(balance(snapshot) == Decimal(string: "1350.00")!)
        #expect(snapshot.realizedSpending == Decimal(string: "1500.00")!)
    }

    // MARK: - Scheduled Occurrences (WP7)

    @Test("Monthly recurring fällig in der Periode → offene Fixkosten")
    func monthlyRecurringDueInPeriod() {
        let rent = commitment(name: "Miete", amount: 900, nextExpected: date(3, 5))

        let snapshot = service.forecast(
            period: period,
            transactions: [],
            commitments: [rent],
            baseCurrency: .eur,
            calendar: calendar,
            now: now
        )
        #expect(snapshot.openFixedCosts == 900)
        #expect(balance(snapshot) == Decimal(string: "-900.00")!)
    }

    @Test("Yearly recurring NICHT fällig → keine Fixkosten in dieser Periode")
    func yearlyRecurringNotDue() {
        let insurance = commitment(name: "Versicherung", cadence: .yearly, amount: 1200, nextExpected: date(12, 31))

        let snapshot = service.forecast(
            period: period,
            transactions: [],
            commitments: [insurance],
            baseCurrency: .eur,
            calendar: calendar,
            now: now
        )
        #expect(snapshot.openFixedCosts == 0)
        #expect(balance(snapshot) == 0)
    }

    @Test("Quarterly recurring fällig in dieser Periode")
    func quarterlyDueInPeriod() {
        let fee = commitment(name: "Gebühr", cadence: .quarterly, amount: 300, nextExpected: date(3, 10))

        let snapshot = service.forecast(
            period: period,
            transactions: [],
            commitments: [fee],
            baseCurrency: .eur,
            calendar: calendar,
            now: now
        )
        #expect(snapshot.openFixedCosts == 300)
    }

    @Test("Salary income fällig (noch nicht gebucht) → expectedIncome")
    func salaryIncomeDue() {
        let salary = commitment(
            name: "Gehalt",
            direction: .income,
            amount: Decimal(string: "2850.00")!,
            nextExpected: date(3, 28) // nach now (15.03.)
        )

        let snapshot = service.forecast(
            period: period,
            transactions: [],
            commitments: [salary],
            baseCurrency: .eur,
            calendar: calendar,
            now: now
        )
        #expect(snapshot.realizedIncome == 0)
        #expect(snapshot.expectedIncome == Decimal(string: "2850.00")!)
    }

    @Test("Gehalt bereits realisiert → expectedIncome 0 (keine Doppelzählung)")
    func salaryRealized() {
        let salary = commitment(
            name: "Gehalt",
            direction: .income,
            amount: Decimal(string: "2850.00")!,
            nextExpected: date(3, 28)
        )

        let snapshot = service.forecast(
            period: period,
            transactions: [incomeTxn(Decimal(string: "2850.00")!, merchant: "GEHALT", bookedAt: date(3, 10))],
            commitments: [salary],
            baseCurrency: .eur,
            calendar: calendar,
            now: now
        )
        #expect(snapshot.realizedIncome == Decimal(string: "2850.00")!)
        #expect(snapshot.expectedIncome == 0)
    }

    @Test("Bezahlte Fixkosten fließen über realizedSpending, offen sinkt")
    func paidFixedCosts() {
        let rent = commitment(name: "Miete", amount: 900, nextExpected: date(3, 5))

        let snapshot = service.forecast(
            period: period,
            transactions: [expenseTxn(Decimal(string: "900.00")!, merchant: "MIETE MUSTERSTRASSE", bookedAt: date(3, 3))],
            commitments: [rent],
            baseCurrency: .eur,
            calendar: calendar,
            now: now
        )
        #expect(snapshot.openFixedCosts == 0)
        #expect(snapshot.realizedSpending == 900)
        #expect(balance(snapshot) == Decimal(string: "-900.00")!)
    }

    @Test("Zahlung im Zeitraum als letzte Zahlung übergeben → nicht zusätzlich offen")
    func paidFixedCostsWithLatestOccurrenceInPeriod() {
        // Der Dashboard-Pfad übergibt die letzte Zahlung (hier: im laufenden
        // Monat). Sie darf den Plan nicht auf den Folgetermin schieben
        // sonst gilt der bezahlte Termin als offen und wird doppelt abgezogen.
        let rent = commitment(name: "Miete", amount: 900, nextExpected: date(3, 1))
        let payment = expenseTxn(Decimal(string: "900.00")!, merchant: "MIETE MUSTERSTRASSE", bookedAt: date(3, 1))

        let snapshot = service.forecast(
            period: period,
            transactions: [payment],
            commitments: [rent],
            latestOccurrences: [rent.id: date(3, 1)],
            baseCurrency: .eur,
            calendar: calendar,
            now: now
        )
        #expect(snapshot.openFixedCosts == 0)
        #expect(snapshot.realizedSpending == 900)
        #expect(balance(snapshot) == Decimal(string: "-900.00")!)
    }

    @Test("Forecast übernimmt Refunds, Analytics-Ausschlüsse und FX-konvertierte Zahlungen")
    func realizedCashflowUsesEffectiveSignedContributions() {
        var refund = expenseTxn(40, merchant: "Rückerstattung", bookedAt: date(3, 10))
        refund.kind = .refund
        refund.amount = Money(amount: 40, currency: .eur)

        var excluded = expenseTxn(60, merchant: "Ausgeschlossen", bookedAt: date(3, 11))
        excluded.excludedFromAnalytics = true

        let convertedExpense = expenseTxn(10, merchant: "USD Einkauf", bookedAt: date(3, 12), currency: .usd)
        let converter = CurrencyConverter(eurPerUnit: [.usd: Decimal(string: "0.92")!])

        let snapshot = service.forecast(
            period: period,
            transactions: [
                expenseTxn(30, merchant: "Einkauf", bookedAt: date(3, 9)),
                refund,
                excluded,
                convertedExpense
            ],
            commitments: [],
            baseCurrency: .eur,
            calendar: calendar,
            now: now,
            currencyConverter: converter
        )

        #expect(snapshot.realizedSpending == Decimal(string: "-0.80")!)
        #expect(balance(snapshot) == Decimal(string: "0.80")!)
        #expect(snapshot.foreignCurrenciesExcluded.isEmpty)
    }

    @Test("Transaktionen ohne FX-Kurs werden sichtbar als unvollständig gemeldet")
    func foreignTransactionsWithoutRateAreReported() {
        let snapshot = service.forecast(
            period: period,
            transactions: [expenseTxn(25, merchant: "GBP Einkauf", bookedAt: date(3, 9), currency: .gbp)],
            commitments: [],
            baseCurrency: .eur,
            calendar: calendar,
            now: now,
            currencyConverter: CurrencyConverter(eurPerUnit: [:])
        )

        #expect(snapshot.realizedSpending == 0)
        #expect(snapshot.foreignCurrenciesExcluded == [CurrencyCode.gbp])
    }

    @Test("Fremdwährungs-Commitments sind ausgeschlossen und gemeldet")
    func foreignRecurringExcluded() {
        let usdAbo = commitment(
            name: "US Abo",
            amount: 20,
            currency: .usd,
            nextExpected: date(3, 12)
        )
        let eurRent = commitment(name: "Miete", amount: 900, nextExpected: date(3, 5))

        let snapshot = service.forecast(
            period: period,
            transactions: [],
            commitments: [usdAbo, eurRent],
            baseCurrency: .eur,
            calendar: calendar,
            now: now
        )
        // Kein Cross-Currency-Mix: 900 + 20 ≠ 920.
        #expect(snapshot.openFixedCosts == 900)
        #expect(snapshot.foreignCurrenciesExcluded == [.usd])
    }

    @Test("Explizite Zuordnung schlägt Merchant-/Betrags-Mismatch")
    func explicitOccurrenceWins() {
        let manual = commitment(name: "Verein", amount: 25, nextExpected: date(3, 8))
        let mismatched = expenseTxn(Decimal(string: "30.00")!, merchant: "SPORTVEREIN", bookedAt: date(3, 9))
        let occurrence = RecurringOccurrence(commitmentID: manual.id, transactionID: mismatched.id)

        let snapshot = service.forecast(
            period: period,
            transactions: [mismatched],
            commitments: [manual],
            explicitOccurrences: [occurrence],
            baseCurrency: .eur,
            calendar: calendar,
            now: now
        )
        #expect(snapshot.openFixedCosts == 0)
        #expect(snapshot.realizedSpending == 30)
    }

    @Test("Ohne planbaren Termin (kein Plan, keine Zahlung): nicht fällig")
    func unplannedCommitmentNotDue() {
        let manual = commitment(name: "Manuell", amount: 50, nextExpected: nil)

        let snapshot = service.forecast(
            period: period,
            transactions: [],
            commitments: [manual],
            baseCurrency: .eur,
            calendar: calendar,
            now: now
        )
        #expect(snapshot.openFixedCosts == 0)
    }

    // MARK: - Determinismus (§62)

    @Test("daysRemaining deterministisch aus injiziertem now")
    func daysRemainingDeterministic() {
        let rent = commitment(name: "Miete", amount: 900, nextExpected: date(3, 5))
        let input = { (referenceNow: Date) in
            self.service.forecast(
                period: self.period,
                transactions: [],
                commitments: [rent],
                baseCurrency: .eur,
                calendar: self.calendar,
                now: referenceNow
            )
        }

        let midMonth = input(date(3, 15))
        let lateMonth = input(date(3, 30))

        // 01.04. − 15.03. = 17 Tage; 01.04. − 30.03. = 2 Tage
        #expect(midMonth.daysRemaining == 17)
        #expect(lateMonth.daysRemaining == 2)
    }

}
