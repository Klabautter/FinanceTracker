import Foundation
import Testing

@testable import FinanceTracker

@Suite("RecurringSummaryCalculator")
struct RecurringSummaryCalculatorTests {

    private let calculator = RecurringSummaryCalculator()

    private func calendar() -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return c
    }

    private func monthInterval(year: Int, month: Int) -> DateInterval {
        let c = calendar()
        let start = c.date(from: DateComponents(year: year, month: month, day: 1))!
        let end = c.date(byAdding: .month, value: 1, to: start)!
        return DateInterval(start: start, end: end)
    }

    private func commitment(
        direction: RecurringCommitment.Direction = .expense,
        cadence: RecurringCommitment.Cadence,
        amount: Decimal,
        currency: CurrencyCode = .eur,
        nextExpected: Date? = nil
    ) -> RecurringCommitment {
        RecurringCommitment(
            name: "\(cadence.rawValue)-\(direction.rawValue)",
            direction: direction,
            cadence: cadence,
            amountPolicy: .fixed,
            expectedAmount: amount,
            currency: currency,
            nextExpectedDate: nextExpected,
            status: .active
        )
    }

    @Test("Monthly 10 EUR → 10 monthly equivalent")
    func monthlyEquivalent() {
        let c = commitment(cadence: .monthly, amount: 10, nextExpected: Date())
        #expect(calculator.monthlyEquivalent(for: c) == 10)
    }

    @Test("Yearly 1200 EUR → 100 monthly equivalent")
    func yearlyNormalized() {
        let c = commitment(cadence: .yearly, amount: 1200, nextExpected: Date())
        #expect(calculator.monthlyEquivalent(for: c) == 100)
    }

    @Test("Quarterly 300 EUR → 100 monthly equivalent")
    func quarterlyNormalized() {
        let c = commitment(cadence: .quarterly, amount: 300, nextExpected: Date())
        #expect(calculator.monthlyEquivalent(for: c) == 100)
    }

    @Test("Weekly 12 EUR → 52 EUR pro Monat (×52/12)")
    func weeklyNormalized() {
        let c = commitment(cadence: .weekly, amount: 12, nextExpected: Date())
        // 12 € wöchentlich ÷ (12/52) = 52 € monatlich (Decimal-Division:
        // 12/52 ist ein repeating decimal, daher Toleranzvergleich).
        let value = calculator.monthlyEquivalent(for: c)
        let tolerance = Decimal(string: "0.0000000001")!
        #expect(abs(value - 52) < tolerance)
    }

    @Test("USD-Commitment ist ausgeschlossen (keine Cross-Currency Sum)")
    func foreignCurrencyExcluded() {
        let c = calendar()

        let eur = commitment(
            cadence: .monthly,
            amount: 100,
            nextExpected: c.date(from: DateComponents(year: 2026, month: 3, day: 5))!
        )
        let usd = commitment(
            cadence: .monthly,
            amount: 20,
            currency: .usd,
            nextExpected: c.date(from: DateComponents(year: 2026, month: 3, day: 5))!
        )

        let summary = calculator.summary(
            commitments: [eur, usd],
            resolutions: [:],
            baseCurrency: .eur
        )

        // 100 EUR + 20 USD ≠ 120 EUR: USD bleibt separat.
        #expect(summary.expenseMonthlyEquivalent == 100)
        #expect(summary.foreignCurrencies.contains(.usd))
    }

    @Test("Paid im Zeitraum: offen zählt nur das unbezahlte Commitment")
    func paidSemantics() {
        let c = calendar()
        let month = monthInterval(year: 2026, month: 3)

        let a = commitment(
            cadence: .monthly,
            amount: 100,
            nextExpected: c.date(from: DateComponents(year: 2026, month: 3, day: 5))!
        )
        let b = commitment(
            cadence: .monthly,
            amount: 50,
            nextExpected: c.date(from: DateComponents(year: 2026, month: 3, day: 10))!
        )

        // Paid-Semantik über Occurrence-Resolution.
        let summary = calculator.summary(
            commitments: [a, b],
            resolutions: [
                a.id: Self.resolution(for: a, isPaid: true, period: month, calendar: c),
                b.id: Self.resolution(for: b, isPaid: false, period: month, calendar: c)
            ],
            baseCurrency: .eur
        )
        #expect(summary.openDueInPeriod == 50)
    }

    /// Hilfs-Resolution: alle geplanten Vorkommen des Zeitraums gelten als
    /// bezahlt (heuristischer Match) oder alle als offen.
    static func resolution(
        for commitment: RecurringCommitment,
        isPaid: Bool,
        period: DateInterval,
        calendar: Calendar
    ) -> RecurringOccurrenceResolution {
        let scheduled = RecurringScheduleService().occurrences(
            for: commitment,
            in: period,
            calendar: calendar
        ).map { date in
            ScheduledRecurringOccurrence(
                id: RecurringOccurrenceKey(commitmentID: commitment.id, scheduledDate: date, calendar: calendar),
                commitmentID: commitment.id,
                scheduledDate: date,
                expectedAmount: commitment.expectedAmount,
                currency: commitment.currency,
                matchedTransactionID: isPaid ? UUID() : nil,
                matchOrigin: isPaid ? .heuristicMatch : .open
            )
        }
        return RecurringOccurrenceResolution(scheduled: scheduled)
    }

    @Test("Income: Ø monatlich normalisiert den Turnus")
    func incomeSemantics() {
        let c = calendar()

        let salary = RecurringCommitment(
            name: "Gehalt",
            direction: .income,
            cadence: .monthly,
            amountPolicy: .fixed,
            expectedAmount: 2850,
            currency: .eur,
            nextExpectedDate: c.date(from: DateComponents(year: 2026, month: 3, day: 28))!,
            status: .active
        )
        let bonus = RecurringCommitment(
            name: "Bonus",
            direction: .income,
            cadence: .yearly,
            amountPolicy: .fixed,
            expectedAmount: 12000,
            currency: .eur,
            nextExpectedDate: c.date(from: DateComponents(year: 2026, month: 11, day: 30))!,
            status: .active
        )

        let summary = calculator.summary(
            commitments: [salary, bonus],
            resolutions: [:],
            baseCurrency: .eur
        )
        // Ø monatlich: 2850 + 12000/12 = 3850: Label sagt „Ø monatlich“.
        #expect(summary.incomeMonthlyEquivalent == 3850)
    }

    @Test("Paused Commitments fließen nicht in die Summen")
    func pausedExcluded() {
        let c = calendar()
        let month = monthInterval(year: 2026, month: 3)

        var paused = commitment(
            cadence: .monthly,
            amount: 100,
            nextExpected: c.date(from: DateComponents(year: 2026, month: 3, day: 5))!
        )
        paused.status = .paused

        let summary = calculator.summary(
            commitments: [paused],
            resolutions: [paused.id: Self.resolution(for: paused, isPaid: false, period: month, calendar: c)],
            baseCurrency: .eur
        )
        #expect(summary.expenseMonthlyEquivalent == 0)
        #expect(summary.openDueInPeriod == 0)
    }
}

