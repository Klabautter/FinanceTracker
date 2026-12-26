import Foundation
import Testing

@testable import FinanceTracker

@Suite("RecurringScheduleService")
struct RecurringScheduleServiceTests {

    private let service = RecurringScheduleService()

    private func calendar(timeZone: String = "Europe/Berlin") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZone)!
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12, minute: Int = 0, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func components(of date: Date, calendar: Calendar) -> (year: Int, month: Int, day: Int) {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return (c.year!, c.month!, c.day!)
    }

    private func commitment(cadence: RecurringCommitment.Cadence, nextExpected: Date? = nil) -> RecurringCommitment {
        RecurringCommitment(
            name: "Test",
            cadence: cadence,
            expectedAmount: 10,
            nextExpectedDate: nextExpected
        )
    }

    @Test("Weekly: exakt +7 Kalendertage")
    func weekly() {
        let calendar = calendar()
        let start = date(2026, 1, 5, calendar: calendar)
        let next = service.nextDate(after: start, cadence: .weekly, calendar: calendar)!
        #expect(components(of: next, calendar: calendar).day == 12)
    }

    @Test("Monthly: 15.01. → 15.02. → 15.03.")
    func monthlyNormal() {
        let calendar = calendar()
        var cursor = date(2026, 1, 15, calendar: calendar)
        for expected in [15, 15] {
            cursor = service.nextDate(after: cursor, cadence: .monthly, calendar: calendar)!
            #expect(components(of: cursor, calendar: calendar).day == expected)
        }
    }

    @Test("Monthly EOM: 31.01. → 28.02. → 31.03. → 30.04.")
    func monthlyEndOfMonth() {
        let calendar = calendar()
        var cursor = date(2026, 1, 31, calendar: calendar)

        cursor = service.nextDate(after: cursor, cadence: .monthly, calendar: calendar)!
        #expect(components(of: cursor, calendar: calendar).month == 2)
        #expect(components(of: cursor, calendar: calendar).day == 28)

        cursor = service.nextDate(after: cursor, cadence: .monthly, calendar: calendar)!
        #expect(components(of: cursor, calendar: calendar).month == 3)
        #expect(components(of: cursor, calendar: calendar).day == 31)

        cursor = service.nextDate(after: cursor, cadence: .monthly, calendar: calendar)!
        #expect(components(of: cursor, calendar: calendar).month == 4)
        #expect(components(of: cursor, calendar: calendar).day == 30)
    }

    @Test("Monthly EOM über Schaltjahr: 31.01.2024 → 29.02.2024")
    func monthlyLeapYearFebruary() {
        let calendar = calendar()
        var cursor = date(2024, 1, 31, calendar: calendar)
        cursor = service.nextDate(after: cursor, cadence: .monthly, calendar: calendar)!
        let c = components(of: cursor, calendar: calendar)
        #expect(c.month == 2 && c.day == 29)
    }

    @Test("Quarterly: 31.01. → 30.04. → 31.07. (EOM-Anchor)")
    func quarterly() {
        let calendar = calendar()
        var cursor = date(2026, 1, 31, calendar: calendar)

        cursor = service.nextDate(after: cursor, cadence: .quarterly, calendar: calendar)!
        var c = components(of: cursor, calendar: calendar)
        #expect(c.month == 4 && c.day == 30)

        cursor = service.nextDate(after: cursor, cadence: .quarterly, calendar: calendar)!
        c = components(of: cursor, calendar: calendar)
        #expect(c.month == 7 && c.day == 31)
    }

    @Test("Yearly: 29.02.2024 → 28.02.2025 (kein 29.02. im Folgejahr)")
    func yearlyFromLeapDay() {
        let calendar = calendar()
        let leapDay = date(2024, 2, 29, calendar: calendar)
        let next = service.nextDate(after: leapDay, cadence: .yearly, calendar: calendar)!
        let c = components(of: next, calendar: calendar)
        #expect(c.year == 2025 && c.month == 2 && c.day == 28)
    }

    @Test("Yearly: 31.12. → 31.12. des Folgejahres")
    func yearly() {
        let calendar = calendar()
        let start = date(2025, 12, 31, calendar: calendar)
        let next = service.nextDate(after: start, cadence: .yearly, calendar: calendar)!
        let c = components(of: next, calendar: calendar)
        #expect(c.year == 2026 && c.month == 12 && c.day == 31)
    }

    @Test("Occurrence-Generierung: mehrere wöchentliche Termine im Intervall")
    func multipleWeeklyOccurrences() {
        let calendar = calendar()
        let commitment = commitment(cadence: .weekly, nextExpected: date(2026, 1, 1, calendar: calendar))
        let interval = DateInterval(
            start: date(2026, 1, 1, calendar: calendar),
            end: date(2026, 1, 31, calendar: calendar)
        )

        let occurrences = service.occurrences(for: commitment, in: interval, calendar: calendar)
        // Ab dem Anker 01.01. wöchentlich: 01., 08., 15., 22., 29.
        let days = occurrences.map { components(of: $0, calendar: calendar).day }
        #expect(days == [1, 8, 15, 22, 29])
    }

    private func days(
        from anchor: Date, months: Int, knownDates: [Date] = [], calendar: Calendar
    ) -> [Int] {
        let end = calendar.date(byAdding: .month, value: months, to: anchor)!
        return service.occurrences(
            for: commitment(cadence: .monthly, nextExpected: anchor),
            in: DateInterval(start: anchor, end: end),
            calendar: calendar,
            knownDates: knownDates
        ).map { components(of: $0, calendar: calendar).day }
    }

    @Test("Der 29. und 30. kehren nach dem Februar zurück, das Monatsende bleibt Monatsende")
    func shortMonthDoesNotMoveThePlan() {
        let calendar = calendar()
        #expect(days(from: date(2026, 1, 30, calendar: calendar), months: 5, calendar: calendar) == [30, 28, 30, 30, 30])
        #expect(days(from: date(2026, 1, 29, calendar: calendar), months: 4, calendar: calendar) == [29, 28, 29, 29])
        #expect(days(from: date(2026, 1, 31, calendar: calendar), months: 5, calendar: calendar) == [31, 28, 31, 30, 31])
    }

    @Test("Gekürzter Anker: bekannte Termine nennen den gemeinten Tag, sonst gilt das Monatsende")
    func clampedAnchorUsesKnownDates() {
        let calendar = calendar()
        let february = date(2026, 2, 28, calendar: calendar)
        func march(_ knownDates: [Date]) -> Int {
            components(of: service.nextDate(
                after: february, cadence: .monthly, calendar: calendar, knownDates: knownDates
            )!, calendar: calendar).day
        }
        #expect(march([]) == 31)
        #expect(march([february, date(2026, 1, 28, calendar: calendar)]) == 28)
        #expect(march([february, date(2026, 1, 30, calendar: calendar)]) == 30)
        #expect(march([february, date(2026, 1, 31, calendar: calendar)]) == 31)
        // Der 30. April ist selbst ein letzter Monatstag und entscheidet nichts.
        #expect(march([date(2025, 4, 30, calendar: calendar), date(2025, 3, 30, calendar: calendar)]) == 30)
        #expect(march([date(2025, 4, 30, calendar: calendar), date(2025, 3, 31, calendar: calendar)]) == 31)
    }

    @Test("Ohne Termin gibt es kein Vorkommen", arguments: RecurringCommitment.Cadence.allCases)
    func undatedPlanHasNoOccurrences(cadence: RecurringCommitment.Cadence) {
        let calendar = calendar()
        #expect(service.occurrences(
            for: commitment(cadence: cadence),
            in: DateInterval(start: date(2026, 1, 1, calendar: calendar), end: date(2027, 1, 1, calendar: calendar)),
            calendar: calendar
        ).isEmpty)
    }

    @Test("Occurrence am Intervallende gehört zur Folgeperiode")
    func occurrenceAtExclusiveEndIsExcluded() {
        let calendar = calendar()
        let septemberStart = date(2026, 9, 1, calendar: calendar)
        let octoberStart = date(2026, 10, 1, calendar: calendar)
        let commitment = commitment(cadence: .monthly, nextExpected: septemberStart)

        let occurrences = service.occurrences(
            for: commitment,
            in: DateInterval(start: septemberStart, end: octoberStart),
            calendar: calendar
        )

        #expect(occurrences == [septemberStart])
    }

    @Test("Kein Termin vor dem Intervall")
    func noOccurrenceBeforeInterval() {
        let calendar = calendar()
        let commitment = commitment(
            cadence: .monthly,
            nextExpected: date(2026, 3, 10, calendar: calendar)
        )
        let interval = DateInterval(
            start: date(2026, 1, 1, calendar: calendar),
            end: date(2026, 2, 28, calendar: calendar)
        )

        let occurrences = service.occurrences(for: commitment, in: interval, calendar: calendar)
        #expect(occurrences.isEmpty)
    }
}
