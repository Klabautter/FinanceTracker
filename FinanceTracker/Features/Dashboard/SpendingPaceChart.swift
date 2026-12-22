import Charts
import SwiftUI

/// Auf beiden Plattformen bleibt die Monatszahl stehen. Die Linie zeigt den
/// Stand bis zum gewählten Tag, der Link darunter nur dessen Buchungen.
struct SpendingPaceChart: View {
    let model: DashboardModel
    let pace: SpendingPace
    let compact: Bool
    @Environment(PrivacyPresentationState.self) private var privacy

    var body: some View {
        let selection = model.selectedDay
        VStack(spacing: AppSpacing.s) {
            graph(selection)
            if let selection, !privacy.hidesAmounts {
                comparison(selection)
            }
        }
    }

    private func graph(_ selection: DashboardModel.Day?) -> some View {
        Chart {
            ForEach(pace.previous) { point in
                LineMark(
                    x: .value("Tag", point.day),
                    y: .value("Betrag", double(point.cumulative)),
                    series: .value("Reihe", "Vormonat")
                )
                .foregroundStyle(Color.secondary.opacity(compact ? 0.6 : 0.7))
                .lineStyle(compact
                    ? StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
                    : StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
                .interpolationMethod(.monotone)
            }
            ForEach(pace.current) { point in
                AreaMark(x: .value("Tag", point.day), y: .value("Betrag", double(point.cumulative)))
                    .foregroundStyle(LinearGradient(
                        colors: [AppPalette.spent.opacity(compact ? 0.28 : 0.22), AppPalette.spent.opacity(0)],
                        startPoint: .top, endPoint: .bottom
                    ))
                    .interpolationMethod(.monotone)
                LineMark(
                    x: .value("Tag", point.day),
                    y: .value("Betrag", double(point.cumulative)),
                    series: .value("Reihe", "Dieser Monat")
                )
                .foregroundStyle(AppPalette.spent)
                .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                .interpolationMethod(.monotone)
            }
            if let point = selection?.point ?? pace.current.last {
                PointMark(x: .value("Tag", point.day), y: .value("Betrag", double(point.cumulative)))
                    .foregroundStyle(AppPalette.spent)
                    .symbolSize(60)
            }
            if let selection {
                RuleMark(x: .value("Tag", selection.point.day))
                    .foregroundStyle(Color.secondary.opacity(0.45))
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
        }
        .chartXScale(domain: 1...max(pace.daysInCurrentMonth, pace.previous.count, 2))
        .chartXAxis {
            AxisMarks(values: [1, 8, 15, 22, 29]) { value in
                AxisValueLabel(collisionResolution: .disabled) {
                    if let day = value.as(Int.self) {
                        // iPhone: leiser, ohne Gitter unter der freien Kurve.
                        if compact {
                            Text("\(day).").font(AppTypography.compactMetadata)
                        } else {
                            Text("\(day).")
                        }
                    }
                }
                .foregroundStyle(Color.secondary)
            }
        }
        .chartYAxis {
            if !compact && !privacy.hidesAmounts {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 1, dash: [2, 4]))
                        .foregroundStyle(Color.primary.opacity(0.08))
                    AxisValueLabel().foregroundStyle(Color.secondary)
                }
            }
        }
        // Swift Charts setzt die Auswahl beim Loslassen zurück. Sie soll
        // erreichbar bleiben, auch wenn der Zeiger zum Link wandert.
        .chartXSelection(value: Binding(get: { model.selectedPaceDay }, set: { day in
            if let day { model.selectPaceDay(day) }
        }))
        .chartGesture { proxy in
            // Auf dem iPhone muss die ScrollView ein vertikales Wischen
            // vor dem Diagramm erkennen können. Ein Tipp wählt sofort.
            SpatialTapGesture().onEnded { proxy.selectXValue(at: $0.location.x) }
                .simultaneously(with: DragGesture(minimumDistance: compact ? 20 : 8).onChanged { drag in
                    guard abs(drag.translation.width) > abs(drag.translation.height) else { return }
                    proxy.selectXValue(at: drag.location.x)
                })
        }
        // Charts erzeugt eigene Elemente mit unmaskierten Werten. Die
        // Zusammenfassung ersetzt deshalb den gesamten Teilbaum.
        .accessibilityRepresentation {
            Text("Kumulierte Ausgaben dieses Monats im Vergleich zum Vormonat")
                .accessibilityValue(Text(accessibilityValue(selection)))
                .accessibilityAdjustableAction { direction in
                    guard let last = pace.current.last?.day else { return }
                    switch direction {
                    case .increment: model.selectPaceDay(min((model.selectedPaceDay ?? 0) + 1, last))
                    case .decrement: model.selectPaceDay(max((model.selectedPaceDay ?? (last + 1)) - 1, 1))
                    @unknown default: break
                    }
                }
        }
        .accessibilityIdentifier("home-pace-chart")
    }

    /// Auf der Kurve bleibt der gewählte Punkt frei. Beide Vergleichswerte
    /// stehen in derselben Reihenfolge wie die Legende.
    private func comparison(_ day: DashboardModel.Day) -> some View {
        let date = day.date.formatted(.dateTime.day().month(.abbreviated))
        let current = PrivacyAwareMoney.decimalString(day.point.cumulative, currency: day.currency, privacy: privacy)
        return PlainAdaptiveRow {
            Text("Bis \(date) · \(current)")
                .foregroundStyle(AppPalette.spent)
        } trailing: {
            if let previous = day.previous {
                Text("Vormonat \(PrivacyAwareMoney.decimalString(previous, currency: day.currency, privacy: privacy))")
                    .foregroundStyle(.secondary)
            }
        }
        .font(AppTypography.metadata)
        .monospacedDigit()
        .accessibilityHidden(true)
    }

    private func accessibilityValue(_ day: DashboardModel.Day?) -> String {
        if let day {
            let date = AppDateFormatter.day(day.date)
            if privacy.hidesAmounts { return date + ", " + String(localized: "Beträge verborgen") }
            let amount = PrivacyAwareMoney.accessibilityLabel(day.point.cumulative, currency: day.currency, privacy: privacy)
            let summary = String(localized: "Bis \(date) insgesamt \(amount)")
            guard let previous = day.previous else { return summary }
            let comparison = PrivacyAwareMoney.accessibilityLabel(previous, currency: day.currency, privacy: privacy)
            return summary + ", " + String(localized: "Vormonat \(comparison)")
        }
        guard !privacy.hidesAmounts else { return String(localized: "Beträge verborgen") }
        let current = PrivacyAwareMoney.accessibilityLabel(pace.currentTotal, currency: model.currency, privacy: privacy)
        guard let value = model.comparisonSpending else { return String(localized: "Bisher \(current)") }
        let previous = PrivacyAwareMoney.accessibilityLabel(value, currency: model.currency, privacy: privacy)
        return model.isShowingCurrentMonth
            ? String(localized: "Bisher \(current), Vormonat bis zum gleichen Tag \(previous)")
            : String(localized: "Gesamt \(current), Vormonat \(previous)")
    }

    private func double(_ amount: Decimal) -> Double {
        NSDecimalNumber(decimal: amount).doubleValue
    }
}

