import Foundation
import Testing

@testable import FinanceTracker

/// Salary-Cycle-Semantik: AKTIVER Zeitraum des Nutzers,
/// nicht der historisch abgeschlossene Zyklus.
@Suite("SalaryCycleActivePeriod")
struct SalaryCycleActivePeriodTests {

    private let timezone = TimeZone(identifier: "Europe/Berlin")!

    private func makeCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timezone
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        makeCalendar().date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func income(cadence: RecurringCommitment.Cadence = .monthly) -> RecurringCommitment {
        RecurringCommitment(
            name: "Gehalt Acme",
            merchantKey: "GEHALT ACME",
            direction: .income,
            cadence: cadence,
            amountPolicy: .fixed,
            expectedAmount: 2000,
            currency: .eur,
            nextExpectedDate: nil,
            status: .active
        )
    }

    private func salaryTransaction(on date: Date) -> Transaction {
        Transaction(
            accountID: UUID(),
            source: .manual,
            kind: .income,
            amount: Money(amount: 2000, currency: .eur),
            bookedAt: date,
            rawDescription: "Gehalt Acme GmbH",
            merchantDisplayName: "Gehalt Acme GmbH"
        )
    }

    private func interval(
        commitment: RecurringCommitment? = nil,
        containing reference: Date,
        payments: [Date],
        cadence: RecurringCommitment.Cadence = .monthly
    ) throws -> DateInterval {
        let commitment = commitment ?? income(cadence: cadence)
        let budget = Budget(
            name: "Gehalts-Budget",
            amount: 300,
            currency: .eur,
            periodPolicy: .salaryCycle(recurringIncomeID: commitment.id)
        )
        return try BudgetPeriodResolver().interval(
            for: budget,
            containing: reference,
            calendar: makeCalendar(),
            recurringCommitments: [commitment],
            transactions: payments.map { salaryTransaction(on: $0) },
            explicitOccurrences: []
        )
    }

    @Test("Letzte Zahlung 28.07., Referenz 15.08. → aktiver Zyklus [28.07., 28.08.)")
    func activeCycleBetweenPayments() throws {
        let interval = try interval(
            containing: date(2026, 8, 15),
            payments: [date(2026, 6, 28), date(2026, 7, 28)]
        )
        #expect(interval.start == date(2026, 7, 28, 0))
        #expect(interval.end == date(2026, 8, 28, 0))
        // Der angefragte Zeitpunkt liegt WIRKLICH im Intervall.
        #expect(interval.contains(date(2026, 8, 15)))
    }

    @Test("Eine historische Zahlung genügt: Schedule-basiertes Ende")
    func singlePaymentUsesScheduleEnd() throws {
        let interval = try interval(
            containing: date(2026, 8, 15),
            payments: [date(2026, 7, 28)]
        )
        #expect(interval.start == date(2026, 7, 28, 0))
        #expect(interval.end == date(2026, 8, 28, 0))
        #expect(interval.contains(date(2026, 8, 15)))
    }

    @Test("Irreguläre reale nächste Zahlung schlägt die Prognose (actual wins)")
    func actualNextPaymentWins() throws {
        // Zahlung am 25.08. (vorzeitig statt 28.08.), die Referenz vom
        // 20.08. liegt noch im alten Zyklus, der von der REALen Zahlung
        // geschlossen wird.
        let interval = try interval(
            containing: date(2026, 8, 20),
            payments: [date(2026, 7, 28), date(2026, 8, 25)]
        )
        #expect(interval.start == date(2026, 7, 28, 0))
        #expect(interval.end == date(2026, 8, 25, 0))
        #expect(interval.contains(date(2026, 8, 20)))
    }

    @Test("Gehalt überfällig: der Zyklus bleibt offen und enthält die Referenz")
    func overdueSalaryKeepsCycleOpen() throws {
        // Prognose 28.08., Gehalt bis 30.08. nicht eingegangen.
        let interval = try interval(
            containing: date(2026, 8, 30),
            payments: [date(2026, 6, 28), date(2026, 7, 28)]
        )
        #expect(interval.start == date(2026, 7, 28, 0))
        #expect(interval.containsHalfOpen(date(2026, 8, 30)))
        // Der ganze heutige Tag gehört dazu, auch eine Buchung am Abend.
        #expect(interval.containsHalfOpen(date(2026, 8, 30, 23)))
    }

    @Test("Gehalt überfällig, dann eingegangen: dieselben Tage bleiben im alten Zyklus")
    func lateSalaryClosesCycleAtActualDate() throws {
        let interval = try interval(
            containing: date(2026, 8, 30),
            payments: [date(2026, 7, 28), date(2026, 8, 31)]
        )
        #expect(interval.start == date(2026, 7, 28, 0))
        #expect(interval.end == date(2026, 8, 31, 0))
    }

    @Test("Eine Spesenerstattung des Arbeitgebers eröffnet auch im Budget keinen Zyklus")
    func smallEmployerPaymentDoesNotStartCycle() throws {
        var salary = income()
        salary.amountPolicy = .fluctuating
        var expenses = salaryTransaction(on: date(2026, 8, 10))
        expenses.amount = Money(amount: 60, currency: .eur)
        let interval = try BudgetPeriodResolver().interval(
            for: Budget(name: "Gehalts-Budget", amount: 300, periodPolicy: .salaryCycle(recurringIncomeID: salary.id)),
            containing: date(2026, 8, 15),
            calendar: makeCalendar(),
            recurringCommitments: [salary],
            transactions: [salaryTransaction(on: date(2026, 7, 28)), expenses],
            explicitOccurrences: []
        )
        #expect(interval.start == date(2026, 7, 28, 0))
    }

    @Test("Keine Zahlung vor der Referenz → insufficientSalaryHistory")
    func noPaymentBeforeReferenceThrows() {
        let commitment = income()
        do {
            _ = try interval(
                commitment: commitment,
                containing: date(2026, 8, 10),
                payments: [date(2026, 9, 28)] // nur zukünftige Zahlung
            )
            Issue.record("Erwartete insufficientSalaryHistory")
        } catch let error as BudgetPeriodResolverError {
            #expect(error == .insufficientSalaryHistory(incomeID: commitment.id))
        } catch {
            Issue.record("Falscher Fehlertyp: \(error)")
        }
    }
}
