import Foundation
import Testing

@testable import FinanceTracker

/// Eine Zahl für Plan, Kurzbefehl und Widget; Betrag nur über `AppPreferences`.
@MainActor
@Suite("SpendingPlanFeature")
struct SpendingPlanFeatureTests {
    private func dependencies(
        preferences: InMemoryAppPreferences = InMemoryAppPreferences(), base: CurrencyCode = .eur
    ) async throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: base, preferences: preferences)
        let account = Account(name: "Giro", type: .checking, currency: base, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.transactionRepository.upsert([Transaction(
            accountID: account.id, source: .manual, status: .booked, kind: .purchase,
            amount: Money(amount: -42, currency: base), bookedAt: Date(),
            rawDescription: "Markt", merchantDisplayName: "Markt"
        )])
        return dependencies
    }

    @Test("Einstellung: Betrag und Währung bleiben exakt erhalten und lassen sich entfernen")
    func preferenceRoundTrip() throws {
        let suite = "SpendingPlanFeatureTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = UserDefaultsAppPreferences(defaults: defaults)
        #expect(preferences.plannedSpending == nil)
        let amount = Money(amount: Decimal(string: "1500.55")!, currency: .usd)
        preferences.setPlannedSpending(amount)
        #expect(UserDefaultsAppPreferences(defaults: defaults).plannedSpending == amount)
        preferences.setPlannedSpending(nil)
        #expect(preferences.plannedSpending == nil)
        // Entfernt ist nicht dasselbe wie nie festgelegt (iCloud-Sync).
        #expect(preferences.plannedSpendingChange != nil)
        // Beschädigter Eintrag gilt als nicht gesetzt, nie als 0.
        defaults.set(["amount": "kaputt", "currency": "EUR"], forKey: UserDefaultsAppPreferences.plannedSpendingKey)
        #expect(preferences.plannedSpending == nil)
        #expect(preferences.plannedSpendingChange == nil)
    }

    @Test("Einstellungen folgen dem isolierten Bereich der Demo- und Testläufe")
    func isolatedSuite() throws {
        let suite = "SpendingPlanFeatureTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = try SwiftDataStore(inMemory: true)
        let isolated = AppDependencies.make(container: store.container, baseCurrency: .eur, userDefaultsSuiteName: suite)
        isolated.preferences.setPlannedSpending(Money(amount: 5, currency: .eur))
        #expect(defaults.dictionary(forKey: UserDefaultsAppPreferences.plannedSpendingKey) != nil)
        // Ohne eigenen Bereich berühren Unit-Tests keine echten Einstellungen.
        let plain = AppDependencies.make(container: store.container, baseCurrency: .eur)
        #expect(plain.preferences is InMemoryAppPreferences)
    }

    @Test("Ohne Betrag melden Kurzbefehl und Widget keinen freien Betrag")
    func withoutAmount() async throws {
        let dependencies = try await dependencies()
        let model = DashboardModel(dependencies: dependencies)
        await model.load()
        let plan = try #require(model.plan)
        #expect(plan.amount == nil)
        #expect(plan.spent == 42)
        #expect(SpendingPlanPresentation.headline(plan) == 42)
        #expect(try await MonthSummary.current(dependencies: dependencies).plan?.free == nil)
        let widget = try #require(await WidgetSnapshotPublisher.makeSnapshot(dependencies: dependencies, hidesAmounts: false))
        #expect(widget.availableUntilMonthEnd == nil)
    }

    @Test("Festgelegter Betrag: Plan, Kurzbefehl und Widget zeigen dieselbe Zahl")
    func sameNumberEverywhere() async throws {
        let dependencies = try await dependencies()
        let model = DashboardModel(dependencies: dependencies)
        await model.load()
        let revision = dependencies.changeTracker.revision
        #expect(model.saveOwnPlanAmount("1.500,50"))
        // Sofort sichtbar, und andere Ansichten erfahren davon.
        let expected = Decimal(string: "1458.50")!
        #expect(model.plan?.free == expected)
        #expect(dependencies.changeTracker.revision == revision + 1)
        await model.load()
        #expect(model.plan?.free == expected)

        let summary = try await MonthSummary.current(dependencies: dependencies)
        #expect(summary.plan?.free == expected)
        #expect(summary.availableText.contains(summary.formatted(expected)))
        let widget = try #require(await WidgetSnapshotPublisher.makeSnapshot(dependencies: dependencies, hidesAmounts: false))
        #expect(widget.availableUntilMonthEnd == expected)
        #expect(widget.availableUntilSalary == false)

        model.removeOwnPlanAmount()
        #expect(model.ownPlanAmount == nil)
        #expect(model.plan?.amount == nil)
    }

    @Test("Ungültige Eingabe ist ein Aktionsfehler und ändert den Betrag nicht", arguments: ["", "abc", "0", "-5"])
    func invalidInput(text: String) async throws {
        let dependencies = try await dependencies(
            preferences: InMemoryAppPreferences(plannedSpending: Money(amount: 100, currency: .eur))
        )
        let model = DashboardModel(dependencies: dependencies)
        await model.load()
        #expect(!model.saveOwnPlanAmount(text))
        #expect(model.actionError != nil)
        #expect(model.loadState == .loaded)
        #expect(model.ownPlanAmount == 100)
        #expect(model.plan?.amount == 100)
        model.dismissActionError()
        #expect(model.actionError == nil)
    }

    @Test("Andere Basiswährung: der gespeicherte Betrag gilt als nicht gesetzt")
    func currencyMismatch() async throws {
        let dependencies = try await dependencies(
            preferences: InMemoryAppPreferences(plannedSpending: Money(amount: 1500, currency: .eur)), base: .usd
        )
        let model = DashboardModel(dependencies: dependencies)
        await model.load()
        #expect(model.ownPlanAmount == nil)
        #expect(model.plan?.amount == nil)
    }

    @Test("Gehaltszeitraum ab dem Vormonat lädt dessen Buchungen mit")
    func loadsPreviousMonth() async throws {
        let calendar = Calendar.berlin
        func date(_ month: Int, _ day: Int) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 9)))
        }
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        func txn(_ amount: Decimal, _ name: String, _ kind: TransactionKind, _ date: Date) -> Transaction {
            Transaction(
                accountID: account.id, source: .manual, status: .booked, kind: kind,
                amount: Money(amount: amount, currency: .eur), bookedAt: date,
                rawDescription: name, merchantDisplayName: name
            )
        }
        try await dependencies.transactionRepository.upsert([
            txn(2850, "ACME", .income, try date(11, 28)),
            txn(-200, "Markt", .purchase, try date(11, 29)),
            txn(-100, "Markt", .purchase, try date(12, 3))
        ])
        try await dependencies.recurringCommitmentRepository.upsert([RecurringCommitment(
            name: "Gehalt", merchantKey: "ACME", direction: .income, expectedAmount: 2850, nextExpectedDate: try date(11, 28)
        )])
        let now = try date(12, 21)
        let model = DashboardModel(dependencies: dependencies, calendar: calendar, now: { now })
        await model.load()
        let plan = try #require(model.plan)
        #expect(plan.basis == .income)
        #expect(plan.spent == 300)
        #expect(plan.free == 2550)
    }

    private static func day(_ month: Int, _ day: Int) throws -> Date {
        try #require(Calendar.current.date(from: DateComponents(year: 2026, month: month, day: day, hour: 9)))
    }

    private func booking(_ amount: Decimal, _ name: String, on date: Date, kind: TransactionKind = .purchase) -> Transaction {
        Transaction(
            accountID: UUID(), source: .manual, status: .booked, kind: kind,
            amount: Money(amount: amount, currency: .eur), bookedAt: date,
            rawDescription: name, merchantDisplayName: name
        )
    }

    @Test("Widget: Ausgegeben und Frei gelten für denselben Zeitraum bis zum Gehalt")
    func widgetUsesOnePeriod() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(
            container: store.container, baseCurrency: .eur,
            preferences: InMemoryAppPreferences(plannedSpending: Money(amount: 1500, currency: .eur))
        )
        try await dependencies.transactionRepository.upsert([
            booking(2850, "ACME", on: try Self.day(11, 25), kind: .income),
            booking(-650, "Markt", on: try Self.day(11, 28)),
            booking(-50, "Markt", on: try Self.day(12, 1))
        ])
        try await dependencies.recurringCommitmentRepository.upsert([RecurringCommitment(
            name: "Gehalt", merchantKey: "ACME", direction: .income, expectedAmount: 2850, nextExpectedDate: try Self.day(11, 25)
        )])
        let now = try Self.day(12, 1)
        let widget = try #require(await WidgetSnapshotPublisher.makeSnapshot(dependencies: dependencies, hidesAmounts: false, now: now))
        #expect(widget.availableUntilSalary == true)
        #expect(widget.availableUntilMonthEnd == 800)
        #expect(widget.monthSpending == 700)
        // „Diesen Monat“ im Kurzbefehl bleibt der Kalendermonat der Übersicht.
        #expect(try await MonthSummary.current(dependencies: dependencies, now: now).spending == 50)
    }

    @Test("Vordatierte Ausgaben zählen in Widget und Kurzbefehl erst ab ihrem Tag, wie in der Übersicht")
    func futureSpendingIsLeftOut() async throws {
        let dependencies = try AppDependencies.inMemory()
        try await dependencies.transactionRepository.upsert([
            booking(-100, "Markt", on: try Self.day(12, 10)),
            booking(-50, "Möbelhaus", on: try Self.day(12, 28))
        ])
        for (today, expected) in [(try Self.day(12, 25), Decimal(100)), (try Self.day(12, 28), 150)] {
            let widget = try #require(await WidgetSnapshotPublisher.makeSnapshot(dependencies: dependencies, hidesAmounts: false, now: today))
            #expect(widget.monthSpending == expected)
            #expect(try await MonthSummary.current(dependencies: dependencies, now: today).spending == expected)
        }
    }

    @Test("Unvollständige Planungsdaten heißen nirgends „kein Betrag eingetragen“")
    func incompleteIsNotUnset() async throws {
        let complete = try await dependencies(
            preferences: InMemoryAppPreferences(plannedSpending: Money(amount: 1500, currency: .eur))
        )
        let broken = complete.replacing(commitments: FailableRecurringCommitmentRepository(
            base: complete.recurringCommitmentRepository, failing: [.allOccurrences]
        ))
        let summary = try await MonthSummary.current(dependencies: broken)
        #expect(summary.plan == nil)
        #expect(summary.spending == 42)
        #expect(summary.availableText == DashboardModel.incompletePlanningDataMessage)
        let widget = try #require(await WidgetSnapshotPublisher.makeSnapshot(dependencies: broken, hidesAmounts: false))
        #expect(widget.isPlanIncomplete == true)
        #expect(widget.availableUntilMonthEnd == nil)

        let unset = try await dependencies()
        let unsetText = try await MonthSummary.current(dependencies: unset).availableText
        #expect(unsetText != DashboardModel.incompletePlanningDataMessage)
        let unsetWidget = try #require(await WidgetSnapshotPublisher.makeSnapshot(dependencies: unset, hidesAmounts: false))
        #expect(unsetWidget.isPlanIncomplete == false)
    }

    @Test("Verborgene Beträge stehen in keinem Text zum Plan")
    func privacy() throws {
        let privacy = PrivacyPresentationState(forcedHidesAmounts: true)
        let now = Date()
        let plan = SpendingPlanInputs(
            transactions: [], commitments: [], explicitOccurrences: [], latestOccurrences: [:],
            baseCurrency: .eur, calendar: .current, now: now, currencyConverter: CurrencyConverter()
        ).plan(ownAmount: Money(amount: 4321, currency: .eur))
        let texts = [
            SpendingPlanPresentation.barLabel(plan, currency: .eur, privacy: privacy),
            SpendingPlanPresentation.spent(plan, currency: .eur, privacy: privacy),
            SpendingPlanPresentation.money(4321, currency: .eur, privacy: privacy)
        ]
        #expect(texts.allSatisfy { !$0.contains("321") && !$0.contains("€") })
        #expect(SpendingPlanPresentation.perDay(plan, currency: .eur, privacy: privacy) == nil)
    }

    @Test("Widget liest Stände älterer App-Versionen ohne die neuen Felder")
    func oldWidgetSnapshot() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SpendingPlan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = WidgetSnapshotStore(directory: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"formatVersion":1,"updatedAt":"2026-12-01T10:00:00Z","currency":"EUR","monthSpending":10,"availableUntilMonthEnd":20,"budgets":[],"hidesAmounts":false}"#.utf8)
            .write(to: store.fileURL)
        let snapshot = try #require(store.read())
        #expect(snapshot.availableUntilMonthEnd == 20)
        #expect(snapshot.availableUntilSalary == nil)
        #expect(snapshot.isPlanIncomplete == nil)
    }
}