/// Das Menü ist auch mit Tastatur und ohne genaues Treffen eines
/// Datenpunkts bedienbar. Es bietet nur die Tage der blauen Linie an.
struct PaceDayFooter<Legend: View>: View {
    let model: DashboardModel
    let onOpenDay: (Date) -> Void
    @ViewBuilder let legend: () -> Legend
    @Environment(PrivacyPresentationState.self) private var privacy

    var body: some View {
        if let day = model.selectedDay {
            HStack(spacing: AppSpacing.s) {
                if day.bookings.count == 0 {
                    dayLabel(day)
                } else {
                    Button { onOpenDay(day.date) } label: {
                        dayLabel(day)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("home-day-bookings")
                }
                Button { model.selectPaceDay(nil) } label: {
                    Image(systemName: "xmark")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Tagesauswahl aufheben")
                .accessibilityIdentifier("home-day-clear")
            }
        } else {
            HStack(spacing: AppSpacing.s) {
                legend()
                Spacer(minLength: 0)
                Menu {
                    ForEach((model.spendingPace?.current ?? []).reversed()) { point in
                        if let date = model.paceDate(point.day) {
                            Button(AppDateFormatter.weekdayDay(date)) { model.selectPaceDay(point.day) }
                                .accessibilityIdentifier("home-day-option-\(point.day)")
                        }
                    }
                } label: {
                    Text("Tag wählen")
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .padding(.vertical, -10)
                .accessibilityLabel("Tag wählen")
                .accessibilityIdentifier("home-day-picker")
            }
        }
    }

    private func dayLabel(_ day: DashboardModel.Day) -> some View {
        let count = day.bookings.count
        let date = day.date.formatted(.dateTime.day().month(.abbreviated))
        return VStack(alignment: .leading, spacing: 2) {
            if count == 0 {
                Text("\(date) · Keine Transaktionen")
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: AppSpacing.xs) {
                    (count == 1 ? Text("1 Transaktion am \(date)") : Text("\(count) Transaktionen am \(date)"))
                        .fontWeight(.medium)
                    Image(systemName: "chevron.right")
                        .font(AppTypography.metadata.weight(.semibold))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(AppPalette.spent)
                if !day.bookings.spending.isEmpty {
                    Text(day.spendingText(privacy: privacy))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    Text(day.bookings.missingRate.isEmpty ? "Keine Ausgaben" : "Wechselkurs fehlt")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }
}

extension DashboardModel.Day {
    @MainActor
    func spendingText(privacy: PrivacyPresentationState) -> String {
        guard !privacy.hidesAmounts else { return String(localized: "Beträge verborgen") }
        let amount = PrivacyAwareMoney.decimalString(abs(point.daily), currency: currency, privacy: privacy)
        return point.daily < 0
            ? String(localized: "\(amount) mehr erstattet als ausgegeben")
            : String(localized: "Ausgegeben \(amount)")
    }
}
