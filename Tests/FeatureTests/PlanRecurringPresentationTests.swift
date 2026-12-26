import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("Plan: Wiederkehrend")
struct PlanRecurringPresentationTests {
    private static let calendar = Calendar.current

    private static func day(_ day: Int, month: Int = 12, year: Int = 2026) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    private static func dayStart(_ day: Int, month: Int = 12, year: Int = 2026) -> Date {
        calendar.startOfDay(for: self.day(day, month: month, year: year))
    }

    private func plan(
        _ name: String,
        amount: Decimal,
        due: Date?,
        direction: RecurringCommitment.Direction = .expense,
        cadence: RecurringCommitment.Cadence = .monthly,
        policy: RecurringCommitment.AmountPolicy = .fixed,
        currency: CurrencyCode = .eur,
        status: RecurringCommitment.Status = .active
    ) -> RecurringCommitment {
        RecurringCommitment(
            name: name,
            merchantKey: CategoryRuleEngine.normalizedKey(name),
            direction: direction,
            cadence: cadence,
            amountPolicy: policy,
            expectedAmount: amount,
            currency: currency,
            nextExpectedDate: due,
            status: status
        )
    }

    private func booking(
        _ merchant: String,
        amount: Decimal,
        on date: Date,
        kind: TransactionKind = .purchase,
        currency: CurrencyCode = .eur
    ) -> Transaction {
        Transaction(
            accountID: UUID(),
            source: .demo,
            externalID: UUID().uuidString,
            kind: kind,
            amount: Money(amount: amount, currency: currency),
            bookedAt: date,
            rawDescription: merchant,
            rawMerchantName: merchant,
            merchantDisplayName: merchant
        )
    }

    private func loadedModel(
        _ dependencies: AppDependencies,
        plans: [RecurringCommitment],
        bookings: [Transaction] = [],
        now: Date
    ) async throws -> FixkostenModel {
        try await dependencies.recurringCommitmentRepository.upsert(plans)
        try await dependencies.transactionRepository.upsert(bookings)
        let model = FixkostenModel(dependencies: dependencies, currentDate: { now })
        await model.load()
        #expect(model.loadState == .loaded)
        return model
    }

    private func present(_ model: FixkostenModel, limit: Int = 6, now: Date) -> PlanRecurringPresentation {
        PlanRecurringPresentation(model: model, limit: limit, now: now, calendar: Self.calendar)
    }

