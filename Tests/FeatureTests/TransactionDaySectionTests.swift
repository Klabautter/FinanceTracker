import Foundation
import Testing

@testable import FinanceTracker

@Suite("TransactionDaySection")
struct TransactionDaySectionTests {
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Vienna") ?? .gmt
        return calendar
    }

    private static func date(_ day: Int, hour: Int = 12, month: Int = 11, year: Int = 2026) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)) ?? .distantPast
    }

    private static func transaction(on date: Date) -> Transaction {
        Transaction(
            accountID: UUID(),
            source: .manual,
            amount: Money(amount: -10, currency: .eur),
            bookedAt: date
        )
    }

    @Test("Aufeinanderfolgende Buchungen eines Tages bilden einen Abschnitt, die Reihenfolge bleibt")
    func groupsConsecutiveDays() {
        let transactions = [
            Self.transaction(on: Self.date(25, hour: 18)),
            Self.transaction(on: Self.date(25, hour: 9)),
            Self.transaction(on: Self.date(24)),
            Self.transaction(on: Self.date(22, hour: 23)),
            Self.transaction(on: Self.date(22, hour: 1))
        ]

        let sections = TransactionDaySection.sections(transactions, calendar: Self.calendar)

        #expect(sections.map(\.transactions.count) == [2, 1, 2])
        #expect(sections.map(\.day) == [25, 24, 22].map { Self.calendar.startOfDay(for: Self.date($0)) })
        #expect(sections.flatMap(\.transactions).map(\.id) == transactions.map(\.id))
    }

    @Test("Kehrt ein Tag in anderer Sortierung wieder, bleiben die Abschnitts-IDs eindeutig")
    func keepsIdentifiersUniqueForRepeatedDays() {
        let transactions = [
            Self.transaction(on: Self.date(25)),
            Self.transaction(on: Self.date(24)),
            Self.transaction(on: Self.date(25))
        ]

        let sections = TransactionDaySection.sections(transactions, calendar: Self.calendar)

        #expect(sections.count == 3)
        #expect(Set(sections.map(\.id)).count == 3)
    }

    @Test("Ohne Buchungen gibt es keine Abschnitte")
    func emptyInput() {
        #expect(TransactionDaySection.sections([], calendar: Self.calendar).isEmpty)
    }

    @Test("Titel: heute, gestern, sonst Datum; fremdes Jahr mit Jahreszahl")
    func titles() {
        let now = Self.date(25, hour: 15)
        let locale = Locale(identifier: "de_AT")
        func title(_ day: Date) -> String {
            TransactionDaySection.title(for: Self.calendar.startOfDay(for: day), relativeTo: now, calendar: Self.calendar, locale: locale)
        }

        #expect(title(Self.date(25)) == String(localized: "Heute"))
        #expect(title(Self.date(24)) == String(localized: "Gestern"))
        #expect(title(Self.date(20)).contains("20"))
        #expect(!title(Self.date(20)).contains("2026"))
        #expect(title(Self.date(20, year: 2025)).contains("2025"))
    }
}
