import SwiftUI

@MainActor
enum ChartAccessibility {
    /// Chart-Zusammenfassungen dürfen bei Privacy ON keine echten Beträge
    /// weitergeben. Der Zustand kommt als Bool (kein Features-Import im
    /// DesignSystem).
    static func monthlyCashflowSummary(
        points: [MonthlyCashflowPoint],
        currency: CurrencyCode,
        amountsHidden: Bool = false
    ) -> String {
        guard !points.isEmpty else { return String(localized: "Kein monatlicher Cashflow vorhanden.") }

        let first = AppDateFormatter.monthYear(points[0].monthStart)
        let last = AppDateFormatter.monthYear(points[points.count - 1].monthStart)
        let range = String(localized: "Monatlicher Cashflow von \(first) bis \(last) über \(points.count) Monate.")

        guard !amountsHidden else {
            return range + " " + String(localized: "Beträge verborgen.")
        }

        let totalIncome = points.reduce(into: Decimal(0)) { $0 += $1.income }
        let totalSpending = points.reduce(into: Decimal(0)) { $0 += $1.spending }

        let income = MoneyFormatter.decimalString(totalIncome, currency: currency)
        let spending = MoneyFormatter.decimalString(totalSpending, currency: currency)
        return range + " " + String(localized: "Einnahmen \(income), Ausgaben \(spending).")
    }
}

extension View {
    @ViewBuilder
    func chartAccessibilitySummary(_ summary: String) -> some View {
        accessibilityElement(children: .ignore)
            .accessibilityLabel(summary)
    }
}
