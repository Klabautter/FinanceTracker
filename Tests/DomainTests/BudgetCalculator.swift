import Foundation

@testable import FinanceTracker

/// Test-Helfer: Budget-Verbrauch für eine einzelne Periode, ohne Übertrag
/// und Gehaltszyklus. Rechnet über dieselbe `BudgetContributionCalculator`-
/// Pipeline wie die App (`LoadBudgetProgresses`), damit die Semantik-Tests
/// (Ausschluss, Umbuchung, Erstattung, Fremdwährung, Splits) den echten
/// Rechenweg prüfen. In der App selbst gibt es nur `LoadBudgetProgresses`.
struct BudgetCalculator: Sendable {
    func progress(
        budgets: [Budget],
        transactions: [Transaction],
        monthInterval: DateInterval,
        calendar: Calendar = .current,
        splitLines: [TransactionSplitLine] = []
    ) -> [BudgetProgress] {
        let contributionCalculator = BudgetContributionCalculator()

        return budgets
            .filter(\.enabled)
            .map { budget -> BudgetProgress in
                let contributionResult = contributionCalculator.result(
                    budget: budget,
                    transactions: transactions,
                    splitLines: splitLines,
                    period: monthInterval
                )
                let total = contributionCalculator.total(contributionResult.contributions)

                return BudgetProgress(
                    budget: budget,
                    spent: total,
                    currency: budget.currency,
                    period: monthInterval,
                    excludedCurrencies: contributionResult.excludedCurrencies
                )
            }
            .sorted { $0.spent > $1.spent }
    }
}
