import Foundation
import Testing

@testable import FinanceTracker

/// Occurrence-Level-Granularität für wiederkehrende Zahlungen.
/// Wöchentliche Commitments können TEILWEISE bezahlt sein; jede echte
/// Transaktion bezahlt höchstens ein geplantes Vorkommen; explizite
/// Nutzer-Zuordnung gewinnt.
@Suite("RecurringOccurrenceGranularity")
struct RecurringOccurrenceGranularityTests {

    private let calendar = Calendar(identifier: .gregorian)

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func monthInterval(year: Int, month: Int) -> DateInterval {
        let start = calendar.date(from: DateComponents(year: year, month: month, day: 1))!
        let end = calendar.date(byAdding: .month, value: 1, to: start)!
        return DateInterval(start: start, end: end)
    }

    private func commitment(
        name: String = "Netflix",
        cadence: RecurringCommitment.Cadence,
        amount: Decimal,
        currency: CurrencyCode = .eur,
        nextExpected: Date?
    ) -> RecurringCommitment {
        RecurringCommitment(
            name: name,
            merchantKey: name.uppercased(),
            direction: .expense,
            cadence: cadence,
            amountPolicy: .fixed,
            expectedAmount: amount,
            currency: currency,
            nextExpectedDate: nextExpected,
            status: .active
        )
    }

    private func payment(
        on date: Date,
        merchant: String = "Netflix",
        amount: Decimal = 20,
        currency: CurrencyCode = .eur
    ) -> Transaction {
        Transaction(
            accountID: UUID(),
            source: .manual,
            kind: .purchase,
            amount: Money(amount: -amount, currency: currency),
            bookedAt: date,
            rawDescription: merchant,
            rawMerchantName: merchant,
            merchantDisplayName: merchant
        )
    }

    @Test("Weekly 20 €: 4 fällig im März, 1 bezahlt → due 80 / paid 20 / open 60")
    func weeklyPartialPaid() {
        let c = commitment(cadence: .weekly, amount: 20, nextExpected: date(2026, 3, 5))
        let period = monthInterval(year: 2026, month: 3)
        // Nur die Zahlung am 05.03. existiert.
        let transactions = [payment(on: date(2026, 3, 5))]

        let resolution = RecurringOccurrenceResolver().resolveOccurrences(
            commitment: c,
            explicitOccurrences: [],
            allTransactions: transactions,
            period: period,
            calendar: calendar
        )

        #expect(resolution.scheduled.count == 4) // 05./12./19./26.03.
        #expect(resolution.dueAmount == 80)
        #expect(resolution.paidAmount == 20)
        #expect(resolution.openAmount == 60)
        #expect(resolution.paidCount == 1)
        let paid = resolution.scheduled.filter(\.isPaid)
        #expect(paid.count == 1)
        #expect(paid.first?.scheduledDate == date(2026, 3, 5))
        // Key ist tag-normalisiert, scheduledDate behält die Uhrzeit.
        #expect(paid.first?.id.scheduledDate == calendar.startOfDay(for: date(2026, 3, 5)))
    }

    @Test("Explizite Zuordnung gewinnt gegen die Heuristik")
    func explicitAssignmentWins() {
        let c = commitment(cadence: .monthly, amount: 20, nextExpected: date(2026, 3, 15))
        let period = monthInterval(year: 2026, month: 3)

        // Beide Transaktionen würden heuristisch matchen; die explizite
        // Zuordnung bestimmt, welche zählt.
        let heuristicTxn = payment(on: date(2026, 3, 15))
        let explicitTxn = payment(on: date(2026, 3, 10))
        let explicit = RecurringOccurrence(commitmentID: c.id, transactionID: explicitTxn.id)

        let resolution = RecurringOccurrenceResolver().resolveOccurrences(
            commitment: c,
            explicitOccurrences: [explicit],
            allTransactions: [heuristicTxn, explicitTxn],
            period: period,
            calendar: calendar
        )

        #expect(resolution.paidCount == 1)
        let paid = resolution.scheduled.first { $0.isPaid }
        #expect(paid?.matchOrigin == .explicitUserAssignment)
        #expect(paid?.matchedTransactionID == explicitTxn.id)
        // Die heuristic-Transaktion bezahlt KEIN Vorkommen.
        #expect(!resolution.scheduled.contains { $0.matchedTransactionID == heuristicTxn.id })
    }

