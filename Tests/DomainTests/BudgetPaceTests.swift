import Foundation
import Testing

@testable import FinanceTracker

/// Eine Hochrechnung für Übersicht, Plan und Budgets.
@Suite("Budget-Tempo")
struct BudgetPaceTests {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return c
    }()

    private func date(_ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, year: Int = 2026) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func progress(_ spent: Decimal, of limit: Decimal, _ start: Date, _ end: Date) -> BudgetProgress {
        BudgetProgress(
            budget: Budget(name: "Lebensmittel", amount: limit, categoryIDs: []),
            spent: spent, currency: .eur, period: DateInterval(start: start, end: end)
        )
    }

    /// 438 € in 21 Tagen (heute zählt mit) sind 20,86 € am Tag. Nach dem 23.
    /// stehen 479,71 €, nach dem 24. 500,57 €. „Aufgebraucht am“ ist der Tag,
    /// an dem die Summe das Limit überschreitet, also der 24. Ohne den
    /// laufenden Tag gerechnet kam fälschlich der 23. heraus.
    @Test("438 von 500 € am 21. Dezember: aufgebraucht am 24., zu jeder Uhrzeit")
    func depletionDay() throws {
        let budget = progress(438, of: 500, date(12, 1), date(1, 1, year: 2027))
        for now in [date(12, 21), date(12, 21, 12), date(12, 21, 23, 59)] {
            let pace = try #require(budget.pace(now: now, calendar: calendar))
            #expect(pace.projectedSpent == Decimal(string: "646.57"))
            #expect(pace.projectedOverrun == Decimal(string: "146.57"))
            #expect(pace.depletionDay == date(12, 24))
        }
    }

    /// 10 € am Tag erreichen 200 € am 20. genau; überschritten wird erst am 21.
    @Test("Genau erreichtes Limit ist noch nicht überschritten")
    func exactLimit() {
        let budget = progress(100, of: 200, date(11, 1), date(12, 1))
        #expect(budget.pace(now: date(11, 10, 9), calendar: calendar)?.depletionDay == date(11, 21))
        // 300 € reichen exakt bis zum Monatsende.
        let enough = progress(100, of: 300, date(11, 1), date(12, 1)).pace(now: date(11, 10, 9), calendar: calendar)
        #expect(enough?.projectedOverrun == nil)
        #expect(enough?.depletionDay == nil)
    }

    @Test("Zeitumstellung verschiebt weder Tageszahl noch Datum", arguments: [3, 10])
    func daylightSaving(month: Int) {
        // 31 Tage, Umstellung am letzten Sonntag; 20 € am Tag, Limit 570 €.
        let budget = progress(400, of: 570, date(month, 1), date(month + 1, 1))
        for hour in [0, 23] {
            let pace = budget.pace(now: date(month, 20, hour), calendar: calendar)
            #expect(pace?.projectedSpent == 620)
            #expect(pace?.depletionDay == date(month, 29))
        }
    }

    @Test("Eigener Periodenbeginn, auch mit Uhrzeit des Gehaltseingangs")
    func customPeriodStart() {
        // 15.10. bis 14.11.: am 24.10. ist der zehnte Tag.
        for startHour in [0, 14] {
            let budget = progress(100, of: 200, date(10, 15, startHour), date(11, 15, startHour))
            let pace = budget.pace(now: date(10, 24, 9), calendar: calendar)
            #expect(pace?.projectedSpent == 310)
            #expect(pace?.depletionDay == date(11, 4))
        }
    }

    @Test("Überzogen, ohne Ausgaben, im Plus oder außerhalb: keine Hochrechnung über dem Limit")
    func noOverrun() {
        let start = date(12, 1), end = date(1, 1, year: 2027), now = date(12, 21, 12)
        let over = progress(501, of: 500, start, end).pace(now: now, calendar: calendar)
        #expect(over != nil)
        #expect(over?.projectedOverrun == nil)
        #expect(over?.depletionDay == nil)
        #expect(progress(0, of: 500, start, end).pace(now: now, calendar: calendar) == nil)
        #expect(progress(-20, of: 500, start, end).pace(now: now, calendar: calendar) == nil)
        #expect(progress(438, of: 500, start, end).pace(now: end, calendar: calendar) == nil)
    }

    @MainActor
    @Test("Zeile, Status und Text folgen derselben Hochrechnung; verborgen ohne Betrag")
    func rowUsesPace() throws {
        let budget = progress(438, of: 500, date(12, 1), date(1, 1, year: 2027))
        let now = date(12, 21, 12)
        let pace = try #require(budget.pace(now: now, calendar: calendar))
        let row = BudgetOverviewRow(budget, now: now, calendar: calendar)
        #expect(row.status == .atRisk)
        #expect(row.projection == pace.projectedSpent)
        #expect(row.projectedOverrun == pace.projectedOverrun)
        #expect(row.depletionDay == pace.depletionDay)
        #expect(BudgetOverviewPresentation.projection(for: budget, now: now, calendar: calendar) == pace.projectedSpent)

        let suite = "BudgetPaceTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let privacy = PrivacyPresentationState(defaults: defaults, forcedHidesAmounts: false)
        #expect(BudgetOverviewPresentation.overrunLabel(for: row, privacy: privacy)?.contains("147") == true)
        privacy.hidesAmounts = true
        let hidden = try #require(BudgetOverviewPresentation.overrunLabel(for: row, privacy: privacy))
        #expect(hidden.rangeOfCharacter(from: .decimalDigits) == nil)

        let over = BudgetOverviewRow(progress(501, of: 500, date(12, 1), date(1, 1, year: 2027)), now: now, calendar: calendar)
        #expect(over.status == .over)
        #expect(BudgetOverviewPresentation.overrunLabel(for: over, privacy: privacy) == nil)
    }
}