    @Test("Offener Termin blendet den Folgemonat aus, nach der Buchung erscheint er")
    func openToSettled() async throws {
        let now = Self.day(21)
        let dependencies = try AppDependencies.inMemory()
        let model = try await loadedModel(
            dependencies,
            plans: [
                plan("Miete", amount: 985, due: Self.day(28)),
                plan("Fitness", amount: 30, due: Self.day(2))
            ],
            bookings: [booking("Fitness", amount: -30, on: Self.day(2))],
            now: now
        )

        let before = present(model, now: now)
        #expect(before.upcoming.map(\.kind) == [.day(Self.dayStart(28))])
        #expect(before.upcoming.flatMap(\.items).map(\.row.name) == ["Miete"])
        #expect(before.paidCount == 1)
        #expect(before.dueCount == 2)

        // Fällig am 28., gebucht schon am 18.
        let rent = booking("Miete", amount: -985, on: Self.day(18))
        try await dependencies.transactionRepository.upsert([rent])
        await model.load()

        let after = present(model, now: now)
        #expect(after.paidCount == 2)
        #expect(after.dueCount == 2)
        #expect(after.settledDays.map(\.date) == [Self.dayStart(18), Self.dayStart(2)])
        #expect(after.settledDays.first?.items.map(\.transaction.id) == [rent.id])
        // Weder der 28. noch die bezahlte Miete taucht in diesem Monat erneut auf.
        #expect(after.upcoming.map(\.kind) == [
            .day(Self.dayStart(2, month: 1, year: 2027)),
            .day(Self.dayStart(18, month: 1, year: 2027))
        ])
    }

    @Test("Alles bezahlt nur, wenn auch Fremdwährungen und Eingänge erledigt sind")
    func monthStatusCoversEverythingDue() async throws {
        let now = Self.day(21)
        let rent = plan("Miete", amount: 985, due: Self.day(2))
        let software = plan("Software", amount: 20, due: Self.day(5), currency: .usd)
        let salary = plan("Gehalt", amount: 2850, due: Self.day(20), direction: .income)
        let paidRent = booking("Miete", amount: -985, on: Self.day(2))
        let paidSoftware = booking("Software", amount: -20, on: Self.day(5), currency: .usd)
        let paidSalary = booking("Gehalt", amount: 2850, on: Self.day(20), kind: .income)

        func status(_ plans: [RecurringCommitment], _ bookings: [Transaction]) async throws -> FixkostenModel.MonthStatus {
            try await loadedModel(try AppDependencies.inMemory(), plans: plans, bookings: bookings, now: now).monthStatus
        }
        #expect(try await status([software], []) == .openForeign([.usd]))
        #expect(try await status([rent, software], []) == .open(985, excluding: [.usd]))
        #expect(try await status([rent, salary], [paidRent]) == .openIncome)
        #expect(try await status([rent, software, salary], [paidRent, paidSoftware, paidSalary]) == .settled)
        #expect(try await status([plan("Steuer", amount: 90, due: Self.day(5, month: 1, year: 2027))], []) == .nothingDue)
    }

    @Test("Erledigt zeigt den echten Umsatz am Buchungstag, auch Gehalt und Fremdwährung")
    func settledUsesActualTransactions() async throws {
        let now = Self.day(21)
        let model = try await loadedModel(
            try AppDependencies.inMemory(),
            plans: [
                plan("Gehalt", amount: 2850, due: Self.day(1), direction: .income, policy: .fluctuating),
                plan("Software", amount: 20, due: Self.day(1), policy: .fluctuating, currency: .usd),
                plan("Pausiert", amount: 9, due: Self.day(5), status: .paused)
            ],
            bookings: [
                booking("Gehalt", amount: 2912, on: Self.day(3), kind: .income),
                booking("Software", amount: -24, on: Self.day(3), currency: .usd),
                booking("Pausiert", amount: -9, on: Self.day(5))
            ],
            now: now
        )

        let result = present(model, now: now)

        #expect(result.settledDays.map(\.date) == [Self.dayStart(3)])
        let items = try #require(result.settledDays.first?.items)
        #expect(items.map(\.commitment.name) == ["Gehalt", "Software"])
        #expect(items.map(\.transaction.amount) == [
            Money(amount: 2912, currency: .eur),
            Money(amount: -24, currency: .usd)
        ])
        #expect(result.paidCount == 2)
        #expect(result.dueCount == 2)
    }

    @Test("Jeder offene Termin eines wöchentlichen Plans zählt und steht an seinem Tag")
    func severalDueDates() async throws {
        let now = Self.day(21)
        let model = try await loadedModel(
            try AppDependencies.inMemory(),
            plans: [plan("Putzhilfe", amount: 40, due: Self.day(14), cadence: .weekly)],
            now: now
        )

        let result = present(model, now: now)

        #expect(result.upcoming.map(\.kind) == [
            .overdue, .day(Self.dayStart(21)), .day(Self.dayStart(28))
        ])
        #expect(result.upcoming.first?.items.first?.date == Self.day(14))
        #expect(result.paidCount == 0)
        #expect(result.dueCount == 3)
        #expect(result.settledDays.isEmpty)
        #expect(present(model, limit: 2, now: now).upcoming.map(\.kind) == [.overdue, .day(Self.dayStart(21))])
    }

    @Test("Mehrere überfällige Termine eines Plans: eine Zeile, alle gezählt")
    func severalOverdueDates() async throws {
        let now = Self.day(23)
        let model = try await loadedModel(
            try AppDependencies.inMemory(),
            plans: [plan("Putzhilfe", amount: 40, due: Self.day(14), cadence: .weekly)],
            now: now
        )

        let result = present(model, now: now)

        #expect(result.upcoming.map(\.kind) == [.overdue, .day(Self.dayStart(28))])
        #expect(result.upcoming.first?.items.map(\.date) == [Self.day(14)])
        #expect(result.dueCount == 3)
    }

    @Test("Ist im Monat nichts geplant, erscheinen die nächsten Termine")
    func nothingPlannedThisMonth() async throws {
        let now = Self.day(21)
        let model = try await loadedModel(
            try AppDependencies.inMemory(),
            plans: [
                plan("Versicherung", amount: 120, due: Self.day(5, month: 1, year: 2027), cadence: .yearly),
                plan("Beitrag", amount: 60, due: Self.day(5, month: 1, year: 2027), cadence: .quarterly)
            ],
            now: now
        )

        let result = present(model, now: now)

        #expect(result.upcoming.map(\.kind) == [.day(Self.dayStart(5, month: 1, year: 2027))])
        #expect(result.upcoming.first?.items.map(\.row.name) == ["Beitrag", "Versicherung"])
        #expect(result.paidCount == 0)
        #expect(result.dueCount == 0)
    }

    @Test("Überfälliges aus dem Vormonat verhindert, dass alles als erledigt gilt")
    func overdueFromPreviousMonth() async throws {
        let now = Self.day(3)
        let model = try await loadedModel(
            try AppDependencies.inMemory(),
            plans: [
                plan("Strom", amount: 80, due: Self.day(28, month: 11), cadence: .quarterly),
                plan("Fitness", amount: 30, due: Self.day(1))
            ],
            bookings: [booking("Fitness", amount: -30, on: Self.day(1))],
            now: now
        )

        let result = present(model, now: now)

        #expect(result.upcoming.map(\.kind) == [.overdue, .day(Self.dayStart(1, month: 1, year: 2027))])
        #expect(result.paidCount == 1)
        #expect(result.dueCount == 2)
    }

    @Test("Plan ohne Termin und ohne Zahlung steht nicht als offen da")
    func undatedPlanIsNotListed() async throws {
        let now = Self.day(21)
        let model = try await loadedModel(
            try AppDependencies.inMemory(),
            plans: [plan("Verein", amount: 77, due: nil)],
            now: now
        )

        let result = present(model, now: now)

        #expect(result.upcoming.isEmpty)
        #expect(result.dueCount == 0)
        #expect(model.openTotal == 0)
        #expect(model.monthlyTotal == 77)
    }
}
