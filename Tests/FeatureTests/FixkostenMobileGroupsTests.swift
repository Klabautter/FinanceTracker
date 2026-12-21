import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("Wiederkehrend: iPhone-Gruppen")
struct FixkostenMobileGroupsTests {
    private static let calendar = Calendar(identifier: .gregorian)
    private static let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 12))!
    private static func day(_ d: Int, month: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: d))!
    }

    @Test("Jeder Eintrag landet in genau einer Zeitgruppe")
    func groupsByTime() {
        let rent = RecurringCommitment(name: "Miete", expectedAmount: 985)
        let netflix = RecurringCommitment(name: "Netflix", expectedAmount: 13)
        let gym = RecurringCommitment(name: "Gym", expectedAmount: 30)
        let insurance = RecurringCommitment(name: "Versicherung", cadence: .yearly, expectedAmount: 50)
        let paused = RecurringCommitment(name: "Zeitung", expectedAmount: 9, status: .paused)
        let rows = [
            FixkostenOverviewRow(commitment: rent, isPaid: false, nextDate: Self.day(1)),
            FixkostenOverviewRow(commitment: netflix, isPaid: false, nextDate: Self.day(20)),
            FixkostenOverviewRow(commitment: gym, isPaid: true, nextDate: Self.day(28)),
            FixkostenOverviewRow(commitment: insurance, isPaid: false, nextDate: Self.day(1, month: 6)),
            FixkostenOverviewRow(commitment: paused, isPaid: false, nextDate: nil)
        ]
        let upcoming = [
            FixkostenModel.UpcomingEntry(commitment: rent, scheduledDate: Self.day(1)),
            FixkostenModel.UpcomingEntry(commitment: netflix, scheduledDate: Self.day(20))
        ]

        let groups = FixkostenPresentation.mobileGroups(rows: rows, upcoming: upcoming, now: Self.now, calendar: Self.calendar)

        #expect(groups.map(\.group) == [.thisWeek, .later, .done, .other, .paused])
        #expect(groups.first { $0.group == .done }?.items.first?.date == nil)
        #expect(groups.flatMap(\.items).count == rows.count)
    }

    @Test("Überfällige stehen vorne")
    func overdueFirst() {
        let rent = RecurringCommitment(name: "Miete", expectedAmount: 985)
        let rows = [FixkostenOverviewRow(commitment: rent, isPaid: false, nextDate: Self.day(1, month: 11))]
        let upcoming = [FixkostenModel.UpcomingEntry(commitment: rent, scheduledDate: Self.day(1, month: 11), isOverdue: true)]
        let groups = FixkostenPresentation.mobileGroups(rows: rows, upcoming: upcoming, now: Self.now, calendar: Self.calendar)
        #expect(groups.map(\.group) == [.overdue])
    }

    @Test("Plan bündelt Zahlungen desselben Tages und stellt Überfälliges voran")
    func planUpcomingSectionsGroupSameDayAndOverdue() {
        let overdueBill = RecurringCommitment(name: "Strom", expectedAmount: 80)
        let rent = RecurringCommitment(name: "Miete", expectedAmount: 985)
        let salary = RecurringCommitment(name: "Gehalt", direction: .income, expectedAmount: 2850)
        let streaming = RecurringCommitment(name: "Abo", expectedAmount: 15)

        let first = Self.day(1)
        let afternoon = Self.calendar.date(byAdding: .hour, value: 15, to: first)!
        let fifth = Self.day(5)
        let earlier = Self.day(10, month: 11)

        let rows = [
            FixkostenOverviewRow(commitment: overdueBill, isPaid: false, nextDate: earlier),
            FixkostenOverviewRow(commitment: rent, isPaid: false, nextDate: first),
            FixkostenOverviewRow(commitment: salary, isPaid: false, nextDate: afternoon),
            FixkostenOverviewRow(commitment: streaming, isPaid: false, nextDate: fifth)
        ]
        let upcoming = [
            FixkostenModel.UpcomingEntry(commitment: overdueBill, scheduledDate: earlier, isOverdue: true),
            FixkostenModel.UpcomingEntry(commitment: rent, scheduledDate: first),
            FixkostenModel.UpcomingEntry(commitment: salary, scheduledDate: afternoon),
            FixkostenModel.UpcomingEntry(commitment: streaming, scheduledDate: fifth)
        ]

        let sections = FixkostenPresentation.planUpcomingSections(
            rows: rows,
            upcoming: upcoming,
            limit: 6,
            now: Self.now,
            calendar: Self.calendar
        )

        #expect(sections.count == 3)
        #expect(sections[0].kind == .overdue)
        #expect(sections[0].items.map(\.row.name) == ["Strom"])
        #expect(sections[1].kind == .day(Self.calendar.startOfDay(for: first)))
        #expect(sections[1].items.map(\.row.name) == ["Miete", "Gehalt"])
        #expect(sections[2].kind == .day(Self.calendar.startOfDay(for: fifth)))
        #expect(sections[2].items.map(\.row.name) == ["Abo"])
    }
}
