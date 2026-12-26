import Foundation
import Testing

@testable import FinanceTracker

@Suite("BudgetPeriodResolver")
struct BudgetPeriodResolverTests {

    private let resolver = BudgetPeriodResolver()

    private func calendar() -> Calendar { .berlin }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        calendar().date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func budget(startDay: Int) -> Budget {
        Budget(name: "Test", amount: 100, periodPolicy: .calendarMonth(startDay: startDay))
    }

    private func day(of date: Date) -> (month: Int, day: Int) {
        let c = calendar()
        let components = c.dateComponents([.month, .day], from: date)
        return (components.month!, components.day!)
    }

    // MARK: - calendarMonth(startDay: 1)

    @Test("Start day 1: normaler Kalendermonat")
    func startDay1() throws {
        let interval = try resolver.interval(
            for: budget(startDay: 1),
            containing: date(2026, 3, 15),
            calendar: calendar(),
            explicitOccurrences: []
        )
        #expect(day(of: interval.start) == (3, 1))
        #expect(day(of: interval.end) == (4, 1))
    }

    @Test("Start day 1 über Jahreswechsel: Dezember → Januar")
    func decemberToJanuary() throws {
        let interval = try resolver.interval(
            for: budget(startDay: 1),
            containing: date(2026, 12, 20),
            calendar: calendar(),
            explicitOccurrences: []
        )
        #expect(day(of: interval.start) == (12, 1))
        #expect(day(of: interval.end) == (1, 1))
    }

    // MARK: - calendarMonth(startDay: 15)

    @Test("Start day 15: 10.02. liegt in der Periode 15.01.–15.02.")
    func startDay15BeforeAnchor() throws {
        let interval = try resolver.interval(
            for: budget(startDay: 15),
            containing: date(2026, 2, 10),
            calendar: calendar(),
            explicitOccurrences: []
        )
        #expect(day(of: interval.start) == (1, 15))
        #expect(day(of: interval.end) == (2, 15))
    }

    @Test("Start day 15: 20.02. liegt in der Periode 15.02.–15.03.")
    func startDay15AfterAnchor() throws {
        let interval = try resolver.interval(
            for: budget(startDay: 15),
            containing: date(2026, 2, 20),
            calendar: calendar(),
            explicitOccurrences: []
        )
        #expect(day(of: interval.start) == (2, 15))
        #expect(day(of: interval.end) == (3, 15))
    }

    @Test("Start day 31 im Februar: geklemmt auf Monatsende (Schaltjahr)")
    func startDay31FebruaryLeapYear() throws {
        let interval = try resolver.interval(
            for: budget(startDay: 31),
            containing: date(2024, 2, 15),
            calendar: calendar(),
            explicitOccurrences: []
        )
        // Periode: 31.01.2024: 29.02.2024 (geklämmt)
        #expect(day(of: interval.start) == (1, 31))
        #expect(day(of: interval.end) == (2, 29))
    }

    @Test("Start day 31 im Februar (kein Schaltjahr): geklemmt auf 28.")
    func startDay31February() throws {
        let interval = try resolver.interval(
            for: budget(startDay: 31),
            containing: date(2026, 2, 15),
            calendar: calendar(),
            explicitOccurrences: []
        )
        #expect(day(of: interval.start) == (1, 31))
        #expect(day(of: interval.end) == (2, 28))
    }

    // MARK: - progress

    @Test("Elapsed zählt den laufenden Tag mit: 1. Tag = 1, 2. Tag = 2, letzter Tag = alle")
    func progressCountsToday() {
        let interval = DateInterval(
            start: date(2026, 3, 1, hour: 0),
            end: date(2026, 4, 1, hour: 0)
        )
        let c = calendar()
        #expect(resolver.progress(in: interval, now: date(2026, 3, 1), calendar: c).elapsedDays == 1)
        #expect(resolver.progress(in: interval, now: date(2026, 3, 2), calendar: c).elapsedDays == 2)
        #expect(resolver.progress(in: interval, now: date(2026, 3, 31), calendar: c).elapsedDays == 31)
    }

    @Test("Prognose: gleichmäßige Ausgaben bis heute ergeben genau das Monatsende")
    func projectionUsesDaysIncludingToday() {
        let interval = DateInterval(
            start: date(2026, 3, 1, hour: 0),
            end: date(2026, 4, 1, hour: 0)
        )
        // 10 € pro Tag, 15 Tage inklusive heute → 150 € ausgegeben.
        let counts = resolver.progress(in: interval, now: date(2026, 3, 15), calendar: calendar())
        let projected = BudgetProgress.projectedMonthEndSpent(
            spent: 150,
            elapsedDays: counts.elapsedDays,
            totalDaysInMonth: counts.totalDays
        )
        #expect(projected == 310)
    }

    @Test("Elapsed klemmt am Intervallende (zukünftiges now)")
    func progressFutureNow() {
        let interval = DateInterval(
            start: date(2026, 3, 1),
            end: date(2026, 4, 1)
        )
        let progress = resolver.progress(in: interval, now: date(2026, 5, 1), calendar: calendar())
        #expect(progress.totalDays == 31)
        #expect(progress.elapsedDays == 31)
    }

    // MARK: - salaryCycle

    @Test("Fehlendes Income-Commitment → kontrollierter Fehler")
    func missingSalaryCommitment() {
        let missingIncomeID = UUID()
        let salaryBudget = Budget(
            name: "Gehalt-zu-Gehalt",
            amount: 1000,
            periodPolicy: .salaryCycle(recurringIncomeID: missingIncomeID)
        )

        #expect(throws: BudgetPeriodResolverError.missingSalaryCommitment(incomeID: missingIncomeID)) {
            try resolver.interval(
                for: salaryBudget,
                containing: date(2026, 3, 15),
                calendar: calendar(),
                recurringCommitments: [],
                transactions: [],
                explicitOccurrences: []
            )
        }
    }
}
