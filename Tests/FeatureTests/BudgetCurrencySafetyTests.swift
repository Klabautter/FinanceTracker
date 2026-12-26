import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

/// Budgets rechnen in der Basiswährung; Fremdwährungen werden separat
/// gemeldet, nie still gemischt.
@MainActor
@Suite("BudgetCurrencySafety")
struct BudgetCurrencySafetyTests {

    @Test("Übersichtssummen: EUR-Budget zählt, USD-Budget bleibt separat")
    func mixedOverviewSums() async throws {
        let dependencies = try AppDependencies.inMemory()
        let now = Date()
        // Captured before the budgets are created below. Existing spending in
        // the active period must still count toward a newly configured budget.
        let thisMonth = now

        let eurCategory = UUID()
        let usdCategory = UUID()

        try await dependencies.budgetRepository.upsert([
            Budget(name: "EUR-Budget", amount: 300, currency: .eur, categoryIDs: [eurCategory]),
            Budget(name: "USD-Budget", amount: 100, currency: .usd, categoryIDs: [usdCategory])
        ])

        try await dependencies.accountRepository.upsert([
            Account(name: "Giro", type: .checking, currency: .eur, source: .demo),
            Account(name: "Wallet", type: .checking, currency: .usd, source: .blockchain)
        ])
        let eurAccount = try #require(await dependencies.accountRepository.accounts().first(where: { $0.currency == .eur }))
        let usdAccount = try #require(await dependencies.accountRepository.accounts().first(where: { $0.currency == .usd }))

        try await dependencies.transactionRepository.upsert([
            Transaction(
                id: UUID(), accountID: eurAccount.id, source: .demo, externalID: "eur-1",
                status: .booked, kind: .purchase,
                amount: Money(amount: -120, currency: .eur),
                bookedAt: thisMonth, rawDescription: "Einkauf", rawMerchantName: "Einkauf",
                merchantDisplayName: "Einkauf", categoryID: eurCategory
            ),
            Transaction(
                id: UUID(), accountID: usdAccount.id, source: .openBanking, externalID: "usd-1",
                status: .booked, kind: .purchase,
                amount: Money(amount: -50, currency: .usd),
                bookedAt: thisMonth, rawDescription: "US Shopping", rawMerchantName: "US Shopping",
                merchantDisplayName: "US Shopping", categoryID: usdCategory
            )
        ])

        let model = BudgetsModel(dependencies: dependencies)
        await model.load()

        #expect(model.progresses.count == 2)

        // Summen nur über EUR: 300 Limit, 120 spent: USD nicht gemischt.
        #expect(model.totalLimit == 300)
        #expect(model.totalSpent == 120)
        #expect(model.foreignBudgetCurrencies == [.usd])
    }

    @Test("Gesamtlimit im Kopf enthält den Übertrag wie die einzelnen Budgets")
    func headerTotalIncludesRolloverCarry() async throws {
        let dependencies = try AppDependencies.inMemory()
        let calendar = Calendar.current
        let twoMonthsAgo = try #require(calendar.date(byAdding: .month, value: -2, to: Date()))
        // Ansparendes Budget, seit zwei Monaten ohne Ausgaben: Rest wandert weiter.
        try await dependencies.budgetRepository.upsert([
            Budget(name: "Urlaub", amount: 100, currency: .eur, categoryIDs: [UUID()],
                   rolloverPolicy: .accumulate, createdAt: twoMonthsAgo),
            Budget(name: "Essen", amount: 300, currency: .eur, categoryIDs: [UUID()])
        ])

        let model = BudgetsModel(dependencies: dependencies)
        await model.load()

        let saving = try #require(model.progresses.first { $0.budget.name == "Urlaub" })
        #expect(saving.carriedOver > 0)
        #expect(model.totalCarriedOver == saving.carriedOver)
        // Dieselbe Basis wie Zeilen, Status und Prognose: Limit plus Übertrag.
        #expect(model.totalLimit == 400 + saving.carriedOver)
        #expect(model.totalLimit == model.progresses.reduce(Decimal(0)) { $0 + $1.effectiveLimit })
    }
}

