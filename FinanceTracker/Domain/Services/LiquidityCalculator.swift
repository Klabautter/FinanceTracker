import Foundation

/// Gesamtstand der liquiden Mittel über alle aktiven Konten mit bekanntem
/// Stand, in der Basiswährung. Fremdwährungen nur über einen expliziten
/// Kurs (#19, #35); Konten ohne Stand oder ohne Kurs werden nicht still
/// mitgezählt, sondern gemeldet. Depotbestände sind nicht enthalten.
struct LiquidityOverview: Sendable, Hashable {
    struct Share: Identifiable, Sendable, Hashable {
        let summary: AccountSummary
        /// Stand in Kontowährung.
        let balance: Money
        /// Stand in Basiswährung.
        let converted: Money
        let isConverted: Bool
        /// Anteil am Guthaben (nur positive Stände, 0…1, nur Anzeige).
        let fraction: Double

        var id: UUID { summary.id }
    }

    let total: Money
    /// Bezugsgröße der Anteile, ohne negative Kontostände.
    let positiveTotal: Money
    /// Konten mit Stand, größter Betrag zuerst.
    let shares: [Share]
    /// Aktive Konten ohne bekannten Stand.
    let withoutBalance: [AccountSummary]
    /// Konten mit Stand, aber ohne Kurs in die Basiswährung.
    let unconvertible: [AccountSummary]
    /// Konten, die der Nutzer aus dem Gesamtstand ausgenommen hat.
    var excluded: [AccountSummary] = []

    var usesConversion: Bool {
        shares.contains { $0.isConverted || $0.summary.balanceConvertedFrom != nil }
    }
    /// Ältester gemeldeter Stand, der in die Summe eingeht.
    var oldestReportedAt: Date? { shares.compactMap(\.summary.balanceReportedAt).min() }
}

struct LiquidityCalculator: Sendable {
    let baseCurrency: CurrencyCode
    let converter: CurrencyConverter

    func overview(of summaries: [AccountSummary]) -> LiquidityOverview {
        var converted: [(AccountSummary, Money, Money)] = []
        var withoutBalance: [AccountSummary] = []
        var unconvertible: [AccountSummary] = []
        var excluded: [AccountSummary] = []
        for summary in summaries where summary.account.isActive {
            // Vom Nutzer ausgenommen: Stand bleibt in der Liste sichtbar,
            // zählt aber weder im Gesamtstand noch in der Reichweite.
            if summary.account.excludedFromTotal {
                excluded.append(summary)
                continue
            }
            guard let balance = summary.balance else {
                withoutBalance.append(summary)
                continue
            }
            guard let base = converter.convert(balance, to: baseCurrency) else {
                unconvertible.append(summary)
                continue
            }
            converted.append((summary, balance, base))
        }

        let total = converted.reduce(Decimal(0)) { $0 + $1.2.amount }
        let positive = converted.reduce(Decimal(0)) { $0 + max(0, $1.2.amount) }
        let shares = converted
            .map { summary, balance, base in
                LiquidityOverview.Share(
                    summary: summary,
                    balance: balance,
                    converted: base,
                    isConverted: balance.currency != baseCurrency,
                    fraction: positive > 0
                        ? NSDecimalNumber(decimal: max(0, base.amount) / positive).doubleValue
                        : 0
                )
            }
            .sorted { $0.converted.amount > $1.converted.amount }

        return LiquidityOverview(
            total: Money(amount: total, currency: baseCurrency),
            positiveTotal: Money(amount: positive, currency: baseCurrency),
            shares: shares,
            withoutBalance: withoutBalance,
            unconvertible: unconvertible,
            excluded: excluded
        )
    }
}
