import Foundation

extension BudgetProgress {
    /// Linearer Prognose-Wert für den Monatsverlauf (Roadmap #101):
    /// `spent / verstrichene Tage × Gesamttage`. Nur sinnvoll ab Tag 1.
    static func projectedMonthEndSpent(
        spent: Decimal,
        elapsedDays: Int,
        totalDaysInMonth: Int
    ) -> Decimal {
        guard elapsedDays > 0, totalDaysInMonth > 0 else { return spent }
        let projected = NSDecimalNumber(decimal: spent / Decimal(elapsedDays) * Decimal(totalDaysInMonth))
            .rounding(accordingToBehavior: NSDecimalNumberHandler(
                roundingMode: .plain,
                scale: 2,
                raiseOnExactness: false,
                raiseOnOverflow: false,
                raiseOnUnderflow: false,
                raiseOnDivideByZero: false
            ))
        return projected.decimalValue
    }
}

/// Hochrechnung eines Budgets beim bisherigen Tempo. Einzige Quelle für
/// Prognose, Status „gefährdet“ und „aufgebraucht am“ in Übersicht, Plan
/// und Budgets.
struct BudgetPace: Hashable, Sendable {
    /// Verbrauch am Ende des Zeitraums, linear hochgerechnet.
    let projectedSpent: Decimal
    /// Um wie viel die Hochrechnung das Limit übersteigt; `nil`, wenn sie
    /// darunter bleibt oder das Budget schon überzogen ist.
    let projectedOverrun: Decimal?
    /// Der Tag, an dem die Summe das Limit überschreitet; nur mit
    /// `projectedOverrun`.
    let depletionDay: Date?
}

extension BudgetProgress {
    /// `nil` außerhalb des Zeitraums und ohne Ausgaben. Der laufende Tag
    /// zählt mit (`BudgetPeriodResolver.progress`).
    func pace(now: Date, calendar: Calendar) -> BudgetPace? {
        guard period.containsHalfOpen(now), spent > 0 else { return nil }
        let counts = BudgetPeriodResolver().progress(in: period, now: now, calendar: calendar)
        let projected = Self.projectedMonthEndSpent(
            spent: spent,
            elapsedDays: counts.elapsedDays,
            totalDaysInMonth: counts.totalDays
        )
        guard !isOverBudget, projected > effectiveLimit else {
            return BudgetPace(projectedSpent: projected, projectedOverrun: nil, depletionDay: nil)
        }
        // So viele volle Tage reicht das Limit; am Tag danach wird es
        // überschritten. Tag 1 ist der Beginn des Zeitraums. Erst runden:
        // NSDecimalNumber.intValue ist bei langen Dezimalbrüchen falsch.
        var exact = effectiveLimit * Decimal(counts.elapsedDays) / spent
        var fullDays = Decimal()
        NSDecimalRound(&fullDays, &exact, 0, .down)
        return BudgetPace(
            projectedSpent: projected,
            projectedOverrun: projected - effectiveLimit,
            depletionDay: calendar.date(
                byAdding: .day,
                value: NSDecimalNumber(decimal: fullDays).intValue,
                to: calendar.startOfDay(for: period.start)
            )
        )
    }
}
