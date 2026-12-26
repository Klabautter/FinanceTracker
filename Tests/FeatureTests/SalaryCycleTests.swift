import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("SalaryCycle")
struct SalaryCycleTests {
    @Test("Gehalt-zu-Gehalt-Budget rechnet über das Income-Intervall (#97/#118)")
    func salaryCycleInterval() async throws {
        let dependencies = try AppDependencies.inMemory()
        let calendar = Calendar.gmt
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 6, day: 20, hour: 12)))
        let model = BudgetsModel(dependencies: dependencies, calendar: calendar, now: { now })
        let salaryIncomeID = UUID()

        // Income-Commitment (Gehalt, monatlich)
        let commitment = RecurringCommitment(
            id: salaryIncomeID,
            name: "Gehalt Acme GmbH",
            merchantKey: "GEHALT ACME GMBH",
            direction: .income,
            cadence: .monthly,
            amountPolicy: .fixed,
            expectedAmount: Decimal(string: "2850.00")!,
            currency: .eur,
            status: .active
        )
        try await dependencies.recurringCommitmentRepository.upsert([commitment])

        try await dependencies.accountRepository.upsert([
            Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        ])
        let account = try #require(await dependencies.accountRepository.accounts().first)

        // Income-Matches: 15. Mai und 15. Juni → Gehalt-zu-Gehalt-Intervall
        let may15 = calendar.date(from: DateComponents(year: 2026, month: 5, day: 15))!
        let jun15 = calendar.date(from: DateComponents(year: 2026, month: 6, day: 15))!

        func incomeTxn(_ date: Date) -> Transaction {
            Transaction(
                id: UUID(),
                accountID: account.id,
                source: .demo,
                externalID: "inc-\(UUID().uuidString)",
                status: .booked,
                kind: .income,
                amount: Money(amount: Decimal(string: "2850.00")!, currency: .eur),
                bookedAt: date,
                rawDescription: "GEHALT ACME GMBH",
                rawMerchantName: "GEHALT ACME GMBH",
                merchantDisplayName: "Gehalt Acme GmbH"
            )
        }
        let targetCategoryID = UUID()
        let parentCategoryID = UUID()
        func expense(_ date: Date, _ amount: Decimal, categoryID: UUID?) -> Transaction {
            Transaction(
                id: UUID(),
                accountID: account.id,
                source: .demo,
                externalID: "exp-\(UUID().uuidString)",
                status: .booked,
                kind: .purchase,
                amount: Money(amount: -amount, currency: .eur),
                bookedAt: date,
                rawDescription: "Ausgabe",
                rawMerchantName: "Ausgabe",
                merchantDisplayName: "Ausgabe",
                categoryID: categoryID
            )
        }

        let splitExpense = expense(
            calendar.date(byAdding: .day, value: 3, to: jun15)!,
            Decimal(string: "777.00")!,
            categoryID: parentCategoryID
        )
        try await dependencies.transactionRepository.upsert([
            incomeTxn(may15),
            incomeTxn(jun15),
            // Innerhalb des Gehalt-zu-Gehalt-Zeitraums (15.5.–15.6.)
            expense(
                calendar.date(byAdding: .day, value: -1, to: jun15)!,
                Decimal(string: "300.00")!,
                categoryID: targetCategoryID
            ),
            splitExpense
        ])
        try await dependencies.transactionSplitRepository.replaceAll([
            TransactionSplitLine(
                parentTransactionID: splitExpense.id,
                amount: Decimal(string: "777.00")!,
                categoryID: targetCategoryID
            )
        ])

        // Salary-Cycle-Budget
        try await dependencies.budgetRepository.upsert([
            Budget(
                name: "Gehalt-zu-Gehalt",
                amount: Decimal(string: "1000.00")!,
                periodPolicy: .salaryCycle(recurringIncomeID: salaryIncomeID),
                categoryIDs: [targetCategoryID],
                createdAt: calendar.date(from: DateComponents(year: 2026, month: 5, day: 1))!
            )
        ])

        await model.load()

        #expect(model.progresses.count == 1)
        let progress = try #require(model.progresses.first)
        // WP6 (§44): AKTIVER Zyklus: Referenz
        // „now" liegt nach der letzten Zahlung (15.06.), also startet der
        // Zyklus dort und endet planmäßig am 15.07. Die 777 € vom 18.06.
        // liegen IM aktiven Zyklus. Die 777 € haben auf dem Parent eine
        // andere Kategorie, zählen aber über die Budget-Kategorie der Splitzeile.
        // Die 300 € vom 14.06. gehören zur VORPERIODE.
        #expect(progress.spent == Decimal(string: "777.00")!)
        #expect(progress.period.start == jun15)
        #expect(progress.period.end == calendar.date(byAdding: .month, value: 1, to: jun15)!)
    }

    @Test("Nicht auflösbarer Gehaltszyklus fällt sichtbar auf den Kalendermonat zurück")
    func unavailableSalaryCycleShowsCalendarFallback() async throws {
        let dependencies = try AppDependencies.inMemory()
        let calendar = Calendar.gmt
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 20, hour: 12)))
        let categoryID = UUID()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.budgetRepository.upsert([
            Budget(
                name: "Gehalt ohne Historie",
                amount: 100,
                periodPolicy: .salaryCycle(recurringIncomeID: UUID()),
                categoryIDs: [categoryID],
                createdAt: calendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!
            )
        ])
        try await dependencies.transactionRepository.upsert([
            Transaction(
                accountID: account.id,
                source: .demo,
                status: .booked,
                kind: .purchase,
                amount: Money(amount: -35, currency: .eur),
                bookedAt: calendar.date(from: DateComponents(year: 2026, month: 3, day: 8))!,
                rawDescription: "Einkauf",
                categoryID: categoryID
            )
        ])

        let budgetsModel = BudgetsModel(dependencies: dependencies, calendar: calendar, now: { now })
        await budgetsModel.load()
        let budgetProgress = try #require(budgetsModel.progresses.first)
        #expect(budgetsModel.salaryCycleFallbackWarning?.contains("Kalendermonat") == true)
        #expect(budgetsModel.salaryCycleFallbackBudgetIDs.contains(budgetProgress.budget.id))
        #expect(budgetProgress.period.start == calendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!)
        #expect(budgetProgress.period.end == calendar.date(from: DateComponents(year: 2026, month: 4, day: 1))!)
        #expect(budgetProgress.spent == 35)

        let dashboard = DashboardModel(dependencies: dependencies, calendar: calendar, now: { now })
        await dashboard.load()
        #expect(dashboard.planningDataWarning?.contains("Kalendermonat") == true)
        let dashboardProgress = try #require(dashboard.budgetProgresses.first)
        #expect(dashboardProgress.period == budgetProgress.period)
        #expect(dashboardProgress.spent == budgetProgress.spent)

        // Fehlt zusätzlich der Plan, darf der Gehaltshinweis das nicht verdecken.
        let broken = dependencies.replacing(commitments: FailableRecurringCommitmentRepository(
            base: dependencies.recurringCommitmentRepository, failing: [.allOccurrences]
        ))
        let incomplete = DashboardModel(dependencies: broken, calendar: calendar, now: { now })
        await incomplete.load()
        #expect(incomplete.plan == nil)
        #expect(incomplete.planningDataWarning?.contains(DashboardModel.incompletePlanningDataMessage) == true)
    }

    @Test("Gehalt überfällig: Ausgaben nach dem prognostizierten Termin zählen im offenen Zyklus")
    func overdueSalaryKeepsSpendingInOpenCycle() async throws {
        let dependencies = try AppDependencies.inMemory()
        let calendar = Calendar.gmt
        // Gehalt am 15.05. und 15.06.; das Juli-Gehalt ist am 17.07. noch offen.
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 7, day: 17, hour: 12)))
        let model = BudgetsModel(dependencies: dependencies, calendar: calendar, now: { now })
        let commitment = RecurringCommitment(
            name: "Gehalt Acme GmbH",
            merchantKey: "GEHALT ACME GMBH",
            direction: .income,
            cadence: .monthly,
            amountPolicy: .fixed,
            expectedAmount: 2850,
            currency: .eur,
            status: .active
        )
        try await dependencies.recurringCommitmentRepository.upsert([commitment])
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        try await dependencies.accountRepository.upsert([account])
        let categoryID = UUID()

        func booking(day: Int, month: Int, amount: Decimal, kind: TransactionKind, name: String, categoryID: UUID? = nil) -> Transaction {
            Transaction(
                accountID: account.id,
                source: .demo,
                externalID: UUID().uuidString,
                status: .booked,
                kind: kind,
                amount: Money(amount: amount, currency: .eur),
                bookedAt: calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 9))!,
                rawDescription: name,
                rawMerchantName: name,
                merchantDisplayName: name,
                categoryID: categoryID
            )
        }
        try await dependencies.transactionRepository.upsert([
            booking(day: 15, month: 5, amount: 2850, kind: .income, name: "GEHALT ACME GMBH"),
            booking(day: 15, month: 6, amount: 2850, kind: .income, name: "GEHALT ACME GMBH"),
            booking(day: 20, month: 6, amount: -100, kind: .purchase, name: "Markt", categoryID: categoryID),
            // Nach dem prognostizierten Gehaltstermin (15.07.), Gehalt fehlt noch.
            booking(day: 16, month: 7, amount: -40, kind: .purchase, name: "Markt", categoryID: categoryID),
            booking(day: 17, month: 7, amount: -10, kind: .purchase, name: "Markt", categoryID: categoryID)
        ])
        try await dependencies.budgetRepository.upsert([
            Budget(
                name: "Gehalt-zu-Gehalt",
                amount: 1000,
                periodPolicy: .salaryCycle(recurringIncomeID: commitment.id),
                categoryIDs: [categoryID],
                createdAt: calendar.date(from: DateComponents(year: 2026, month: 5, day: 1))!
            )
        ])

        await model.load()

        let progress = try #require(model.progresses.first)
        #expect(progress.period.containsHalfOpen(now))
        #expect(progress.spent == 150)
    }

    // MARK: - Gemeinsame Eingaben und Limits

    private let calendar = Calendar.berlin

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private let income = RecurringCommitment(
        name: "Gehalt", merchantKey: "ACME", direction: .income, expectedAmount: 2000
    )

    /// Gehaltszahlungen von ACME an den genannten Tagen.
    private func dependencies(salaries: [Date]) async throws -> (AppDependencies, Account) {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.recurringCommitmentRepository.upsert([income])
        try await dependencies.transactionRepository.upsert(salaries.map { salary($0, account: account) })
        return (dependencies, account)
    }

    private func salary(_ date: Date, employer: String = "ACME", account: Account) -> Transaction {
        Transaction(
            accountID: account.id, source: .manual, status: .booked, kind: .income,
            amount: Money(amount: 2000, currency: .eur), bookedAt: date, rawDescription: employer
        )
    }

    private func progress(_ dependencies: AppDependencies, now: Date) async throws -> BudgetProgress {
        let model = BudgetsModel(dependencies: dependencies, calendar: calendar, now: { now })
        await model.load()
        #expect(model.salaryCycleFallbackBudgetIDs.isEmpty)
        return try #require(model.progresses.first)
    }

    @Test("Zugeordnetes Gehalt eines neuen Arbeitgebers beginnt Budget und Plan am selben Tag")
    func assignedSalaryStartsSameCycleEverywhere() async throws {
        let (dependencies, account) = try await dependencies(salaries: [date(2026, 5, 15)])
        let newJob = salary(date(2026, 6, 15), employer: "NEUE FIRMA", account: account)
        try await dependencies.transactionRepository.upsert([newJob])
        try await dependencies.recurringCommitmentRepository.addOccurrence(
            RecurringOccurrence(commitmentID: income.id, transactionID: newJob.id)
        )
        try await dependencies.budgetRepository.upsert([Budget(
            name: "Alltag", amount: 1000, periodPolicy: .salaryCycle(recurringIncomeID: income.id),
            rolloverPolicy: .accumulate, createdAt: date(2026, 5, 20)
        )])

        let now = date(2026, 6, 20)
        let progress = try await progress(dependencies, now: now)
        #expect(progress.period == DateInterval(start: date(2026, 6, 15, hour: 0), end: date(2026, 7, 15, hour: 0)))
        // Auch die Vorperiode endet mit dem zugeordneten Gehalt.
        #expect(progress.carriedOver == 1000)

        let dashboard = DashboardModel(dependencies: dependencies, calendar: calendar, now: { now })
        await dashboard.load()
        #expect(dashboard.plan?.period.interval == progress.period)
    }

    @Test("Neues Ansparbudget mit nur einer bekannten Gehaltszahlung bleibt im Gehaltszeitraum")
    func rolloverWithoutPriorPeriodKeepsSalaryCycle() async throws {
        let (dependencies, _) = try await dependencies(salaries: [date(2026, 6, 15)])
        try await dependencies.budgetRepository.upsert([Budget(
            name: "Rücklage", amount: 100, periodPolicy: .salaryCycle(recurringIncomeID: income.id),
            rolloverPolicy: .accumulate, createdAt: date(2026, 6, 20)
        )])
        let progress = try await progress(dependencies, now: date(2026, 6, 25))
        #expect(progress.period == DateInterval(start: date(2026, 6, 15, hour: 0), end: date(2026, 7, 15, hour: 0)))
        #expect(progress.carriedOver == 0)
    }

    @Test("Geändertes Limit gilt sofort im laufenden Gehaltszeitraum und in keinem abgeschlossenen")
    func limitChangeAppliesToRunningCycleOnly() async throws {
        let (dependencies, _) = try await dependencies(
            salaries: [date(2026, 11, 28), date(2026, 12, 28), date(2027, 1, 28)]
        )
        var budget = Budget(
            name: "Alltag", amount: 1000, periodPolicy: .salaryCycle(recurringIncomeID: income.id),
            rolloverPolicy: .accumulate, createdAt: date(2026, 12, 5), updatedAt: date(2026, 12, 5)
        )
        try await dependencies.budgetRepository.upsert([budget])
        budget.amount = 1200
        budget.updatedAt = date(2027, 1, 5)
        try await dependencies.budgetRepository.upsert([budget])
        #expect(try await progress(dependencies, now: date(2027, 1, 10)).limit == 1200)
        #expect(try await progress(dependencies, now: date(2026, 12, 20)).limit == 1000)

        // Im selben Kalendermonat, aber schon nach dem nächsten Gehalt.
        budget.amount = 1500
        budget.updatedAt = date(2027, 1, 30)
        try await dependencies.budgetRepository.upsert([budget])
        let february = try await progress(dependencies, now: date(2027, 2, 10))
        #expect(february.limit == 1500)
        // 1.000 aus dem ersten und 1.200 aus dem zweiten Zeitraum.
        #expect(february.carriedOver == 2200)
    }

    @Test("Speichern ohne neuen Betrag erzeugt keinen Eintrag im Verlauf")
    func renamingKeepsHistory() async throws {
        let dependencies = try AppDependencies.inMemory()
        var budget = Budget(name: "Alltag", amount: 1000, updatedAt: date(2026, 12, 5))
        try await dependencies.budgetRepository.upsert([budget])
        budget.name = "Haushalt"
        budget.updatedAt = date(2026, 12, 9)
        try await dependencies.budgetRepository.upsert([budget])
        #expect(try await dependencies.budgetRepository.amountHistory(budgetID: budget.id).map(\.amount) == [1000])
    }
}
