import SwiftUI

/// Inhalte der Widgets (Roadmap 10.4). Reine SwiftUI-Ansichten ohne
/// WidgetKit, damit App-Tests sie rendern können; die Widget-Erweiterung
/// legt nur Rahmen und Hintergrund darum. Diese Datei gehört zur App und
/// zur Widget-Erweiterung.
enum WidgetFormatting {
    /// Typografisches Minus wie `MoneyFormatter.minusSign`; die Widget-
    /// Erweiterung kompiliert den App-Formatierer nicht mit.
    static let minusSign = "\u{2212}"

    static func amount(_ value: Decimal, currency: String, hidden: Bool) -> String {
        guard !hidden else { return "•••" }
        return value.formatted(.currency(code: currency).precision(.fractionLength(0)))
            .replacingOccurrences(of: "-", with: minusSign)
    }

    /// Wert für VoiceOver: Ausgaben von Limit, bei Überschreitung zusätzlich
    /// „überschritten“, damit der Zustand nicht nur an der Farbe hängt.
    static func budgetAccessibilityValue(_ line: WidgetSnapshot.BudgetLine, hidden: Bool) -> String {
        let spent = amount(line.spent, currency: line.currency, hidden: hidden)
        let limit = amount(line.limit, currency: line.currency, hidden: hidden)
        let base = String(localized: "\(spent) von \(limit)")
        guard line.isOverBudget else { return base }
        return base + ", " + String(localized: "überschritten")
    }
}

extension WidgetSnapshot.BudgetLine {
    /// Ausgaben über dem Limit (nicht nur rechnerisch über 100 % bei Limit 0).
    var isOverBudget: Bool { spent > limit }

    /// Wie in der App: die Farbe der Kategorie, sonst das Blau von
    /// „Ausgegeben“ (auch bei einem Stand ohne `colorToken`).
    var colorValues: AppPaletteValues.Pair {
        colorToken.flatMap(CategoryColorToken.init(rawValue:))?.values ?? AppPaletteValues.accent
    }

    var barColorValues: AppPaletteValues.Pair {
        isOverBudget ? AppPaletteValues.critical : colorValues
    }
}

/// Klein: was vom Betrag im Plan noch frei ist und die bisherigen Ausgaben.
struct AvailableWidgetContent: View {
    let snapshot: WidgetSnapshot?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Frei", systemImage: "calendar")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if let snapshot {
                if let available = snapshot.availableUntilMonthEnd {
                    Text(WidgetFormatting.amount(abs(available), currency: snapshot.currency, hidden: snapshot.hidesAmounts))
                        .font(.title2.weight(.semibold).monospacedDigit())
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                    // Wie im Plan: positive Zahl, der Text nennt die Richtung.
                    (available < 0
                        ? Text("über dem Betrag im Plan")
                        : snapshot.availableUntilSalary == true ? Text("bis zum Gehalt") : Text("bis Monatsende"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if let excluded = snapshot.excludedCurrencies, !excluded.isEmpty {
                        Text("Ohne \(excluded.joined(separator: ", "))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    (snapshot.isPlanIncomplete == true
                        ? Text("Planungsdaten sind derzeit unvollständig.")
                        : Text("Im Plan ist kein Betrag eingetragen."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Text("Ausgegeben \(WidgetFormatting.amount(snapshot.monthSpending, currency: snapshot.currency, hidden: snapshot.hidesAmounts))")
                    .font(.caption.monospacedDigit())
                    .lineLimit(1)
                Text(snapshot.updatedAt, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                Spacer(minLength: 0)
                Text("FinanceTracker öffnen, um das Widget zu füllen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }
}

/// Mittel: die drei Budgets, die am meisten Aufmerksamkeit brauchen.
struct BudgetsWidgetContent: View {
    let snapshot: WidgetSnapshot?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Budgets", systemImage: "chart.pie")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if let snapshot, !snapshot.budgets.isEmpty {
                ForEach(snapshot.budgets) { line in
                    WidgetBudgetRow(line: line, hidesAmounts: snapshot.hidesAmounts)
                }
                Spacer(minLength: 0)
            } else if let snapshot {
                Spacer(minLength: 0)
                (snapshot.isPlanIncomplete == true
                    ? Text("Planungsdaten sind derzeit unvollständig.")
                    : Text("Noch keine Budgets."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Spacer(minLength: 0)
                Text("FinanceTracker öffnen, um das Widget zu füllen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Eine Budgetzeile des Widgets: Name, Beträge, Balken und EIN
/// VoiceOver-Element, dessen Wert eine Überschreitung als Text nennt.
/// Eigene Ansicht, damit Tests ihren Body prüfen können.
struct WidgetBudgetRow: View {
    let line: WidgetSnapshot.BudgetLine
    let hidesAmounts: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Label {
                    Text(line.name)
                } icon: {
                    Image(systemName: line.systemIconName).foregroundStyle(Color(line.colorValues))
                }
                    .font(.caption)
                    .lineLimit(1)
                Spacer()
                Text("\(WidgetFormatting.amount(line.spent, currency: line.currency, hidden: hidesAmounts)) / \(WidgetFormatting.amount(line.limit, currency: line.currency, hidden: hidesAmounts))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            WidgetProgressBar(line: line)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(line.name)
        .accessibilityValue(WidgetFormatting.budgetAccessibilityValue(line, hidden: hidesAmounts))
    }
}

/// Schlichter Fortschrittsbalken in Kategoriefarbe, rot nur über dem Limit.
/// Für VoiceOver ausgeblendet; die Zeile nennt „überschritten“ als Text.
struct WidgetProgressBar: View {
    let line: WidgetSnapshot.BudgetLine

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule()
                    .fill(Color(line.barColorValues))
                    .frame(width: proxy.size.width * min(max(line.fraction, 0), 1))
            }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}
