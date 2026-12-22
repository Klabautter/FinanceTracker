#if os(iOS)
import SwiftUI

extension AnalyticsScope {
    /// Das Intervall hat ein exklusives Ende, die Beschriftung nennt den letzten enthaltenen Monat.
    var periodTitle: String {
        guard let interval = query.dateInterval, interval.duration > 0 else { return rangeTitle }
        let last = interval.end.addingTimeInterval(-1)
        if Calendar.current.isDate(interval.start, equalTo: last, toGranularity: .month) {
            return AppDateFormatter.monthYear(interval.start)
        }
        return (interval.start..<last).formatted(.interval.month(.abbreviated).year())
    }

    var compactSummary: String {
        [periodTitle, activeFilterTitle].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// Derselbe Zeitraum steuert Zahl, Monatsreihe und Buchungen.
struct AnalyticsPeriodMenu: View {
    let model: AnalyticsModel

    var body: some View {
        Menu {
            ForEach(AnalyticsModel.DateRange.allCases) { range in
                Button {
                    if model.range == range {
                        model.selectMonth(nil)
                    } else {
                        model.range = range
                        model.filtersChanged()
                    }
                } label: {
                    if model.range == range, model.selectedMonth == nil {
                        Label(range.title, systemImage: "checkmark")
                    } else {
                        Text(range.title)
                    }
                }
                .accessibilityIdentifier("analytics-period-\(range.id)")
            }
        } label: {
            HStack(spacing: 5) {
                Text(model.displayedScope?.periodTitle ?? model.range.title)
                Image(systemName: "chevron.down").font(AppTypography.metadata.weight(.semibold))
            }
            .font(.subheadline.weight(.medium))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("analytics-period")
        .accessibilityHint("Zeitraum für die Analyse")
    }
}

struct AnalyticsMobileSummary: View {
    let model: AnalyticsModel
    let snapshot: AnalyticsSnapshot
    let scope: AnalyticsScope
    let onDetails: () -> Void
    let onBookings: () -> Void
    @Environment(PrivacyPresentationState.self) private var privacy

    private var hasWarning: Bool {
        snapshot.excludedForeignTransactionCount > 0
            || (snapshot.convertedForeignTransactionCount > 0 && (model.fxSnapshot.map { FXRateStatusPresentation.isWarning($0) } ?? false))
    }

    private var context: String {
        var parts: [String] = []
        if model.selectedMonth == nil, let first = model.displayedMonthlyPoints.first?.monthStart,
           let start = scope.query.dateInterval?.start, first > start {
            parts.append(String(localized: "Daten ab \(first.formatted(.dateTime.month(.wide)))"))
        }
        if !hasWarning, !snapshot.convertedCurrencies.isEmpty {
            let codes = snapshot.convertedCurrencies.map(\.rawValue).sorted().joined(separator: ", ")
            parts.append(String(localized: "\(codes) umgerechnet"))
        }
        return parts.joined(separator: " · ")
    }

    private func fact(_ label: String, _ amount: Decimal, tint: Color) -> PlainFact {
        let money = Money(amount: amount, currency: snapshot.baseCurrency)
        return PlainFact(
            label: label,
            value: amount == 0 ? PrivacyAwareMoney.string(money, privacy: privacy) : PrivacyAwareMoney.signed(money, privacy: privacy),
            tint: privacy.hidesAmounts ? .primary : tint,
            accessibilityValue: PrivacyAwareMoney.accessibilityLabel(money, privacy: privacy, signed: true)
        )
    }

    private var amountTitle: String {
        if snapshot.totalSpending < 0 && !privacy.hidesAmounts { return String(localized: "Mehr erstattet") }
        return String(localized: "Ausgegeben")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PlainAdaptiveRow {
                Text(amountTitle).font(.body).foregroundStyle(.secondary)
            } trailing: {
                AnalyticsPeriodMenu(model: model)
            }
            if !scope.activeFilterTitle.isEmpty {
                Button {
                    model.clearScopeFilters()
                } label: {
                    HStack(spacing: 6) {
                        Text(scope.activeFilterTitle)
                        Image(systemName: "xmark").font(AppTypography.metadata)
                    }
                    .font(.subheadline)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityHint("Filter zurücksetzen")
                .accessibilityIdentifier("analytics-active-filters")
            }
            if snapshot.transactionCount == 0 {
                Text(snapshot.excludedForeignTransactionCount > 0 ? "Kein Betrag verfügbar" : "Keine Transaktionen")
                    .font(.title2.bold())
                    .padding(.vertical, AppSpacing.m)
                if snapshot.excludedForeignTransactionCount > 0 { warning }
            } else {
                Button(action: onDetails) {
                    HStack(spacing: 8) {
                        HeroAmountText(
                            value: abs(snapshot.totalSpending), currency: snapshot.baseCurrency,
                            showsFraction: true, displaySize: 50, currencySize: 27
                        )
                        Image(systemName: "info.circle").font(.body).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("analytics-spending-total")
                .accessibilityLabel(amountTitle)
                .accessibilityValue(PrivacyAwareMoney.accessibilityLabel(abs(snapshot.totalSpending), currency: snapshot.baseCurrency, privacy: privacy))
                .accessibilityHint("Details zum Saldo")
                PlainAdaptiveRow {
                    Text(context).font(AppTypography.sectionSubtitle).foregroundStyle(.secondary)
                } trailing: {
                    Button(action: onBookings) {
                        HStack(spacing: 4) {
                            Text("Transaktionen")
                            Image(systemName: "chevron.right").font(AppTypography.metadata.weight(.semibold))
                        }
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("analytics-bookings")
                }
                if hasWarning { warning }
                if let delta = model.spendingDeltaText, !privacy.hidesAmounts {
                    Text(delta).font(AppTypography.sectionSubtitle).foregroundStyle(.secondary).padding(.bottom, AppSpacing.s)
                }
                PlainFactStrip(facts: [
                    fact(String(localized: "Einnahmen"), snapshot.totalIncome, tint: snapshot.totalIncome > 0 ? AppPalette.positive : .primary),
                    fact(String(localized: "Saldo"), snapshot.netCashflow, tint: snapshot.netCashflow < 0 ? AppPalette.critical : .primary)
                ])
                .padding(.top, AppSpacing.xs)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var warning: some View {
        CurrencyConversionNotice(snapshot: snapshot, baseCurrency: snapshot.baseCurrency,
                                 fxSnapshot: model.fxSnapshot, fxIsLoading: model.fxIsLoading)
            .padding(.bottom, AppSpacing.s)
    }
}

struct AnalyticsBalanceSheet: View {
    let snapshot: AnalyticsSnapshot
    let scope: AnalyticsScope
    let onBookings: () -> Void
    @Environment(PrivacyPresentationState.self) private var privacy
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AdaptiveSheet(title: String(localized: "Saldo")) {
            ScrollView {
                VStack(alignment: .leading, spacing: AppSpacing.l) {
                    Text(scope.compactSummary).font(.subheadline).foregroundStyle(.secondary)
                    amount(String(localized: "Einnahmen"), snapshot.totalIncome)
                    amount(String(localized: "Ausgaben"), -snapshot.totalSpending)
                    Divider()
                    amount(String(localized: "Saldo"), snapshot.netCashflow).fontWeight(.semibold)
                    if !snapshot.cashbackTotals.isEmpty {
                        Divider()
                        ForEach(snapshot.cashbackTotals) { cashback in
                            PlainAdaptiveRow {
                                Text("Cashback").foregroundStyle(.secondary)
                            } trailing: {
                                Text(PrivacyAwareMoney.decimalString(cashback.amount, currency: cashback.currency, privacy: privacy)).monospacedDigit()
                            }
                        }
                        Text("Separat erfasst, nicht im Saldo enthalten.")
                            .font(AppTypography.sectionSubtitle).foregroundStyle(.secondary)
                    }
                    Button(action: onBookings) { PlainLinkLabel(title: String(localized: "Transaktionen")) }
                        .accessibilityIdentifier("analytics-balance-bookings")
                }
                .padding(AppSpacing.l)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func amount(_ label: String, _ value: Decimal) -> some View {
        PlainAdaptiveRow {
            Text(label)
        } trailing: {
            Text(PrivacyAwareMoney.signed(Money(amount: value, currency: snapshot.baseCurrency), privacy: privacy))
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
