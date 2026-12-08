import Foundation
import Testing

@testable import FinanceTracker

/// „Noch verfügbar" mit Budgets, deren Periode nicht der Kalendermonat ist
/// (Gehaltszyklus, Monatsbeginn ≠ 1.): Sie reservieren den Teil ihres
/// Rests, der in die Prognoseperiode fällt, statt still zu entfallen.
struct ForecastBudgetPeriodTests {
    private let service = ForecastService()

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return c
    }()

    /// 15.03.2026, 12:00.
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 3, day: 15, hour: 12))! }

    /// März 2026 (Prognoseperiode = Kalendermonat wie im Dashboard).
    private var period: DateInterval { DateInterval(start: day(3, 1), end: day(4, 1)) }

    private func day(_ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day))!
    }

    private func salaryBudget(_ amount: Decimal, categoryIDs: Set<UUID> = []) -> Budget {
        Budget(
            name: "Gehalt zu Gehalt",
            amount: amount,
            periodPolicy: .salaryCycle(recurringIncomeID: UUID()),
            categoryIDs: categoryIDs
        )
    }

    private func forecast(
        budgets: [Budget],
        progresses: [BudgetProgress],
        commitments: [RecurringCommitment] = []
    ) -> ForecastSnapshot {
        service.forecast(
            period: period,
            transactions: [],
            budgets: budgets,
            budgetProgresses: progresses,
            commitments: commitments,
            baseCurrency: .eur,
            calendar: calendar,
            now: now
        )
    }

    private func rent(_ amount: Decimal, categoryID: UUID, due: Date) -> RecurringCommitment {
        RecurringCommitment(
            name: "Miete",
            merchantKey: "MIETE",
            direction: .expense,
            cadence: .monthly,
            amountPolicy: .fixed,
            expectedAmount: amount,
            currency: .eur,
            categoryID: categoryID,
            nextExpectedDate: due,
            status: .active
        )
    }

    @Test("Gehaltszyklus endet im Monat: voller Rest wird reserviert")
    func salaryCycleEndingInPeriodReservesFullRemaining() {
        let budget = salaryBudget(600)
        let progress = BudgetProgress(
            budget: budget, spent: 200, currency: .eur,
            period: DateInterval(start: day(2, 25), end: day(3, 25))
        )

        let snapshot = forecast(budgets: [budget], progresses: [progress])

        #expect(snapshot.remainingBudgetReservation == 400)
        #expect(snapshot.availableAmount == -400)
        #expect(snapshot.budgetReservations == [
            ForecastBudgetReservation(budgetID: budget.id, remaining: 400, reserved: 400, daysInPeriod: 0, daysRemaining: 0)
        ])
        #expect(!snapshot.hasProratedBudgetReservations)
        #expect(snapshot.budgetIDsOutsidePeriod.isEmpty)
    }

    @Test("Gehaltszyklus reicht über das Monatsende: Rest anteilig nach Tagen")
    func salaryCycleBeyondPeriodIsProrated() {
        let budget = salaryBudget(260)
        let progress = BudgetProgress(
            budget: budget, spent: 0, currency: .eur,
            period: DateInterval(start: day(3, 10), end: day(4, 10))
        )

        let snapshot = forecast(budgets: [budget], progresses: [progress])

        // Rest gilt 15.03.–09.04. (26 Tage), davon 17 im März.
        #expect(snapshot.remainingBudgetReservation == 170)
        #expect(snapshot.budgetReservations.first?.daysInPeriod == 17)
        #expect(snapshot.budgetReservations.first?.daysRemaining == 26)
        #expect(snapshot.budgetReservations.first?.remaining == 260)
        #expect(snapshot.hasProratedBudgetReservations)
    }

    @Test("Anteilige Reservation wird auf Cent gerundet")
    func proratedReservationIsRoundedToCents() {
        let budget = salaryBudget(100)
        let progress = BudgetProgress(
            budget: budget, spent: 0, currency: .eur,
            period: DateInterval(start: day(3, 10), end: day(4, 10))
        )

        let snapshot = forecast(budgets: [budget], progresses: [progress])

        // 100 × 17 / 26 = 65,3846…
        #expect(snapshot.remainingBudgetReservation == Decimal(string: "65.38")!)
    }

    @Test("Monatsbeginn am 20.: laufende Periode endet im März, voller Rest")
    func customStartDayEndingInPeriodReservesFullRemaining() {
        let categoryID = UUID()
        let budget = Budget(
            name: "Lebensmittel",
            amount: 300,
            periodPolicy: .calendarMonth(startDay: 20),
            categoryIDs: [categoryID]
        )
        let progress = BudgetProgress(
            budget: budget, spent: 100, currency: .eur,
            period: DateInterval(start: day(2, 20), end: day(3, 20))
        )

        let snapshot = forecast(budgets: [budget], progresses: [progress])

        #expect(snapshot.remainingBudgetReservation == 200)
        #expect(!snapshot.hasProratedBudgetReservations)
    }

    @Test("Monatsbeginn am 10.: Periode bis 10.04. wird anteilig reserviert")
    func customStartDayBeyondPeriodIsProrated() {
        let categoryID = UUID()
        let budget = Budget(
            name: "Lebensmittel",
            amount: 400,
            periodPolicy: .calendarMonth(startDay: 10),
            categoryIDs: [categoryID]
        )
        let progress = BudgetProgress(
            budget: budget, spent: 140, currency: .eur,
            period: DateInterval(start: day(3, 10), end: day(4, 10))
        )

        let snapshot = forecast(budgets: [budget], progresses: [progress])

        #expect(snapshot.remainingBudgetReservation == 170)
    }

    @Test("Zyklus beginnt erst nach heute im Monat: nur der Anteil bis Monatsende")
    func futureCycleStartingInPeriodIsProratedFromItsStart() {
        let budget = salaryBudget(310)
        let progress = BudgetProgress(
            budget: budget, spent: 0, currency: .eur,
            period: DateInterval(start: day(3, 25), end: day(4, 25))
        )

        let snapshot = forecast(budgets: [budget], progresses: [progress])

        // 25.03.–24.04. (31 Tage), davon 7 im März.
        #expect(snapshot.remainingBudgetReservation == 70)
    }

    @Test("Anteilig reserviertes Budget deckt Fixkosten nur bis zu seinem Monatsanteil")
    func proratedReservationLimitsCommitmentCoverage() {
        let categoryID = UUID()
        let budget = Budget(
            name: "Wohnen",
            amount: 52,
            periodPolicy: .calendarMonth(startDay: 10),
            categoryIDs: [categoryID]
        )
        let progress = BudgetProgress(
            budget: budget, spent: 0, currency: .eur,
            period: DateInterval(start: day(3, 10), end: day(4, 10))
        )

        let snapshot = forecast(
            budgets: [budget],
            progresses: [progress],
            commitments: [rent(60, categoryID: categoryID, due: day(3, 20))]
        )

        // 52 × 17 / 26 = 34 im März reserviert; 26 der Miete bleiben offen.
        #expect(snapshot.remainingBudgetReservation == 34)
        #expect(snapshot.expectedFixedCosts == 26)
        #expect(snapshot.availableAmount == -60)
    }

    @Test("Gehaltszyklus-Budget deckt Fixkosten seiner Kategorie (keine Doppelzählung)")
    func salaryCycleBudgetCoversCommitment() {
        let categoryID = UUID()
        let budget = salaryBudget(500, categoryIDs: [categoryID])
        let progress = BudgetProgress(
            budget: budget, spent: 100, currency: .eur,
            period: DateInterval(start: day(2, 25), end: day(3, 25))
        )

        let snapshot = forecast(
            budgets: [budget],
            progresses: [progress],
            commitments: [rent(150, categoryID: categoryID, due: day(3, 20))]
        )

        #expect(snapshot.remainingBudgetReservation == 400)
        #expect(snapshot.expectedFixedCosts == 0)
        #expect(snapshot.availableAmount == -400)
    }

    @Test("Budget ohne Überlappung reserviert nichts und wird ausgewiesen")
    func nonOverlappingBudgetIsReported() {
        let next = salaryBudget(300)
        let progress = BudgetProgress(
            budget: next, spent: 0, currency: .eur,
            period: DateInterval(start: day(4, 1), end: day(5, 1))
        )

        let snapshot = forecast(budgets: [next], progresses: [progress])

        #expect(snapshot.remainingBudgetReservation == 0)
        #expect(snapshot.budgetReservations.isEmpty)
        #expect(snapshot.budgetIDsOutsidePeriod == [next.id])
    }

    @Test("Bereits abgelaufene Budgetperiode im Monat reserviert nichts mehr")
    func expiredOverlappingPeriodReservesNothing() {
        let budget = salaryBudget(300)
        let progress = BudgetProgress(
            budget: budget, spent: 0, currency: .eur,
            period: DateInterval(start: day(2, 10), end: day(3, 10))
        )

        let snapshot = forecast(budgets: [budget], progresses: [progress])

        #expect(snapshot.remainingBudgetReservation == 0)
        #expect(snapshot.budgetReservations.first?.remaining == 300)
        #expect(snapshot.budgetReservations.first?.reserved == 0)
    }

    @Test("Kalendermonats-Budget mit identischer Periode bleibt unverändert voll")
    func matchingPeriodIsUnchanged() {
        let budget = Budget(name: "Alles", amount: 250)
        let progress = BudgetProgress(budget: budget, spent: 50, currency: .eur, period: period)

        let snapshot = forecast(budgets: [budget], progresses: [progress])

        #expect(snapshot.remainingBudgetReservation == 200)
        #expect(!snapshot.hasProratedBudgetReservations)
        #expect(snapshot.budgetIDsOutsidePeriod.isEmpty)
    }
}
