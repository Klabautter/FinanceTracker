import Foundation

/// Zwei getrennte Summary-Semantiken:
/// 1. **Monthly Equivalent** („Ø monatlich“): Normalisierung des Turnus auf
///    einen Monat (weekly → ×52/12, monthly → ×1, quarterly → ÷3, yearly →
///    ÷12) über `RecurringScheduleService.monthlyEquivalentDivisor`.
/// 2. **Open In Period** („Noch offen“): geplante, noch nicht bezahlte
///    Termine im Zeitraum aus den Occurrence-Resolutions.
///
/// Currency Safety: Nur Base-Currency-Commitments fließen in die
/// Basis-Summen. Fremdwährungen bleiben separat (kein stilles Mischen).
/// Das Label der UI muss immer klarstellen, welche Semantik gezeigt wird.
struct RecurringSummaryCalculator: Sendable {
    struct Summary: Sendable, Equatable {
        /// Base currency: Ausgaben „Ø monatlich“.
        let expenseMonthlyEquivalent: Decimal
        /// Base currency: fällig im Zeitraum und noch nicht bezahlt.
        let openDueInPeriod: Decimal
        /// Base currency: wiederkehrende Einnahmen „Ø monatlich“.
        let incomeMonthlyEquivalent: Decimal
        /// Fremdwährungen sind bewusst NICHT in den Basis-Summen.
        let foreignCurrencies: [CurrencyCode]
    }

    private let scheduleService = RecurringScheduleService()

    /// „Ø monatlich“ eines Commitments (Turnus-normalisiert).
    func monthlyEquivalent(for commitment: RecurringCommitment) -> Decimal {
        let divisor = scheduleService.monthlyEquivalentDivisor(cadence: commitment.cadence)
        guard divisor != 0 else { return 0 }
        return commitment.expectedAmount / divisor
    }

    /// Aggregierte Summary über alle Commitments.
    ///
    /// Nur Commitments in `baseCurrency` fließen in die Basis-Summen;
    /// Fremdwährungen werden separat gemeldet.
    ///
    /// Die Paid/Open-Semantik kommt aus den Occurrence-Resolutions
    /// (geplante Vorkommen), nicht aus einem groben Commitment-Level-Paid-
    /// Flag: wöchentliche Commitments können teilweise bezahlt sein.
    ///
    /// - Parameter resolutions: Occurrence-Resolution pro Commitment für den
    ///   Zeitraum.
    func summary(
        commitments: [RecurringCommitment],
        resolutions: [UUID: RecurringOccurrenceResolution],
        baseCurrency: CurrencyCode
    ) -> Summary {
        var expenseMonthly: Decimal = 0
        var openDue: Decimal = 0
        var incomeMonthly: Decimal = 0
        var foreignCurrencies: Set<CurrencyCode> = []

        for commitment in commitments where commitment.status == .active {
            guard commitment.currency == baseCurrency else {
                foreignCurrencies.insert(commitment.currency)
                continue
            }
            switch commitment.direction {
            case .expense:
                expenseMonthly += monthlyEquivalent(for: commitment)
                openDue += resolutions[commitment.id]?.openAmount ?? 0
            case .income:
                incomeMonthly += monthlyEquivalent(for: commitment)
            }
        }

        return Summary(
            expenseMonthlyEquivalent: expenseMonthly,
            openDueInPeriod: openDue,
            incomeMonthlyEquivalent: incomeMonthly,
            foreignCurrencies: foreignCurrencies.sorted { $0.rawValue < $1.rawValue }
        )
    }
}
