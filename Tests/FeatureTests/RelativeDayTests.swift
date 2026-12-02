import Foundation
import Testing

@testable import FinanceTracker

@Suite("AppDateFormatter.relativeShortDay")
struct RelativeDayTests {
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Vienna") ?? .gmt
        return calendar
    }
    private static let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 12))!
    private static func day(_ d: Int, month: Int = 11, year: Int = 2026) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: d, hour: 9))!
    }

    @Test("Heute, Gestern und Morgen relativ")
    func relativeWords() {
        #expect(AppDateFormatter.relativeShortDay(Self.day(29), now: Self.now, calendar: Self.calendar) == String(localized: "Heute"))
        #expect(AppDateFormatter.relativeShortDay(Self.day(28), now: Self.now, calendar: Self.calendar) == String(localized: "Gestern"))
        #expect(AppDateFormatter.relativeShortDay(Self.day(30), now: Self.now, calendar: Self.calendar) == String(localized: "Morgen"))
    }

    @Test("Sonst Tag und Monat, im Vorjahr mit Jahr")
    func absoluteDates() {
        let locale = Locale(identifier: "de_DE")
        let thisYear = AppDateFormatter.relativeShortDay(Self.day(27), now: Self.now, calendar: Self.calendar, locale: locale)
        #expect(thisYear.contains("27") && !thisYear.contains("2026"))
        let lastYear = AppDateFormatter.relativeShortDay(Self.day(27, year: 2025), now: Self.now, calendar: Self.calendar, locale: locale)
        #expect(lastYear.contains("2025"))
    }
}