@MainActor
@Suite("FixkostenModelSummary")
struct FixkostenModelSummaryTests {

    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    @Test("Model-Summary nutzt Cadence-Normalisierung und Currency-Separation")
    func modelSummary() async throws {
        let dependencies = try makeDependencies()
        let calendar = Calendar(identifier: .gregorian)
        let now = Date()
        // Deterministisch innerhalb des aktuellen Monats: "now + 3 Tage"
        // fällt am Monatsende in den Folgemonat und würde die Periode
        // verlassen (flaky). Stattdessen fester Tag im Monatsersten-Interval.
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now))!
        let inMonth = calendar.date(byAdding: .day, value: 3, to: monthStart)!

        try await dependencies.recurringCommitmentRepository.upsert([
            RecurringCommitment(
                name: "Miete",
                direction: .expense,
                cadence: .monthly,
                amountPolicy: .fixed,
                expectedAmount: 985,
                currency: .eur,
                nextExpectedDate: inMonth,
                status: .active
            ),
            RecurringCommitment(
                name: "Versicherung",
                direction: .expense,
                cadence: .yearly,
                amountPolicy: .fixed,
                expectedAmount: 1200,
                currency: .eur,
                nextExpectedDate: calendar.date(byAdding: .month, value: 5, to: now),
                status: .active
            ),
            RecurringCommitment(
                name: "US-Abo",
                direction: .expense,
                cadence: .monthly,
                amountPolicy: .fixed,
                expectedAmount: 10,
                currency: .usd,
                nextExpectedDate: inMonth,
                status: .active
            )
        ])

        let model = FixkostenModel(dependencies: dependencies)
        await model.load()

        // Ø monatlich: 985 (Miete) + 100 (Versicherung/12) = 1085: US-Abo
        // bleibt separat (keine Cross-Currency Summe).
        #expect(model.monthlyTotal == 1085)
        #expect(model.summary.foreignCurrencies.contains(.usd))
        // Fällig in dieser Periode: nur Miete (Versicherung erst in 5 Monaten).
        #expect(model.openTotal == 985)
    }
}
