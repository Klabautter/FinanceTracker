import Charts
import SwiftUI

/// Gemeinsame Balkenbreite für Einnahmen und Ausgaben je Monat (Mac und iPhone).
enum CashflowBarLayout {
    static func span(monthCount: Int) -> MarkDimension {
        switch monthCount {
        case ...2: .ratio(0.32)
        case 3...4: .ratio(0.48)
        case 5...6: .ratio(0.62)
        default: .ratio(0.76)
        }
    }
}

#if os(iOS)

/// Kompaktes Monats-Balkendiagramm (Einnahmen und Ausgaben nebeneinander)
/// für die iPhone-Analyse mit Monatsauswahl per Tipp oder Menü.
struct AnalyticsMonthChart: View {
    let points: [MonthlyCashflowPoint]
    let currency: CurrencyCode
    let selectedMonth: Date?
    let onSelect: (Date?) -> Void

    @Environment(PrivacyPresentationState.self) private var privacyState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale

    private static let incomeColor = Color(light: 0x57B584, dark: 0x64C793)
    private static let expenseColor = Color(light: 0xE77B7C, dark: 0xF08B8C)
    private static let chartHeight: CGFloat = 130
    private static let privacyPlaceholderValue: Double = 0.55

    private enum BarSeries: String, Plottable {
        case income
        case spending
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.s) {
            headerRow
            if !points.isEmpty {
                chartView
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: selectedMonth)
    }

    // MARK: - Kopfzeile (Legende + Monatsauswahl)

    private var headerRow: some View {
        PlainAdaptiveRow {
            legend
        } trailing: {
            monthControl
        }
    }

    private var legend: some View {
        HStack(spacing: AppSpacing.m) {
            legendItem(color: Self.incomeColor, title: String(localized: "Einnahmen"))
            legendItem(color: Self.expenseColor, title: String(localized: "Ausgaben"))
        }
        .accessibilityHidden(true)
    }

