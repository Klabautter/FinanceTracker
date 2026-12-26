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
}

extension FixkostenOverviewRow {
    /// Zeile mit einem Termin, der bezahlt oder noch offen ist.
    init(commitment: RecurringCommitment, isPaid: Bool, nextDate: Date?) {
        let date = nextDate ?? Date(timeIntervalSince1970: 0)
        self.init(commitment: commitment, resolution: RecurringOccurrenceResolution(scheduled: [
            ScheduledRecurringOccurrence(
                id: RecurringOccurrenceKey(commitmentID: commitment.id, scheduledDate: date),
                commitmentID: commitment.id, scheduledDate: date,
                expectedAmount: commitment.expectedAmount, currency: commitment.currency,
                matchedTransactionID: isPaid ? UUID() : nil, matchOrigin: isPaid ? .heuristicMatch : .open
            )
        ]), nextDate: nextDate)
    }
}