@Suite("BudgetFormPeriodSelection")
struct BudgetFormPeriodSelectionTests {
    @Test("Gehaltszyklus mit nicht mehr verfügbarem Einkommen ist ungültig")
    func salaryCycleRejectsUnavailableIncome() {
        #expect(BudgetPeriodFormSelection.policy(
            useSalaryCycle: true,
            salaryIncomeID: UUID(),
            availableIncomeIDs: []
        ) == nil)
    }

    @Test("Gehaltszyklus behält das ausgewählte Einkommen")
    func salaryCycleUsesSelectedIncome() {
        let incomeID = UUID()
        let policy = BudgetPeriodFormSelection.policy(
            useSalaryCycle: true,
            salaryIncomeID: incomeID,
            availableIncomeIDs: [incomeID]
        )

        #expect(policy == .salaryCycle(recurringIncomeID: incomeID))
    }

    @Test("Budgetzeilen unterscheiden im Plan, gefährdet und überschritten")
    func overviewStatuses() {
        let calendar = Calendar(identifier: .gregorian)
        let start = calendar.date(from: DateComponents(year: 2026, month: 8, day: 1))!
        let end = calendar.date(from: DateComponents(year: 2026, month: 9, day: 1))!
        let now = calendar.date(from: DateComponents(year: 2026, month: 8, day: 16))!
        let period = DateInterval(start: start, end: end)

        let onTrack = BudgetOverviewRow(
            BudgetProgress(
                budget: Budget(name: "Im Plan", amount: 100, currency: .eur),
                spent: 20,
                currency: .eur,
                period: period
            ),
            now: now,
            calendar: calendar
        )
        let atRisk = BudgetOverviewRow(
            BudgetProgress(
                budget: Budget(name: "Gefährdet", amount: 100, currency: .eur),
                spent: 60,
                currency: .eur,
                period: period
            ),
            now: now,
            calendar: calendar
        )
        let over = BudgetOverviewRow(
            BudgetProgress(
                budget: Budget(name: "Überschritten", amount: 100, currency: .eur),
                spent: 125,
                currency: .eur,
                period: period
            ),
            now: now,
            calendar: calendar
        )

        #expect(onTrack.status == .onTrack)
        #expect(atRisk.status == .atRisk)
        #expect(over.status == .over)
        #expect(over.signedRemaining == -25)
    }

    @Test("Tempo-Markierung zeigt den vergangenen Anteil des Zeitraums")
    func paceMarker() {
        let calendar = Calendar(identifier: .gregorian)
        let start = calendar.date(from: DateComponents(year: 2026, month: 8, day: 1))!
        let end = calendar.date(from: DateComponents(year: 2026, month: 9, day: 1))!
        let progress = BudgetProgress(
            budget: Budget(name: "Essen", amount: 100, currency: .eur),
            spent: 20,
            currency: .eur,
            period: DateInterval(start: start, end: end)
        )
        let mid = calendar.date(from: DateComponents(year: 2026, month: 8, day: 16, hour: 12))!
        let fraction = BudgetOverviewPresentation.expectedFraction(in: progress.period, now: mid, calendar: calendar)
        #expect(fraction != nil)
        #expect(abs((fraction ?? 0) - 16.0 / 31.0) < 0.001)

        let after = calendar.date(from: DateComponents(year: 2026, month: 9, day: 2))!
        #expect(BudgetOverviewPresentation.expectedFraction(in: progress.period, now: after, calendar: calendar) == nil)
    }

    @Test("Budgetfilter kombiniert Status und Namenssuche")
    func overviewFiltering() {
        let inPlan = BudgetOverviewRow(BudgetProgress(
            budget: Budget(name: "Lebensmittel", amount: 100, currency: .eur),
            spent: 0,
            currency: .eur,
            period: DateInterval(start: .distantPast, end: .distantFuture)
        ))
        let over = BudgetOverviewRow(BudgetProgress(
            budget: Budget(name: "Mobilität", amount: 100, currency: .eur),
            spent: 120,
            currency: .eur,
            period: DateInterval(start: .distantPast, end: .distantFuture)
        ))

        #expect(BudgetOverviewPresentation.filtered(
            [inPlan, over],
            filter: .over,
            searchText: "mobil"
        ).map(\.name) == ["Mobilität"])
        #expect(BudgetOverviewPresentation.filtered(
            [inPlan, over],
            filter: .onTrack,
            searchText: ""
        ).map(\.name) == ["Lebensmittel"])
    }
}

@Suite("Budget pro Tag")
struct BudgetPerDayTests {
    @Test("Mehr Gutschriften als Käufe erhöhen den Rest, ohne negativen Verbrauch anzuzeigen")
    func netCredits() {
        let progress = Self.progress(spent: -12, limit: 150)
        #expect(progress.remaining == 162)
        #expect(progress.fraction == 0)
        let text = BudgetOverviewPresentation.usageLabel(spent: progress.spent, limit: progress.effectiveLimit) {
            $0.description
        }
        #expect(text == BudgetOverviewPresentation.creditLabel("12"))
        let hidden = BudgetOverviewPresentation.usageLabel(spent: -12, limit: 150) { _ in "•••" }
        #expect(!hidden.contains("12"))
        #expect(!hidden.contains("150"))
        let zero = BudgetOverviewPresentation.usageLabel(spent: 0, limit: 150) { $0.description }
        #expect(zero.contains("150"))
        #expect(zero != BudgetOverviewPresentation.creditLabel("0"))
    }

