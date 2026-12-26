import Foundation

/// Policy (dokumentiert):
/// - `.accumulate`: Nicht verbrauchter Rest der Vorperiode wird übertragen:
///   `previousLimit + incomingCarry − previousSpent`. Bei Überbudget wird der
///   Carry auf 0 geklemmt (Floor-0): Für Rücklagen-Budgets ist die
///   Übertragung von Schulden in den Folgemonat nicht sinnvoll.
/// - `.reset`: Kein Rollover, jede Periode startet bei 0.
///
/// Das Vorperioden-Limit kommt aus `Budget.limit(in:history:)`, nie das
/// heutige Limit rückwirkend.
struct BudgetRolloverCalculator: Sendable {
    /// Carry aus der Vorperiode. `0` bei `.reset`.
    ///
    /// - Parameters:
    ///   - previousSpent: Verbrauch der Vorperiode über die gemeinsame
    ///     Budget-Contribution-Pipeline (WP9): identische Semantik wie der
    ///     reguläre Progress.
    func carriedOver(
        budget: Budget,
        previousInterval: DateInterval,
        previousSpent: Decimal,
        incomingCarry: Decimal = 0,
        amountHistory: [BudgetAmountHistory]
    ) -> Decimal {
        guard budget.rolloverPolicy == .accumulate else { return 0 }

        let previousLimit = budget.limit(in: previousInterval, history: amountHistory)
        return max(0, previousLimit + incomingCarry - previousSpent)
    }
}
