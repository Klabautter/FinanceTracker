import Foundation

struct BudgetProgressLoadResult: Sendable {
    let commitments: [RecurringCommitment]
    let progresses: [BudgetProgress]
    let fxSnapshot: FXRateSnapshot?
    let salaryCycleFallbackBudgetIDs: Set<UUID>
}

enum BudgetProgressLoadError: Error {
    case invalidPeriodSequence(budgetID: UUID)
    case tooManyPeriods(budgetID: UUID)
}

/// Shared budget loading and calculation for every feature that presents
/// budget progress. Transaction filtering stays date-only so split parents
/// cannot be dropped before their effective split categories are resolved.
struct LoadBudgetProgresses: Sendable {
    private let budgetRepository: any BudgetRepository
    private let transactionRepository: any TransactionRepository
    private let annotationRepository: any TransactionAnnotationRepository
    private let splitRepository: any TransactionSplitRepository
    private let commitmentRepository: any RecurringCommitmentRepository
    private let fxRateProvider: any FXRateProvider
    private let periodResolver = BudgetPeriodResolver()

    init(
        budgetRepository: any BudgetRepository,
        transactionRepository: any TransactionRepository,
        annotationRepository: any TransactionAnnotationRepository,
        splitRepository: any TransactionSplitRepository,
        commitmentRepository: any RecurringCommitmentRepository,
        fxRateProvider: any FXRateProvider
    ) {
        self.budgetRepository = budgetRepository
        self.transactionRepository = transactionRepository
        self.annotationRepository = annotationRepository
        self.splitRepository = splitRepository
        self.commitmentRepository = commitmentRepository
        self.fxRateProvider = fxRateProvider
    }