    private func legendItem(color: Color, title: String) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(title)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var monthControl: some View {
        if selectedMonth != nil {
            Button {
                onSelect(nil)
            } label: {
                Text("Alle Monate")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AppPalette.brand)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .padding(.vertical, -10)
            .accessibilityHint("Hebt die Monatsauswahl auf")
            .accessibilityIdentifier("analytics-month-clear")
        } else if !points.isEmpty {
            Menu {
                ForEach(descendingPoints) { point in
                    let monthNumber = calendar.component(.month, from: point.monthStart)
                    Button(AppDateFormatter.monthYear(point.monthStart, locale: locale)) {
                        onSelect(point.monthStart)
                    }
                    .accessibilityIdentifier("analytics-month-option-\(monthNumber)")
                }
            } label: {
                HStack(spacing: 3) {
                    Text("Monat wählen")
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .accessibilityHidden(true)
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(AppPalette.brand)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .padding(.vertical, -10)
            .accessibilityLabel("Monat wählen")
            .accessibilityIdentifier("analytics-month-picker")
        }
    }

    // MARK: - Balkendiagramm

    private var chartView: some View {
        let keys = monthKeys
        let lookup = Dictionary(zip(keys, points), uniquingKeysWith: { first, _ in first })
        let hidesAmounts = privacyState.hidesAmounts

        return applyYScale(to:
            Chart {
                ForEach(points) { point in
                    let key = monthKey(for: point.monthStart)
                    let incomeValue = hidesAmounts ? Self.privacyPlaceholderValue : Self.chartDouble(point.income)
                    let spendingValue = hidesAmounts ? Self.privacyPlaceholderValue : Self.chartDouble(point.spending)
                    let opacity = barOpacity(for: point)

                    BarMark(
                        x: .value("Monat", key),
                        y: .value("Betrag", incomeValue)
                    )
                    .position(by: .value("Art", BarSeries.income), axis: .horizontal, span: barSpan)
                    .foregroundStyle(hidesAmounts ? AppFill.track : Self.incomeColor)
                    .opacity(opacity)
                    .cornerRadius(3)

                    BarMark(
                        x: .value("Monat", key),
                        y: .value("Betrag", spendingValue)
                    )
                    .position(by: .value("Art", BarSeries.spending), axis: .horizontal, span: barSpan)
                    .foregroundStyle(hidesAmounts ? AppFill.track : Self.expenseColor)
                    .opacity(opacity)
                    .cornerRadius(3)
                }

                RuleMark(y: .value("Null", 0))
                    .foregroundStyle(Color.primary.opacity(0.16))
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
            .chartXScale(domain: keys)
            .chartLegend(.hidden)
            .chartYAxis {
                if !hidesAmounts {
                    AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 1, dash: [2, 4]))
                            .foregroundStyle(Color.primary.opacity(0.08))
                        AxisValueLabel {
                            if let number = value.as(Double.self) {
                                Text(axisLabel(for: number))
                                    .font(AppTypography.chartAxis)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: keys) { value in
                    AxisValueLabel(centered: true) {
                        if let key = value.as(String.self), let point = lookup[key] {
                            Text(shortMonthLabel(for: point.monthStart))
                                .font(AppTypography.chartAxis)
                                .fontWeight(isSelected(point) ? .semibold : .medium)
                                .foregroundStyle(monthLabelColor(for: point))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    if let plotAnchor = proxy.plotFrame {
                        let frame = geometry[plotAnchor]
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { location in
                                handleTap(at: location, proxy: proxy, plotFrame: frame, lookup: lookup)
                            }
                    }
                }
            }
        )
        .frame(height: Self.chartHeight)
        // Swift Charts erzeugt eigene A11y-Elemente mit Rohwerten. Die eigene
        // Repräsentation schützt den Privacy-Modus und macht jeden Monat direkt
        // über VoiceOver auswählbar.
        .accessibilityRepresentation {
            HStack(spacing: 0) {
                ForEach(points) { point in
                    Button(accessibilityLabel(for: point)) {
                        onSelect(point.monthStart)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityAddTraits(isSelected(point) ? .isSelected : [])
                    .accessibilityHint(
                        isSelected(point)
                            ? String(localized: "Auswahl aufheben")
                            : String(localized: "Monat auswählen")
                    )
                }
            }
        }
        .accessibilityIdentifier("analytics-month-chart")
    }

    @ViewBuilder
    private func applyYScale<Content: View>(to content: Content) -> some View {
        if privacyState.hidesAmounts || allValuesAreZero {
            content.chartYScale(domain: 0...1)
        } else {
            content
        }
    }

    // MARK: - Interaktion & Darstellung

    private func handleTap(
        at location: CGPoint,
        proxy: ChartProxy,
        plotFrame: CGRect,
        lookup: [String: MonthlyCashflowPoint]
    ) {
        guard plotFrame.width > 0, !points.isEmpty else { return }
        let plotX = location.x - plotFrame.minX
        guard plotX >= -8, plotX <= plotFrame.width + 8 else { return }

        let clampedX = min(max(plotX, 0), plotFrame.width)
        if let key: String = proxy.value(atX: clampedX), let point = lookup[key] {
            onSelect(point.monthStart)
            return
        }

        if let nearest = points.min(by: { lhs, rhs in
            let lhsDistance = proxy.position(forX: monthKey(for: lhs.monthStart)).map { abs($0 - clampedX) } ?? .infinity
            let rhsDistance = proxy.position(forX: monthKey(for: rhs.monthStart)).map { abs($0 - clampedX) } ?? .infinity
            return lhsDistance < rhsDistance
        }) {
            onSelect(nearest.monthStart)
        }
    }

    private var descendingPoints: [MonthlyCashflowPoint] {
        points.sorted { $0.monthStart > $1.monthStart }
    }

    private var monthKeys: [String] {
        points.map { monthKey(for: $0.monthStart) }
    }

    private var allValuesAreZero: Bool {
        points.allSatisfy { $0.income == 0 && $0.spending == 0 }
    }

    private var barSpan: MarkDimension {
        CashflowBarLayout.span(monthCount: points.count)
    }

    private func isSelected(_ point: MonthlyCashflowPoint) -> Bool {
        guard let selectedMonth else { return false }
        return calendar.isDate(point.monthStart, equalTo: selectedMonth, toGranularity: .month)
    }

    private func barOpacity(for point: MonthlyCashflowPoint) -> Double {
        guard selectedMonth != nil else { return 1 }
        return isSelected(point) ? 1 : 0.3
    }

    private func monthLabelColor(for point: MonthlyCashflowPoint) -> Color {
        guard selectedMonth != nil else { return .secondary }
        return isSelected(point) ? AppPalette.brand : .secondary.opacity(0.65)
    }

    private func monthKey(for date: Date) -> String {
        let components = calendar.dateComponents([.year, .month], from: date)
        return "\(components.year ?? 0)-\(components.month ?? 0)"
    }

    private func shortMonthLabel(for date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).locale(locale))
            .replacingOccurrences(of: ".", with: "")
    }

    private func axisLabel(for value: Double) -> String {
        if value == 0 { return "0" }
        let formatted: String
        if abs(value) >= 10_000 {
            formatted = value.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)).locale(locale))
        } else {
            formatted = value.formatted(.number.precision(.fractionLength(0...2)).locale(locale))
        }
        return formatted.replacingOccurrences(of: "-", with: MoneyFormatter.minusSign)
    }

    private func accessibilityLabel(for point: MonthlyCashflowPoint) -> String {
        let month = AppDateFormatter.monthYear(point.monthStart, locale: locale)
        guard !privacyState.hidesAmounts else {
            return String(localized: "\(month): Beträge verborgen")
        }
        let income = PrivacyAwareMoney.accessibilityLabel(point.income, currency: currency, privacy: privacyState)
        let spending = PrivacyAwareMoney.accessibilityLabel(point.spending, currency: currency, privacy: privacyState)
        return String(localized: "\(month): Einnahmen \(income), Ausgaben \(spending)")
    }

    private static func chartDouble(_ amount: Decimal) -> Double {
        NSDecimalNumber(decimal: amount).doubleValue
    }
}
#endif