    private static let calendar = Calendar(identifier: .gregorian)
    private static func progress(spent: Decimal, limit: Decimal = 300) -> BudgetProgress {
        let start = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1))!
        let end = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1))!
        return BudgetProgress(
            budget: Budget(name: "Essen", amount: limit, currency: .eur),
            spent: spent,
            currency: .eur,
            period: DateInterval(start: start, end: end)
        )
    }

    @Test("Verbleibende Tage zählen heute mit; außerhalb des Zeitraums keine")
    func daysLeft() {
        let now = Self.calendar.date(from: DateComponents(year: 2026, month: 11, day: 21, hour: 10))!
        // 21.–30. November = 10 Tage.
        #expect(BudgetOverviewPresentation.daysLeft(in: Self.progress(spent: 200).period, now: now, calendar: Self.calendar) == 10)
        let later = Self.calendar.date(from: DateComponents(year: 2026, month: 12, day: 3))!
        #expect(BudgetOverviewPresentation.daysLeft(in: Self.progress(spent: 10).period, now: later, calendar: Self.calendar) == nil)
    }
}

@MainActor
@Suite("Budgets im Vergleich")
struct BudgetComparisonTests {
    private let calendar = Calendar.berlin

    private func date(_ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!
    }

    private func booking(_ amount: Decimal, _ day: Date, account: Account, category: UUID? = nil) -> Transaction {
        Transaction(
            accountID: account.id, source: .manual, status: .booked, kind: amount > 0 ? .income : .purchase,
            amount: Money(amount: amount, currency: .eur), bookedAt: day,
            rawDescription: amount > 0 ? "ACME" : "Einkauf", categoryID: category
        )
    }

    @Test("Das am stärksten überzogene Budget steht vorn, auch wenn vier am Limit sind")
    func attentionUsesRealRatio() async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        for (name, spent) in [("Auto", 100), ("Essen", 105), ("Freizeit", 110), ("Reisen", 300)] as [(String, Decimal)] {
            let category = UUID()
            try await dependencies.budgetRepository.upsert([Budget(name: name, amount: 100, categoryIDs: [category])])
            try await dependencies.transactionRepository.upsert([
                booking(-spent, date(11, 5), account: account, category: category)
            ])
        }
        let now = date(11, 20)
        let model = DashboardModel(dependencies: dependencies, calendar: calendar, now: { now })
        await model.load()
        #expect(model.attentionBudgets.map(\.budget.name) == ["Reisen", "Freizeit", "Essen"])
    }

    @Test("Ausgaben bei einem Limit von 0 stehen vor jedem anderen Budget")
    func zeroLimitRanksFirst() {
        func progress(_ spent: Decimal, of limit: Decimal) -> BudgetProgress {
            BudgetProgress(
                budget: Budget(name: "Test", amount: limit), spent: spent, currency: .eur,
                period: DateInterval(start: date(11, 1), end: date(12, 1))
            )
        }
        #expect(progress(1, of: 0).usage > progress(900, of: 100).usage)
        #expect(progress(1, of: 0).fraction == 1)
        #expect(progress(0, of: 0).usage == 0)
    }

    @Test("Resttage gelten für die Summe nur, wenn alle Budgets denselben Zeitraum haben")
    func sharedPeriodOnlyWhenEqual() async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        let salary = RecurringCommitment(
            name: "Gehalt", merchantKey: "ACME", direction: .income, expectedAmount: 2000
        )
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.recurringCommitmentRepository.upsert([salary])
        try await dependencies.transactionRepository.upsert([booking(2000, date(11, 15), account: account)])
        try await dependencies.budgetRepository.upsert([
            Budget(name: "Auto", amount: 100, categoryIDs: [UUID()]),
            Budget(name: "Haus", amount: 100, categoryIDs: [UUID()])
        ])
        let now = date(11, 27)
        let model = BudgetsModel(dependencies: dependencies, calendar: calendar, now: { now })
        await model.load()
        let month = try #require(model.sharedPeriod)
        #expect(BudgetOverviewPresentation.daysLeft(in: month, now: now, calendar: calendar) == 4)

        try await dependencies.budgetRepository.upsert([
            Budget(name: "Essen", amount: 400, periodPolicy: .salaryCycle(recurringIncomeID: salary.id), categoryIDs: [UUID()])
        ])
        await model.load()
        #expect(model.progresses.count == 3)
        #expect(model.salaryCycleFallbackBudgetIDs.isEmpty)
        #expect(model.sharedPeriod == nil)
    }
}
