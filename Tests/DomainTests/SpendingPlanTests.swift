import Foundation
import Testing

@testable import FinanceTracker

/// „Wie viel von meinem Betrag ist noch frei?" mit festem `now`.
@Suite("SpendingPlan")
struct SpendingPlanTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }()

    private func date(_ month: Int, _ day: Int, hour: Int = 9, year: Int = 2026) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func day(_ month: Int, _ day: Int, year: Int = 2026) -> Date { date(month, day, hour: 0, year: year) }

    private func txn(
        _ amount: Decimal, _ name: String, _ date: Date,
        kind: TransactionKind = .purchase, currency: CurrencyCode = .eur
    ) -> Transaction {
        Transaction(
            accountID: UUID(), source: .demo, externalID: UUID().uuidString, status: .booked, kind: kind,
            amount: Money(amount: amount, currency: currency), bookedAt: date,
            rawDescription: name, rawMerchantName: name, merchantDisplayName: name
        )
    }

    private func salary(_ amount: Decimal, _ date: Date, name: String = "ACME") -> Transaction {
        txn(amount, name, date, kind: .income)
    }

    private func commitment(
        _ name: String, _ amount: Decimal, _ direction: RecurringCommitment.Direction = .expense,
        cadence: RecurringCommitment.Cadence = .monthly, currency: CurrencyCode = .eur,
        categoryID: UUID? = nil, next: Date? = nil, status: RecurringCommitment.Status = .active
    ) -> RecurringCommitment {
        RecurringCommitment(
            name: name, merchantKey: name.uppercased(), direction: direction, cadence: cadence,
            expectedAmount: amount, currency: currency, categoryID: categoryID, nextExpectedDate: next, status: status
        )
    }

    private func plan(
        _ transactions: [Transaction], _ commitments: [RecurringCommitment] = [], own: Decimal? = nil,
        now: Date, links: [RecurringOccurrence] = [], converter: CurrencyConverter = CurrencyConverter(eurPerUnit: [:])
    ) -> SpendingPlan {
        inputs(transactions, commitments, now: now, links: links, converter: converter)
            .plan(ownAmount: own.map { Money(amount: $0, currency: .eur) })
    }

    private func inputs(
        _ transactions: [Transaction], _ commitments: [RecurringCommitment], now: Date,
        links: [RecurringOccurrence] = [], converter: CurrencyConverter = CurrencyConverter(eurPerUnit: [:])
    ) -> SpendingPlanInputs {
        SpendingPlanInputs(
            transactions: transactions, commitments: commitments, explicitOccurrences: links, latestOccurrences: [:],
            baseCurrency: .eur, calendar: calendar, now: now, currencyConverter: converter
        )
    }

    // MARK: - Zustände

    @Test("Eigener Betrag: Betrag minus Ausgaben minus offene Zahlungen im Kalendermonat")
    func ownAmount() {
        let result = plan(
            [txn(-1036, "Markt", date(12, 5))],
            [commitment("Strom", 80, next: date(12, 23)), commitment("Telekom", 45, next: date(12, 28))],
            own: 1500, now: date(12, 21)
        )
        #expect(result.basis == .ownAmount)
        #expect(result.period.kind == .calendarMonth)
        #expect(result.spent == 1036)
        #expect(result.open == 125)
        #expect(result.free == 339)
        #expect(result.daysRemaining == 11)
        #expect(result.freePerDay == Decimal(339) / 11)
    }

    @Test("Ohne eigenen Betrag zählt das Einkommen des Gehaltszeitraums")
    func incomeDefault() {
        let income = commitment("ACME", 2850, .income, next: date(12, 1))
        let result = plan([salary(2850, date(12, 1)), txn(-1036, "Markt", date(12, 5))], [income], now: date(12, 21))
        #expect(result.basis == .income)
        #expect(result.amount == 2850)
        #expect(result.free == 1814)
        #expect(result.period.interval == DateInterval(start: day(12, 1), end: day(1, 1, year: 2027)))
        #expect(result.period.kind == .salary(payday: day(1, 1, year: 2027)))
        // Ein eigener Betrag geht vor, der Zeitraum bleibt.
        let own = plan([salary(2850, date(12, 1)), txn(-1036, "Markt", date(12, 5))], [income], own: 1500, now: date(12, 21))
        #expect(own.basis == .ownAmount)
        #expect(own.free == 464)
        #expect(own.period == result.period)
    }

    @Test("Weder Betrag noch Gehalt: nur die Ausgaben, kein negativer Rest")
    func neither() {
        let result = plan(
            [txn(-1036, "Markt", date(12, 5)), salary(20, date(12, 6), name: "Zinsen")],
            [commitment("Strom", 80, next: date(12, 23)), commitment("ACME", 2850, .income, next: date(12, 1), status: .paused)],
            now: date(12, 21)
        )
        #expect(result.basis == nil)
        #expect(result.amount == nil)
        #expect(result.free == nil)
        #expect(!result.isOverAmount)
        #expect(result.spent == 1036)
        #expect(result.period.kind == .calendarMonth)
    }

    @Test("Eigener Betrag in anderer Währung gilt als nicht gesetzt")
    func currencyMismatch() {
        let result = inputs([txn(-10, "Markt", date(12, 5))], [], now: date(12, 21))
            .plan(ownAmount: Money(amount: 1500, currency: .usd))
        #expect(result.amount == nil)
    }

    // MARK: - Rechnung

    @Test("Offene Fixkosten in einer Budget-Kategorie werden abgezogen")
    func budgetCoveredFixedCost() {
        // Budgets sind Teil des Betrags und gehen gar nicht in den Plan ein.
        let housing = UUID()
        let result = plan([], [commitment("Miete", 900, categoryID: housing, next: date(12, 28))], own: 1500, now: date(12, 21))
        #expect(result.open == 900)
        #expect(result.free == 600)
    }

    @Test("Wird eine offene Zahlung gebucht, bleibt der freie Betrag gleich", arguments: [false, true])
    func paidVersusOpen(explicit: Bool) {
        let power = commitment("Strom", 80, next: date(12, 21))
        let phone = commitment("Telekom", 45, next: date(12, 21))
        let payments = [txn(-80, explicit ? "Unbekannt" : "Strom", date(12, 21)), txn(-45, "Telekom", date(12, 21))]
        for count in 0...2 {
            let links = explicit && count > 0
                ? [RecurringOccurrence(commitmentID: power.id, transactionID: payments[0].id)] : []
            let result = plan(Array(payments.prefix(count)), [power, phone], own: 500, now: date(12, 21), links: links)
            #expect(result.open == [125, 45, 0][count])
            #expect(result.free == 375)
        }
    }

    @Test("Wöchentliche Zahlungen: bezahlte zählen einmal, alle späteren bleiben offen", arguments: [true, false])
    func weekly(storesNextDate: Bool) {
        let course = commitment("Kurs", 10, cadence: .weekly, next: storesNextDate ? date(12, 22) : nil)
        let payments = [1, 8, 15].map { txn(-10, "Kurs", date(12, $0)) }
        let result = plan(payments, [course], own: 100, now: date(12, 21))
        #expect(result.spent == 30)
        #expect(result.open == 20) // 22. und 29.
        #expect(result.free == 50)
    }

    @Test("Über dem Betrag: freier Betrag negativ und als solcher erkennbar")
    func overAmount() {
        let result = plan([txn(-480, "Markt", date(12, 5))], [commitment("Strom", 80, next: date(12, 23))], own: 500, now: date(12, 21))
        #expect(result.free == -60)
        #expect(result.isOverAmount)
    }

    @Test("Erstattungen mindern die Ausgaben")
    func refund() {
        let result = plan(
            [txn(-100, "Shop", date(12, 5)), txn(40, "Shop", date(12, 8), kind: .refund)], own: 500, now: date(12, 21)
        )
        #expect(result.spent == 60)
        #expect(result.free == 440)
    }

    @Test("Fremdwährung ohne Kurs und Pläne in Fremdwährung bleiben sichtbar ausgenommen")
    func foreignCurrency() {
        let result = plan(
            [txn(-25, "London", date(12, 5), currency: .gbp), txn(-10, "Markt", date(12, 6))],
            [commitment("US Abo", 20, currency: .usd, next: date(12, 23))], own: 500, now: date(12, 21)
        )
        #expect(result.free == 490)
        #expect(result.forecast.foreignCurrenciesExcluded == [.gbp, .usd])
    }

    @Test("Ausgaben zählen bis zum Ende des heutigen Tages, spätere noch nicht")
    func todayCutoff() {
        let result = plan(
            [txn(-10, "Heute", date(12, 21, hour: 23)), txn(-99, "Morgen", day(12, 22))], own: 500, now: date(12, 21)
        )
        #expect(result.spent == 10)
    }

    // MARK: - Gehaltszeitraum

    @Test("Gehaltszeitraum über den Monatswechsel: Ausgaben und Termine beider Monate")
    func acrossMonthBoundary() {
        let result = plan(
            [salary(2850, date(11, 28)), txn(-50, "Davor", date(11, 27)), txn(-200, "Markt", date(11, 29)), txn(-100, "Markt", date(12, 3))],
            [
                commitment("ACME", 2850, .income, next: date(11, 28)),
                commitment("Miete", 900, next: date(12, 27)),
                commitment("Strom", 80, next: date(12, 28)) // Gehaltstag: Folgezeitraum
            ],
            now: date(12, 21)
        )
        #expect(result.period.interval == DateInterval(start: day(11, 28), end: day(12, 28)))
        #expect(result.spent == 300)
        #expect(result.open == 900)
        #expect(result.amount == 2850)
        #expect(result.free == 1650)
        #expect(result.daysRemaining == 7)
    }

    @Test("Überfälliges Gehalt: Zeitraum bleibt offen, das ausstehende Gehalt zählt nicht mit")
    func overdueSalary() {
        let income = commitment("ACME", 2850, .income, next: date(12, 1))
        let transactions = [salary(2850, date(12, 1)), txn(-1000, "Markt", date(12, 5))]
        for now in [date(1, 1, year: 2027), date(1, 3, year: 2027)] {
            let result = plan(transactions, [income], now: now)
            #expect(result.period.kind == .salary(payday: nil))
            #expect(result.period.interval.start == day(12, 1))
            #expect(result.period.interval.end > now)
            #expect(result.daysRemaining == 1)
            #expect(result.amount == 2850)
            #expect(result.free == 1850)
        }
        // Zu lange aus: kein verlässlicher Zyklus, der Januar gilt.
        let late = plan(transactions, [income], now: date(1, 12, year: 2027))
        #expect(late.period.kind == .calendarMonth)
        #expect(late.period.interval == DateInterval(start: day(1, 1, year: 2027), end: day(2, 1, year: 2027)))
        #expect(late.amount == 2850) // Januargehalt noch erwartet
        #expect(late.spent == 0)
    }

    @Test("Vorzeitiges Gehalt eröffnet den neuen Zeitraum genau einmal")
    func earlySalary() {
        let income = commitment("ACME", 2850, .income, next: date(1, 1, year: 2027))
        let result = plan(
            [salary(2850, date(12, 1)), txn(-1000, "Markt", date(12, 5)), salary(2850, date(12, 30))],
            [income], now: date(12, 30)
        )
        #expect(result.period.interval == DateInterval(start: day(12, 30), end: day(1, 30, year: 2027)))
        #expect(result.amount == 2850)
        #expect(result.spent == 0)
    }

    @Test("Mehrere Einnahmen: die größte bestimmt den Zeitraum, noch fällige kommen dazu")
    func severalIncomes() {
        let result = plan(
            [salary(2850, date(12, 1)), salary(400, date(11, 20), name: "NEBENJOB")],
            [
                commitment("NEBENJOB", 400, .income, next: date(12, 23)),
                commitment("ACME", 2850, .income, next: date(12, 1)),
                commitment("BONUS", 9000, .income, cadence: .yearly, next: date(6, 1, year: 2027))
            ],
            now: date(12, 21)
        )
        #expect(result.period.interval.start == day(12, 1))
        #expect(result.amount == 3250)
    }

    @Test("Eine Spesenerstattung des Arbeitgebers eröffnet keinen Gehaltszeitraum")
    func smallEmployerPayment() {
        var income = commitment("ACME", 2850, .income, next: date(12, 1))
        income.amountPolicy = .fluctuating
        let result = plan([salary(2790, date(12, 1)), salary(60, date(12, 15))], [income], now: date(12, 21))
        #expect(result.period.interval.start == day(12, 1))
        #expect(result.amount == 2850)
    }

    @Test("Zugeordnetes Gehalt mit abweichendem Betrag eröffnet den Zeitraum")
    func assignedSalary() {
        let income = commitment("ACME", 2850, .income, next: date(12, 1))
        let raised = salary(3400, date(12, 1), name: "Neue Firma")
        let result = plan(
            [salary(2850, date(11, 1)), raised], [income], now: date(12, 21),
            links: [RecurringOccurrence(commitmentID: income.id, transactionID: raised.id)]
        )
        #expect(result.period.interval.start == day(12, 1))
        #expect(result.amount == 3400)
    }

    @Test("Gehalt ohne bisherige Zahlung: Kalendermonat mit erwarteter Einnahme")
    func salaryWithoutHistory() {
        let result = plan([], [commitment("ACME", 2850, .income, next: date(12, 28))], now: date(12, 21))
        #expect(result.period.kind == .calendarMonth)
        #expect(result.amount == 2850)
    }

    // MARK: - Was wäre, wenn

    @Test("Was wäre, wenn rechnet mit demselben Zeitraum und derselben Grundlage")
    func whatIf() {
        let rent = commitment("Miete", 900, next: date(12, 28))
        let side = commitment("NEBENJOB", 400, .income, next: date(12, 23))
        let all = inputs(
            [salary(2850, date(12, 1))],
            [commitment("ACME", 2850, .income, next: date(12, 1)), side, rent], now: date(12, 21)
        )
        let base = all.plan(ownAmount: nil)
        #expect(base.free == 2350)
        #expect(base.forecast.openCommitmentIDs == [rent.id, side.id])
        #expect(all.plan(base, applying: ForecastWhatIfScenario(paused: [side.id])).free == 1950)
        #expect(all.plan(base, applying: ForecastWhatIfScenario(amounts: [rent.id: 1000])).free == 2250)
    }
}
