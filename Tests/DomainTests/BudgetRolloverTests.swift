import Foundation
import Testing

@testable import FinanceTracker

@Suite("BudgetRolloverCalculator")
struct BudgetRolloverCalculatorTests {

    private let calculator = BudgetRolloverCalculator()

    private let calendar = Calendar.berlin

    private var previousInterval: DateInterval {
        let start = calendar.date(from: DateComponents(year: 2026, month: 2, day: 1))!
        let end = calendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!
        return DateInterval(start: start, end: end)
    }

    private func budget(policy: BudgetRolloverPolicy) -> Budget {
        Budget(name: "Test", amount: 100, rolloverPolicy: policy)
    }

    private func historyEntry(budgetID: UUID, periodStart: Date, amount: Decimal) -> BudgetAmountHistory {
        BudgetAmountHistory(budgetID: budgetID, periodStart: periodStart, amount: amount)
    }

    @Test("Overbudget-Policy: Carry wird auf 0 geklemmt (keine Schuldübertrag)")
    func overbudgetFloorsAtZero() {
        let budget = budget(policy: .accumulate)
        let carry = calculator.carriedOver(
            budget: budget,
            previousInterval: previousInterval,
            previousSpent: 150,
            amountHistory: []
        )
        #expect(carry == 0)
    }

    @Test("Reset-Policy: kein Rollover")
    func resetCarriesNothing() {
        let budget = budget(policy: .reset)
        let carry = calculator.carriedOver(
            budget: budget,
            previousInterval: previousInterval,
            previousSpent: 0,
            amountHistory: []
        )
        #expect(carry == 0)
    }

    @Test("History: Eintrag erst NACH dem Vorperioden-Start gilt nicht")
    func historyIgnoresFutureEntries() {
        let budget = budget(policy: .accumulate)
        // Eintrag ab März (aktuelle Periode), gilt nicht für Februar.
        let marchStart = calendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!
        let history = [
            historyEntry(budgetID: budget.id, periodStart: marchStart, amount: 500)
        ]

        let carry = calculator.carriedOver(
            budget: budget,
            previousInterval: previousInterval,
            previousSpent: 40,
            amountHistory: history
        )
        // Fällt auf budget.amount (100) zurück: 100 − 40 = 60.
        #expect(carry == 60)
    }
}

@MainActor
@Suite("BudgetRolloverIntegration")
struct BudgetRolloverIntegrationTests {

