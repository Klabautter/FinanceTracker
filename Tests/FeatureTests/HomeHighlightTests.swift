import Foundation
import Testing

@testable import FinanceTracker

/// Hinweise der iPhone-Übersicht: Ein überschrittenes Budget meldet sich,
/// lässt sich ausblenden, bleibt nach einem Neustart ausgeblendet und ändert
/// dabei nichts an den Budgetdaten. Dazu der Seitenzustand des Plan-Tabs,
/// der aus mehreren Models lädt.
@MainActor
@Suite("Hinweise der Übersicht")
struct HomeHighlightTests {
    private static func calendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    /// Ein Budget über 100 €, in dessen Kategorie diesen Monat 150 € (oder `spent`) anfielen.
    private static func seedOverBudget(_ dependencies: AppDependencies, now: Date, spent: Decimal = 150) async throws {
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let category = Category(name: "Lebensmittel", systemIconName: "cart", colorToken: .green)
        try await dependencies.categoryRepository.upsert([category])
        try await dependencies.budgetRepository.upsert([
            Budget(name: "Lebensmittel", amount: 100, categoryIDs: [category.id])
        ])
        try await dependencies.transactionRepository.upsert([
            Transaction(
                accountID: account.id, source: .manual, externalID: "einkauf",
                status: .booked, kind: .purchase,
                amount: Money(amount: -spent, currency: .eur),
                bookedAt: now.addingTimeInterval(-3 * 86_400),
                rawDescription: "Supermarkt",
                categoryID: category.id
            )
        ])
    }

    private static func isolatedSuite() -> String {
        "HomeHighlightTests-\(UUID().uuidString)"
    }

    @Test("Ein ausgeblendeter Budget-Hinweis bleibt weg, das Budget bleibt überschritten")
    func dismissedBudgetHighlightStaysHidden() async throws {
        let suite = Self.isolatedSuite()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur, userDefaultsSuiteName: suite)
        let calendar = Self.calendar()
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 8, day: 15, hour: 12)))
        try await Self.seedOverBudget(dependencies, now: now)

        let model = DashboardModel(dependencies: dependencies, calendar: calendar, now: { now })
        await model.load()
        let highlight = try #require(model.homeHighlights.first)
        guard case .budget(let row) = highlight else {
            Issue.record("Erwartet war ein Budget-Hinweis, gefunden: \(highlight.id)")
            return
        }
        #expect(row.status == .over)

        model.dismissHighlight(highlight)
        #expect(model.homeHighlights.isEmpty)
        // Nur die Anzeige: Das Budget selbst bleibt überschritten.
        #expect(model.budgetProgresses.first?.isOverBudget == true)

        // Ein neues Model (App-Neustart) liest die Entscheidung wieder ein.
        let relaunched = DashboardModel(dependencies: dependencies, calendar: calendar, now: { now })
        await relaunched.load()
        #expect(relaunched.homeHighlights.isEmpty)
    }

    @Test("Ein nur hochgerechnet überzogenes Budget ist kein Hinweis der Übersicht")
    func projectedOverrunIsNotAHighlight() async throws {
        let suite = Self.isolatedSuite()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur, userDefaultsSuiteName: suite)
        let calendar = Self.calendar()
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 8, day: 15, hour: 12)))
        try await Self.seedOverBudget(dependencies, now: now, spent: 90)

        let model = DashboardModel(dependencies: dependencies, calendar: calendar, now: { now })
        await model.load()
        let progress = try #require(model.budgetProgresses.first)
        #expect(BudgetOverviewRow(progress, now: now, calendar: calendar).status == .atRisk)
        #expect(model.homeHighlights.isEmpty)
        #expect(model.insights.isEmpty)
    }

    @Test("Im nächsten Budgetzeitraum meldet sich dasselbe Budget wieder")
    func budgetHighlightIdentityIncludesPeriod() throws {
        let calendar = Self.calendar()
        let budget = Budget(name: "Lebensmittel", amount: 100, categoryIDs: [])
        let augustDay = try #require(calendar.date(from: DateComponents(year: 2026, month: 8, day: 15)))
        let septemberDay = try #require(calendar.date(from: DateComponents(year: 2026, month: 9, day: 15)))
        let august = try #require(calendar.dateInterval(of: .month, for: augustDay))
        let september = try #require(calendar.dateInterval(of: .month, for: septemberDay))
        func highlight(in period: DateInterval) -> HomeHighlight {
            .budget(BudgetOverviewRow(
                BudgetProgress(budget: budget, spent: 150, currency: .eur, period: period),
                now: period.start.addingTimeInterval(86_400),
                calendar: calendar
            ))
        }
        #expect(highlight(in: august).id == highlight(in: august).id)
        #expect(highlight(in: august).id != highlight(in: september).id)
    }

    @Test("Seite aus mehreren Models: Fehler vor Laden vor geladen")
    func combinedLoadStateRanksFailureFirst() {
        #expect(LoadState.combined([.loaded, .loaded]) == .loaded)
        #expect(LoadState.combined([.loaded, .loading]) == .loading)
        #expect(LoadState.combined([.idle, .loaded]) == .loading)
        #expect(LoadState.combined([.loading, .failed("Budgets"), .loaded]) == .failed("Budgets"))
        #expect(LoadState.combined([]) == .loaded)
        // Mit Inhalt aus einem anderen Abschnitt bleibt die Seite stehen;
        // der Fehler erscheint dann am Abschnitt.
        #expect(ScreenState(load: LoadState.combined([.failed("Budgets"), .loaded]), hasContent: true) == .content)
        #expect(ScreenState(load: LoadState.combined([.failed("Budgets"), .loaded]), hasContent: false) == .failed("Budgets"))
    }
}