    @Test("Eine Transaktion kann nicht zwei Vorkommen bezahlen")
    func transactionPaysOnlyOneOccurrence() {
        let c = commitment(cadence: .weekly, amount: 20, nextExpected: date(2026, 3, 5))
        let period = monthInterval(year: 2026, month: 3)

        // Eine Zahlung am 08.03. liegt im Toleranzfenster BEIDER Vorkommen
        // (05.03. und 12.03.), sie bezahlt nur das nächste.
        let txn = payment(on: date(2026, 3, 8))

        let resolution = RecurringOccurrenceResolver().resolveOccurrences(
            commitment: c,
            explicitOccurrences: [],
            allTransactions: [txn],
            period: period,
            calendar: calendar
        )

        #expect(resolution.paidCount == 1)
        #expect(resolution.paidAmount == 20)
        #expect(resolution.openAmount == 60)
    }

    @Test("Zwei Transaktionen bezahlen zwei Vorkommen")
    func twoTransactionsPayTwoOccurrences() {
        let c = commitment(cadence: .weekly, amount: 20, nextExpected: date(2026, 3, 5))
        let period = monthInterval(year: 2026, month: 3)

        let resolution = RecurringOccurrenceResolver().resolveOccurrences(
            commitment: c,
            explicitOccurrences: [],
            allTransactions: [
                payment(on: date(2026, 3, 5)),
                payment(on: date(2026, 3, 12))
            ],
            period: period,
            calendar: calendar
        )

        #expect(resolution.paidCount == 2)
        #expect(resolution.paidAmount == 40)
        #expect(resolution.openAmount == 40)
    }

    @Test("Zukünftiges Vorkommen wird nicht von alter Transaktion bezahlt")
    func futureOccurrenceNotPaidByOldTransaction() {
        let c = commitment(cadence: .monthly, amount: 50, nextExpected: date(2026, 3, 15))
        let period = monthInterval(year: 2026, month: 3)

        // Alte Zahlung aus dem Vormonat und Zahlung außerhalb des
        // Toleranzfensters, keins der beiden bezahlt den 15.03.
        let resolution = RecurringOccurrenceResolver().resolveOccurrences(
            commitment: c,
            explicitOccurrences: [],
            allTransactions: [
                payment(on: date(2026, 2, 5), amount: 50),
                payment(on: date(2026, 2, 28), amount: 50)
            ],
            period: period,
            calendar: calendar
        )

        #expect(resolution.paidCount == 0)
        #expect(resolution.openAmount == 50)
    }

    @Test("Explizite Zuordnung aus einem früheren Monat bezahlt den aktuellen Termin nicht")
    func explicitAssignmentFromEarlierMonthDoesNotPayCurrentOccurrence() {
        let c = commitment(cadence: .monthly, amount: 50, nextExpected: date(2026, 11, 15))
        let period = monthInterval(year: 2026, month: 11)

        // Der Nutzer hat die Zahlungen von Januar und Oktober zugeordnet; die
        // Historie enthält sie, der November ist noch nicht bezahlt.
        let january = payment(on: date(2026, 1, 15), amount: 50)
        let october = payment(on: date(2026, 10, 15), amount: 50)
        let explicit = [january, october].map {
            RecurringOccurrence(commitmentID: c.id, transactionID: $0.id)
        }

        let resolution = RecurringOccurrenceResolver().resolveOccurrences(
            commitment: c,
            explicitOccurrences: explicit,
            allTransactions: [january, october],
            period: period,
            calendar: calendar
        )

        #expect(resolution.scheduled.count == 1)
        #expect(resolution.paidCount == 0)
        #expect(resolution.openAmount == 50)
    }