    @Test("Mehrmonatiger Carry verwendet Periodenlimits und stimmt mit dem Dashboard überein")
    func modelAppliesMultiMonthCarryConsistently() async throws {
        let dependencies = try AppDependencies.inMemory()
        let calendar = Calendar.gmt
        let januaryStart = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: 1)))
        let februaryStart = try #require(calendar.date(from: DateComponents(year: 2026, month: 2, day: 1)))
        let marchStart = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 1)))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 20, hour: 12)))

        let categoryID = UUID()
        let budgetID = UUID()
        try await dependencies.budgetRepository.upsert([
            Budget(
                id: budgetID,
                name: "Rücklage",
                amount: 100,
                categoryIDs: [categoryID],
                rolloverPolicy: .accumulate,
                createdAt: januaryStart
            )
        ])
        try await dependencies.budgetRepository.upsertAmountHistory(BudgetAmountHistory(
            budgetID: budgetID,
            periodStart: januaryStart,
            amount: 120
        ))
        try await dependencies.budgetRepository.upsertAmountHistory(BudgetAmountHistory(
            budgetID: budgetID,
            periodStart: februaryStart,
            amount: 90
        ))
        try await dependencies.budgetRepository.upsertAmountHistory(BudgetAmountHistory(
            budgetID: budgetID,
            periodStart: marchStart,
            amount: 100
        ))

        try await dependencies.accountRepository.upsert([
            Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        ])
        let account = try #require(await dependencies.accountRepository.accounts().first)

        func expense(_ amount: Decimal, date: Date) -> Transaction {
            Transaction(
                id: UUID(),
                accountID: account.id,
                source: .demo,
                externalID: UUID().uuidString,
                status: .booked,
                kind: .purchase,
                amount: Money(amount: -amount, currency: .eur),
                bookedAt: date,
                rawDescription: "Einkauf",
                rawMerchantName: "Einkauf",
                merchantDisplayName: "Einkauf",
                categoryID: categoryID
            )
        }

        try await dependencies.transactionRepository.upsert([
            expense(30, date: calendar.date(from: DateComponents(year: 2026, month: 1, day: 15))!),
            expense(40, date: calendar.date(from: DateComponents(year: 2026, month: 2, day: 15))!),
            expense(25, date: calendar.date(from: DateComponents(year: 2026, month: 3, day: 15))!)
        ])

        let model = BudgetsModel(dependencies: dependencies, calendar: calendar, now: { now })
        await model.load()

        let progress = try #require(model.progresses.first)
        // Januar: 120 − 30 = 90; Februar: 90 + 90 − 40 = 140.
        // Mit dem heutigen Limit von 100 wären es 130.
        #expect(progress.carriedOver == 140)
        #expect(progress.spent == 25)
        #expect(progress.limit == 100)
        #expect(progress.effectiveLimit == 240) // aktuelles Limit 100 + Carry 140
        #expect(progress.remaining == 215)
        #expect(!progress.isOverBudget)

        let dashboard = DashboardModel(dependencies: dependencies, calendar: calendar, now: { now })
        await dashboard.load()
        let dashboardProgress = try #require(dashboard.budgetProgresses.first)
        #expect(dashboardProgress.period == progress.period)
        #expect(dashboardProgress.spent == progress.spent)
        #expect(dashboardProgress.carriedOver == progress.carriedOver)
        #expect(dashboardProgress.effectiveLimit == progress.effectiveLimit)
    }

    @Test("Ansparbudget, das älter ist als die erste bekannte Gehaltszahlung, bleibt im Gehaltszeitraum")
    func salaryCycleCarryStartsWithFirstKnownSalary() async throws {
        let dependencies = try AppDependencies.inMemory()
        let calendar = Calendar.gmt
        func day(_ month: Int, _ day: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!
        }
        let now = day(9, 10)
        let julyStart = try #require(calendar.date(from: DateComponents(year: 2026, month: 7, day: 1)))

        let categoryID = UUID()
        let salary = RecurringCommitment(
            name: "Gehalt Acme",
            merchantKey: "GEHALT ACME",
            direction: .income,
            expectedAmount: 2000
        )
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.recurringCommitmentRepository.upsert([salary])
        try await dependencies.budgetRepository.upsert([
            Budget(
                name: "Rücklage",
                amount: 100,
                periodPolicy: .salaryCycle(recurringIncomeID: salary.id),
                categoryIDs: [categoryID],
                rolloverPolicy: .accumulate,
                createdAt: julyStart
            )
        ])

        func booking(_ amount: Decimal, on date: Date) -> Transaction {
            let isIncome = amount > 0
            return Transaction(
                accountID: account.id,
                source: .demo,
                externalID: UUID().uuidString,
                status: .booked,
                kind: isIncome ? .income : .purchase,
                amount: Money(amount: amount, currency: .eur),
                bookedAt: date,
                rawDescription: isIncome ? "Gehalt Acme GmbH" : "Einkauf",
                merchantDisplayName: isIncome ? "Gehalt Acme GmbH" : "Einkauf",
                categoryID: isIncome ? nil : categoryID
            )
        }
        // Vor dem 28.07. gibt es keinen Gehaltszeitraum, also auch nichts zu
        // übertragen; die Ausgabe vom 15.07. bleibt außen vor.
        try await dependencies.transactionRepository.upsert([
            booking(2000, on: day(7, 28)),
            booking(2000, on: day(8, 28)),
            booking(-40, on: day(7, 15)),
            booking(-30, on: day(8, 15)),
            booking(-10, on: day(9, 5))
        ])

        let model = BudgetsModel(dependencies: dependencies, calendar: calendar, now: { now })
        await model.load()

        let progress = try #require(model.progresses.first)
        #expect(model.salaryCycleFallbackBudgetIDs.isEmpty)
        #expect(calendar.dateComponents([.month, .day], from: progress.period.start) == DateComponents(month: 8, day: 28))
        #expect(progress.spent == 10)
        // 28.07. bis 27.08.: 100 − 30 = 70.
        #expect(progress.carriedOver == 70)
    }

    @Test("Im laufenden Monat angelegt: Übertragen wird, was am Monatsende übrig war", arguments: [true, false])
    func spendingBeforeCreationCounts(isSalaryCycle: Bool) async throws {
        let dependencies = try AppDependencies.inMemory()
        let calendar = Calendar.gmt
        func day(_ month: Int, _ day: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!
        }
        let categoryID = UUID()
        let salary = RecurringCommitment(
            name: "Gehalt Acme", merchantKey: "GEHALT ACME", direction: .income, expectedAmount: 2000
        )
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.recurringCommitmentRepository.upsert([salary])
        try await dependencies.budgetRepository.upsert([
            Budget(
                name: "Rücklage", amount: 400,
                periodPolicy: isSalaryCycle ? .salaryCycle(recurringIncomeID: salary.id) : .calendarMonth(startDay: 1),
                categoryIDs: [categoryID], rolloverPolicy: .accumulate, createdAt: day(8, 20)
            )
        ])
        func booking(_ amount: Decimal, on date: Date) -> Transaction {
            Transaction(
                accountID: account.id, source: .demo, externalID: UUID().uuidString, status: .booked,
                kind: amount > 0 ? .income : .purchase, amount: Money(amount: amount, currency: .eur), bookedAt: date,
                rawDescription: amount > 0 ? "Gehalt Acme GmbH" : "Einkauf",
                merchantDisplayName: amount > 0 ? "Gehalt Acme GmbH" : "Einkauf",
                categoryID: amount > 0 ? nil : categoryID
            )
        }
        try await dependencies.transactionRepository.upsert([
            booking(2000, on: day(8, 1)), booking(2000, on: day(9, 1)), booking(-300, on: day(8, 5))
        ])

        func progress(at now: Date) async throws -> BudgetProgress {
            let model = BudgetsModel(dependencies: dependencies, calendar: calendar, now: { now })
            await model.load()
            return try #require(model.progresses.first)
        }
        let august = try await progress(at: day(8, 31))
        #expect(august.spent == 300)
        #expect(august.carriedOver == 0)
        let september = try await progress(at: day(9, 2))
        #expect(september.carriedOver == 100)
    }
}