    func execute(
        now: Date = Date(),
        calendar: Calendar = .current,
        baseCurrency: CurrencyCode,
        preferredFXSnapshot: FXRateSnapshot? = nil
    ) async throws -> BudgetProgressLoadResult {
        async let budgetsTask = budgetRepository.budgets()
        async let historyTask = budgetRepository.amountHistory(budgetID: nil)
        async let commitmentsTask = commitmentRepository.commitments()
        async let occurrencesTask = commitmentRepository.allOccurrences()
        let (budgets, amountHistory, commitments, explicitOccurrences) = try await (
            budgetsTask, historyTask, commitmentsTask, occurrencesTask
        )

        guard !budgets.isEmpty else {
            return BudgetProgressLoadResult(
                commitments: commitments,
                progresses: [],
                fxSnapshot: preferredFXSnapshot,
                salaryCycleFallbackBudgetIDs: []
            )
        }

        let calendarIntervals = Dictionary(uniqueKeysWithValues: budgets.compactMap { budget -> (UUID, DateInterval)? in
            guard case .calendarMonth(let startDay) = budget.periodPolicy else { return nil }
            return (
                budget.id,
                periodResolver.calendarMonthInterval(startDay: startDay, containing: now, calendar: calendar)
            )
        })

        let salaryHistoryStart = calendar.date(byAdding: .month, value: -48, to: now) ?? .distantPast
        var queryStart = calendarIntervals.values.map(\.start).min() ?? now
        if budgets.contains(where: \.isSalaryCycle) {
            queryStart = min(queryStart, salaryHistoryStart)
        }

        for budget in budgets where budget.rolloverPolicy == .accumulate {
            let earliestHistory = amountHistory
                .filter { $0.budgetID == budget.id }
                .map(\.periodStart)
                .min()
            let anchor = budget.createdAt ?? earliestHistory ?? calendarIntervals[budget.id]?.start ?? salaryHistoryStart
            // Der Zeitraum, in dem das Budget entstand, zählt ganz.
            let firstPeriodStart: Date = if case .calendarMonth(let startDay) = budget.periodPolicy {
                periodResolver.calendarMonthInterval(startDay: startDay, containing: anchor, calendar: calendar).start
            } else {
                calendar.date(byAdding: .month, value: -2, to: anchor) ?? anchor
            }
            queryStart = min(queryStart, firstPeriodStart)
        }

        let initialQueryEnd = max(calendarIntervals.values.map(\.end).max() ?? now, now)
        var rawTransactions = try await readTransactions(from: queryStart, through: initialQueryEnd)
        var effectiveTransactions = try await annotationRepository.applyingAnnotations(to: rawTransactions)

        var currentIntervals: [UUID: DateInterval] = [:]
        var fallbackBudgetIDs = Set<UUID>()
        func resolveCurrentInterval(for budget: Budget) throws {
            do {
                currentIntervals[budget.id] = try periodResolver.interval(
                    for: budget,
                    containing: now,
                    calendar: calendar,
                    recurringCommitments: commitments,
                    transactions: effectiveTransactions,
                    explicitOccurrences: explicitOccurrences
                )
            } catch {
                guard budget.isSalaryCycle else { throw error }
                currentIntervals[budget.id] = periodResolver.calendarMonthInterval(
                    startDay: 1,
                    containing: now,
                    calendar: calendar
                )
                fallbackBudgetIDs.insert(budget.id)
            }
        }
        for budget in budgets {
            try resolveCurrentInterval(for: budget)
        }

        let requiredEnd = currentIntervals.values.map(\.end).max() ?? initialQueryEnd
        if requiredEnd > initialQueryEnd {
            rawTransactions = try await readTransactions(from: queryStart, through: requiredEnd)
            effectiveTransactions = try await annotationRepository.applyingAnnotations(to: rawTransactions)
            // An actual salary date inside the projected interval may have
            // replaced the schedule boundary after the expanded read.
            for budget in budgets where budget.isSalaryCycle && !fallbackBudgetIDs.contains(budget.id) {
                try resolveCurrentInterval(for: budget)
            }
        }

        let transactionIDs = Set(rawTransactions.map(\.id))
        let splitLines = try await splitLines(for: transactionIDs)
        let budgetCurrencies = Set(budgets.map(\.currency))
        let needsFX = budgetCurrencies.contains { $0 != baseCurrency }
            || effectiveTransactions.contains { budgetCurrencies != [$0.amount.currency] }
        let resolvedFX: FXRateSnapshot?
        if let preferredFXSnapshot {
            resolvedFX = preferredFXSnapshot
        } else if needsFX {
            resolvedFX = await fxRateProvider.snapshot()
        } else {
            resolvedFX = nil
        }
        let converter = resolvedFX.map { $0.converter } ?? CurrencyConverter()
        let contributionCalculator = BudgetContributionCalculator(converter: converter)
        let rolloverCalculator = BudgetRolloverCalculator()

        var progresses: [BudgetProgress] = []
        for budget in budgets where budget.enabled {
            guard let interval = currentIntervals[budget.id] else { continue }
            let historyForBudget = amountHistory.filter { $0.budgetID == budget.id }
            let anchor = budget.createdAt
                ?? historyForBudget.map(\.periodStart).min()
                ?? interval.start

            var carry: Decimal = 0
            var excludedCurrencies = Set<CurrencyCode>()
            func accumulateCarry() throws {
                let priorIntervals = try priorIntervals(
                    for: budget,
                    before: interval.start,
                    anchor: anchor,
                    calendar: calendar,
                    commitments: commitments,
                    transactions: effectiveTransactions,
                    explicitOccurrences: explicitOccurrences,
                    usesCalendarMonths: fallbackBudgetIDs.contains(budget.id)
                )
                for priorInterval in priorIntervals {
                    let periodTransactions = effectiveTransactions.filter {
                        priorInterval.containsHalfOpen($0.displayDate)
                    }
                    let contributionResult = contributionCalculator.result(
                        budget: budget,
                        transactions: periodTransactions,
                        splitLines: splitLines,
                        period: priorInterval
                    )
                    excludedCurrencies.formUnion(contributionResult.excludedCurrencies)
                    carry = rolloverCalculator.carriedOver(
                        budget: budget,
                        previousInterval: priorInterval,
                        previousSpent: contributionCalculator.total(contributionResult.contributions),
                        incomingCarry: carry,
                        amountHistory: historyForBudget
                    )
                }
            }
            if budget.rolloverPolicy == .accumulate {
                try accumulateCarry()
            }

            // `createdAt` only decides which periods count for rollover. A
            // period that counts reflects all its activity, including
            // spending from before the budget was configured: what is left
            // on its last day is what gets carried over.
            let periodTransactions = effectiveTransactions.filter {
                interval.containsHalfOpen($0.displayDate)
            }
            let currentResult = contributionCalculator.result(
                budget: budget,
                transactions: periodTransactions,
                splitLines: splitLines,
                period: interval
            )
            excludedCurrencies.formUnion(currentResult.excludedCurrencies)

            progresses.append(BudgetProgress(
                budget: budget,
                spent: contributionCalculator.total(currentResult.contributions),
                currency: budget.currency,
                period: interval,
                carriedOver: carry,
                limitOverride: budget.limit(in: interval, history: historyForBudget),
                excludedCurrencies: excludedCurrencies
            ))
        }

        progresses.sort {
            if $0.spent != $1.spent { return $0.spent > $1.spent }
            return $0.budget.name.localizedCaseInsensitiveCompare($1.budget.name) == .orderedAscending
        }

        return BudgetProgressLoadResult(
            commitments: commitments,
            progresses: progresses,
            fxSnapshot: resolvedFX,
            salaryCycleFallbackBudgetIDs: fallbackBudgetIDs
        )
    }