    @Test("Anstehend: frühere explizite Zahlungen lassen künftige Termine offen")
    func explicitHistoryKeepsUpcomingOccurrencesOpen() {
        let c = commitment(cadence: .monthly, amount: 50, nextExpected: nil)
        let now = date(2026, 11, 9)
        // Drei zugeordnete Zahlungen; die letzte liegt 20 Tage zurück und
        // damit vor dem Rückschaufenster der Vorschau.
        let history = [
            payment(on: date(2026, 8, 20), amount: 50),
            payment(on: date(2026, 9, 20), amount: 50),
            payment(on: date(2026, 10, 20), amount: 50)
        ]
        let explicit = history.map { RecurringOccurrence(commitmentID: c.id, transactionID: $0.id) }

        let open = RecurringOccurrenceResolver().openOccurrences(
            commitment: c,
            explicitOccurrences: explicit,
            allTransactions: history,
            now: now,
            end: date(2027, 2, 1),
            calendar: calendar,
            latestPaymentDate: date(2026, 10, 20)
        )

        #expect(open.map(\.scheduledDate) == [
            date(2026, 11, 20), date(2026, 12, 20), date(2027, 1, 20)
        ])
    }

    @Test("Miete am letzten Tag des Vormonats: Der Erste ist bezahlt, der nächste Termin ist der Erste danach")
    func rentPaidBeforeMonthStarts() {
        let rent = commitment(name: "Miete", cadence: .monthly, amount: 900, nextExpected: date(2026, 9, 1))
        let history = [payment(on: date(2026, 11, 2), merchant: "Miete", amount: 900),
                       payment(on: date(2026, 11, 30), merchant: "Miete", amount: 900)]
        let resolver = RecurringOccurrenceResolver()

        let december = resolver.resolveOccurrences(
            commitment: rent, explicitOccurrences: [], allTransactions: history,
            period: monthInterval(year: 2026, month: 12), calendar: calendar, latestPaymentDate: date(2026, 11, 30)
        )
        #expect(december.scheduled.map(\.scheduledDate) == [date(2026, 12, 1)])
        #expect(december.openAmount == 0)

        let open = resolver.openOccurrences(
            commitment: rent, explicitOccurrences: [], allTransactions: history, now: date(2026, 12, 3),
            end: date(2027, 1, 15), calendar: calendar, latestPaymentDate: date(2026, 11, 30)
        )
        #expect(open.map(\.scheduledDate) == [date(2027, 1, 1)])

        // Eine Zahlung zur Monatsmitte ist keine vorgezogene Dezembermiete.
        let unpaid = resolver.resolveOccurrences(
            commitment: rent, explicitOccurrences: [],
            allTransactions: [payment(on: date(2026, 11, 20), merchant: "Miete", amount: 900)],
            period: monthInterval(year: 2026, month: 12), calendar: calendar
        )
        #expect(unpaid.openAmount == 900)
    }

    @Test("Explizite vorzeitige Zahlung kurz vor Zeitraumbeginn bezahlt den nahen Termin")
    func explicitEarlyPaymentAcrossPeriodBoundaryPays() {
        let c = commitment(cadence: .monthly, amount: 50, nextExpected: date(2026, 11, 1))
        let period = monthInterval(year: 2026, month: 11)
        let early = payment(on: date(2026, 10, 30), amount: 50)

        let resolution = RecurringOccurrenceResolver().resolveOccurrences(
            commitment: c,
            explicitOccurrences: [RecurringOccurrence(commitmentID: c.id, transactionID: early.id)],
            allTransactions: [early],
            period: period,
            calendar: calendar
        )

        #expect(resolution.paidCount == 1)
        #expect(resolution.scheduled.first?.matchOrigin == .explicitUserAssignment)
    }

    @Test("Fremdwährung bleibt in der Resolution in Commitment-Währung")
    func foreignCurrencySeparated() {
        let c = commitment(
            name: "US-Abo",
            cadence: .monthly,
            amount: 10,
            currency: .usd,
            nextExpected: date(2026, 3, 15)
        )
        let period = monthInterval(year: 2026, month: 3)

        let resolution = RecurringOccurrenceResolver().resolveOccurrences(
            commitment: c,
            explicitOccurrences: [],
            allTransactions: [],
            period: period,
            calendar: calendar
        )
        #expect(resolution.dueAmount == 10)
        #expect(resolution.scheduled.allSatisfy { $0.currency == .usd })

        // Summary: USD fließt NICHT in die EUR-Basis-Summen.
        let summary = RecurringSummaryCalculator().summary(
            commitments: [c],
            resolutions: [c.id: resolution],
            baseCurrency: .eur
        )
        #expect(summary.expenseMonthlyEquivalent == 0)
        #expect(summary.openDueInPeriod == 0)
        #expect(summary.foreignCurrencies.contains(.usd))
    }

    @Test("Summary mit Partial-Paid: wöchentlich 1 von 4 bezahlt → offen 60 (§52)")
    func summaryReflectsPartialPayment() {
        let c = commitment(cadence: .weekly, amount: 20, nextExpected: date(2026, 3, 5))
        let period = monthInterval(year: 2026, month: 3)
        let resolution = RecurringOccurrenceResolver().resolveOccurrences(
            commitment: c,
            explicitOccurrences: [],
            allTransactions: [payment(on: date(2026, 3, 5))],
            period: period,
            calendar: calendar
        )

        let summary = RecurringSummaryCalculator().summary(
            commitments: [c],
            resolutions: [c.id: resolution],
            baseCurrency: .eur
        )
        #expect(resolution.dueAmount == 80)
        #expect(summary.openDueInPeriod == 60)
    }

    @Test("Wöchentlich: Jede Zahlung zählt für ihren eigenen Termin, der nächste bleibt offen")
    func weeklyPaymentsDoNotPayTheNextOccurrence() {
        let c = commitment(cadence: .weekly, amount: 20, nextExpected: date(2026, 12, 3))
        let payments = [3, 10, 17, 24].map { payment(on: date(2026, 12, $0)) }
        let resolution = RecurringOccurrenceResolver().resolveOccurrences(
            commitment: c,
            explicitOccurrences: [],
            allTransactions: payments,
            period: monthInterval(year: 2026, month: 12),
            calendar: calendar,
            latestPaymentDate: date(2026, 12, 24)
        )
        #expect(resolution.scheduled.count == 5)
        #expect(resolution.scheduled.filter { !$0.isPaid }.map(\.scheduledDate) == [date(2026, 12, 31)])
    }

    @Test("Nach der Februarzahlung gilt wieder der 30., in Liste und Prognose")
    func paymentClampedInFebruaryKeepsTheDay() {
        // Auch der gespeicherte Termin ist schon auf den 28. gekürzt.
        let c = commitment(cadence: .monthly, amount: 20, nextExpected: date(2026, 2, 28))
        let payments = [payment(on: date(2026, 1, 30)), payment(on: date(2026, 2, 28))]
        let now = date(2026, 3, 5)
        #expect(RecurringOccurrenceResolver().nextDueDate(
            commitment: c, explicitOccurrences: [], allTransactions: payments, now: now, calendar: calendar
        ) == date(2026, 3, 30))

        // Der Zeitraum endet am 31.: Nur ein Termin am 30. gehört noch dazu.
        let forecast = ForecastService().forecast(
            period: DateInterval(start: date(2026, 3, 1, 0), end: date(2026, 3, 31, 0)),
            transactions: payments,
            commitments: [c],
            baseCurrency: .eur,
            calendar: calendar,
            now: now
        )
        #expect(forecast.openFixedCosts == 20)
        #expect(forecast.realizedSpending == 0)
    }

    @Test("Plan ohne Termin und ohne Zahlung ist nirgends fällig", arguments: [
        RecurringCommitment.Cadence.monthly, .quarterly, .yearly
    ])
    func undatedPlanIsNotDue(cadence: RecurringCommitment.Cadence) {
        let c = commitment(cadence: cadence, amount: 30, nextExpected: nil)
        let resolver = RecurringOccurrenceResolver()
        let period = monthInterval(year: 2026, month: 3)
        let resolution = resolver.resolveOccurrences(
            commitment: c, explicitOccurrences: [], allTransactions: [], period: period, calendar: calendar
        )
        #expect(resolution.scheduled.isEmpty)
        #expect(RecurringSummaryCalculator().summary(
            commitments: [c], resolutions: [c.id: resolution], baseCurrency: .eur
        ).openDueInPeriod == 0)
        #expect(resolver.openOccurrences(
            commitment: c, explicitOccurrences: [], allTransactions: [],
            now: date(2026, 3, 5), end: date(2027, 3, 5), calendar: calendar
        ).isEmpty)
        #expect(ForecastService().forecast(
            period: period, transactions: [], commitments: [c],
            baseCurrency: .eur, calendar: calendar, now: date(2026, 3, 5)
        ).openFixedCosts == 0)
    }

    @Test("Monatlich am 28.: Die Dezemberzahlung bezahlt nicht den Januar")
    func monthlyPaymentDoesNotPayTheNextMonth() {
        let c = commitment(cadence: .monthly, amount: 20, nextExpected: date(2026, 11, 28))
        let payments = [payment(on: date(2026, 11, 28)), payment(on: date(2026, 12, 28))]
        #expect(RecurringOccurrenceResolver().nextDueDate(
            commitment: c,
            explicitOccurrences: [],
            allTransactions: payments,
            now: date(2026, 12, 29),
            calendar: calendar
        ) == date(2027, 1, 28))
    }
}
