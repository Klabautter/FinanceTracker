import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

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
}

/// Signalfarben der Widgets. Dieselben kontrastgeprüften Hex-Werte wie
/// `AppPaletteValues` (`PaletteContrastTests`); hier dupliziert, weil die
/// Widget-Erweiterung die Design-Tokens nicht mitkompiliert. Ein Test
/// (`Prio2DesignAndA11yTests`) hält beide Stellen gleich.
enum WidgetPalette {
    struct Pair: Equatable, Sendable {
        let light: UInt32
        let dark: UInt32
    }

    #if os(iOS)
    static let positiveValues = Pair(light: 0x1F7A4A, dark: 0x4FCF8B)
    static let criticalValues = Pair(light: 0xC43D3F, dark: 0xFF8A82)
    static let warningValues = Pair(light: 0x935A0C, dark: 0xF2B04D)
    #else
    static let positiveValues = Pair(light: 0x137A3A, dark: 0x34D17A)
    static let criticalValues = Pair(light: 0xC92A2D, dark: 0xFF6161)
    static let warningValues = Pair(light: 0xA65400, dark: 0xFFAD33)
    #endif

    static let positive = adaptive(positiveValues)
    static let critical = adaptive(criticalValues)
    static let warning = adaptive(warningValues)

    private static func adaptive(_ pair: Pair) -> Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(cgColor: cgColor(isDark ? pair.dark : pair.light)) ?? .labelColor
        })
        #elseif os(iOS)
        Color(uiColor: UIColor { traits in
            UIColor(cgColor: cgColor(traits.userInterfaceStyle == .dark ? pair.dark : pair.light))
        })
        #else
        Color(cgColor: cgColor(pair.light))
        #endif
    }

    private static func cgColor(_ hex: UInt32) -> CGColor {
        CGColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

/// Klein: was vom Betrag im Plan noch frei ist und die bisherigen Ausgaben.
struct AvailableWidgetContent: View {
    let snapshot: WidgetSnapshot?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Verfügbar", systemImage: "calendar")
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
                    Text("Im Plan ist kein Betrag verfügbar.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Text("Ausgaben \(WidgetFormatting.amount(snapshot.monthSpending, currency: snapshot.currency, hidden: snapshot.hidesAmounts))")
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
            } else if snapshot != nil {
                Spacer(minLength: 0)
                Text("Noch keine Budgets.")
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
                Label(line.name, systemImage: line.systemIconName)
                    .font(.caption)
                    .lineLimit(1)
                Spacer()
                Text("\(WidgetFormatting.amount(line.spent, currency: line.currency, hidden: hidesAmounts)) / \(WidgetFormatting.amount(line.limit, currency: line.currency, hidden: hidesAmounts))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            WidgetProgressBar(fraction: line.fraction)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(line.name)
        .accessibilityValue(WidgetFormatting.budgetAccessibilityValue(line, hidden: hidesAmounts))
    }
}

/// Schlichter Fortschrittsbalken: rot über dem Limit, orange ab 85 %.
/// Für VoiceOver ausgeblendet; die Zeile nennt „überschritten“ als Text.
struct WidgetProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule()
                    .fill(fraction > 1 ? WidgetPalette.critical : fraction >= 0.85 ? WidgetPalette.warning : WidgetPalette.positive)
                    .frame(width: proxy.size.width * min(max(fraction, 0), 1))
            }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}