    private func readTransactions(from start: Date, through end: Date) async throws -> [Transaction] {
        let queryEnd = max(end, start.addingTimeInterval(1))
        var query = TransactionQuery()
        query.dateInterval = DateInterval(start: start, end: queryEnd)
        return try await transactionRepository.transactions(matching: query)
    }

    private func splitLines(for transactionIDs: Set<UUID>) async throws -> [TransactionSplitLine] {
        guard !transactionIDs.isEmpty else { return [] }
        return try await splitRepository.splitLines(parentTransactionIDs: transactionIDs)
    }

    /// Zeiträume zwischen `anchor` und dem laufenden, ältester zuerst. Ein
    /// Gehaltszyklus beginnt frühestens mit der ersten bekannten
    /// Gehaltszahlung: Davor gibt es keinen und nichts zu übertragen.
    private func priorIntervals(
        for budget: Budget,
        before currentStart: Date,
        anchor: Date,
        calendar: Calendar,
        commitments: [RecurringCommitment],
        transactions: [Transaction],
        explicitOccurrences: [RecurringOccurrence],
        usesCalendarMonths: Bool
    ) throws -> [DateInterval] {
        var cursor = currentStart
        var intervals: [DateInterval] = []

        periods: while cursor > anchor {
            guard intervals.count < 1_200 else {
                throw BudgetProgressLoadError.tooManyPeriods(budgetID: budget.id)
            }
            let previous: DateInterval
            if usesCalendarMonths {
                previous = periodResolver.calendarMonthInterval(
                    startDay: 1,
                    containing: cursor.addingTimeInterval(-1),
                    calendar: calendar
                )
            } else {
                do {
                    previous = try periodResolver.interval(
                        for: budget,
                        containing: cursor.addingTimeInterval(-1),
                        calendar: calendar,
                        recurringCommitments: commitments,
                        transactions: transactions,
                        explicitOccurrences: explicitOccurrences
                    )
                } catch BudgetPeriodResolverError.insufficientSalaryHistory {
                    break periods
                }
            }
            guard previous.start < cursor else {
                throw BudgetProgressLoadError.invalidPeriodSequence(budgetID: budget.id)
            }
            intervals.append(previous)
            cursor = previous.start
        }

        return intervals.reversed()
    }
}
