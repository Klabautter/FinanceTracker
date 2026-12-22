import SwiftUI

// Bausteine der Leseseiten auf dem iPhone (Übersicht, Transaktionen, Plan,
// Analyse): weiße Fläche ohne Karten, fette Abschnittstitel, große Zahl
// ohne Cent. Formulare und Detailseiten zum Bearbeiten (Buchungsdetail,
// Einstellungen, Konten) bleiben gruppierte Listen wie in iOS üblich.

/// Bei wenig Platz wandert der zweite Teil unter den ersten. Ein langer
/// Betrag oder eine große Schrift verdrängt so weder Titel noch Aktion.
struct PlainAdaptiveRow<Leading: View, Trailing: View>: View {
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                leading().fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: AppSpacing.s)
                trailing().fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                leading()
                trailing()
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Abschnittskopf: fetter Titel, rechts optional eine Textaktion.
struct PlainSectionHeader<Accessory: View>: View {
    let title: String
    private let accessory: Accessory

    init(_ title: String, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.accessory = accessory()
    }

    var body: some View {
        PlainAdaptiveRow {
            Text(title)
                .font(AppTypography.groupTitle)
                .accessibilityAddTraits(.isHeader)
        } trailing: {
            accessory
                .font(.body)
                .foregroundStyle(AppPalette.brand)
                .buttonStyle(.plain)
        }
    }
}

extension PlainSectionHeader where Accessory == EmptyView {
    init(_ title: String) {
        self.init(title) { EmptyView() }
    }
}

extension PlainSectionHeader where Accessory == PlainSectionAction? {
    /// `actionAccessibilityLabel`: was die Aktion für VoiceOver öffnet, wenn
    /// der sichtbare Titel nur im Zusammenhang verständlich ist
    /// („Alle“ → „Alle Konten“).
    init(_ title: String, actionTitle: String?, actionAccessibilityLabel: String? = nil, action: (() -> Void)?) {
        self.init(title) {
            if let actionTitle, let action {
                PlainSectionAction(title: actionTitle, accessibilityLabel: actionAccessibilityLabel, action: action)
            }
        }
    }
}

/// Textknopf rechts im Abschnittskopf, mit eigener Ansage.
struct PlainSectionAction: View {
    let title: String
    var accessibilityLabel: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                .contentShape(Rectangle())
        }
            .accessibilityLabel(Text(accessibilityLabel ?? title))
    }
}

/// Das Zeilen-Zeichen aller iPhone-Listen: der Anfangsbuchstabe in der
/// Farbe der Kategorie, ohne Kreis und ohne Symbol. Ohne Kategorie
/// grau. Die Breite wächst mit der Schriftgröße, damit der Buchstabe bei
/// großer Schrift nicht abgeschnitten wird.
struct InitialMark: View {
    let name: String
    var color: Color?
    @ScaledMetric(relativeTo: .title3) private var width: CGFloat = 23

    var body: some View {
        Text(Self.initial(of: name))
            .font(.title3.weight(.bold))
            .foregroundStyle(color ?? Color.secondary.opacity(0.5))
            .frame(width: width, alignment: .leading)
            .accessibilityHidden(true)
    }

    /// Erster Buchstabe oder erste Ziffer des Namens.
    nonisolated static func initial(of name: String) -> String {
        guard let first = name.first(where: { $0.isLetter || $0.isNumber }) else { return "?" }
        return String(first).uppercased()
    }
}

/// Der Farbpunkt einer Kategorie. Einzige Stelle, die ihn zeichnet, damit
/// eine Kategorie überall gleich aussieht; ohne Kategorie grau.
struct CategoryDot: View {
    let category: Category?

    var body: some View {
        ColorDot(token: .token(for: category))
    }
}

/// Farbpunkt neben einem Namen (Konto, Kategorie, Tag).
struct ColorDot: View {
    static let size: CGFloat = 10
    let token: CategoryColorToken

    var body: some View {
        Circle()
            .fill(token.color)
            .frame(width: Self.size, height: Self.size)
            .accessibilityHidden(true)
    }
}

/// Textlink in Markenfarbe mit Pfeil („4 Vorschläge prüfen ›“).
struct PlainLinkLabel: View {
    let title: String
    var color: Color = AppPalette.brand

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
            Image(systemName: "chevron.right")
                .font(AppTypography.sectionSubtitle.weight(.semibold))
        }
        .font(.body.weight(.medium))
        .foregroundStyle(color)
    }
}

/// Die große Zahl einer Seite, bei Bedarf mit Nachkommastellen.
/// Das Währungszeichen steht kleiner neben der Zahl.
struct HeroAmountText: View {
    let value: Decimal
    let currency: CurrencyCode
    var tint: Color = .primary
    var showsFraction = false
    @Environment(PrivacyPresentationState.self) private var privacyState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @ScaledMetric(relativeTo: .largeTitle) var displaySize: CGFloat = 60
    @ScaledMetric(relativeTo: .title2) var currencySize: CGFloat = 32
    #endif

    private var metricFont: Font {
        #if os(iOS)
        .system(size: displaySize, weight: .bold)
        #else
        AppTypography.displayMetric
        #endif
    }

    private var currencyFont: Font {
        #if os(iOS)
        .system(size: currencySize, weight: .semibold)
        #else
        AppTypography.displayCurrency
        #endif
    }

    var body: some View {
        Group {
            if privacyState.hidesAmounts {
                Text(PrivacyAwareMoney.decimalString(value, currency: currency, privacy: privacyState))
                    .font(metricFont)
            } else {
                let parts = MoneyFormatter.amountParts(value, currency: currency, showsFraction: showsFraction)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if !parts.leading.isEmpty {
                        Text(parts.leading).font(currencyFont).foregroundStyle(.secondary)
                    }
                    Text(parts.number)
                        .font(metricFont)
                        .contentTransition(.numericText())
                    if !parts.trailing.isEmpty {
                        Text(parts.trailing).font(currencyFont).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .tracking(-1.5)
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .foregroundStyle(tint)
        // Neue Werte (Aktualisieren, Monatswechsel) rollen auf die Zahl.
        .animation(reduceMotion ? nil : .snappy, value: value)
        .accessibilityLabel(PrivacyAwareMoney.accessibilityLabel(value, currency: currency, privacy: privacyState))
    }
}

/// Kopf einer Detailseite auf dem iPhone (Wiederkehrendes, Sammlung): wie
/// die Köpfe der Leseseiten eine leise Zeile, darunter groß und linksbündig
/// der Betrag mit Cent, optional eine Statuszeile. Kein Symbol, keine Karte.
struct PlainDetailHero: View {
    let label: String
    /// Fertig formatierter Betrag (Privatsphäre bereits berücksichtigt).
    let amount: String
    var amountTint: Color = .primary
    var status: String?
    var statusSystemImage: String?
    var statusTint: Color = .secondary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.body)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Text(amount)
                .font(AppTypography.heroMetric)
                .tracking(-1)
                .monospacedDigit()
                .foregroundStyle(amountTint)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            if let status {
                HStack(spacing: 6) {
                    if let statusSystemImage {
                        Image(systemName: statusSystemImage).imageScale(.small)
                    }
                    Text(status)
                }
                .font(.subheadline)
                .foregroundStyle(statusTint)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, AppSpacing.s)
        .accessibilityElement(children: .combine)
    }
}

/// Eine Kennzahl in einer `PlainFactStrip`.
struct PlainFact: Identifiable {
    let label: String
    let value: String
    var tint: Color = .primary
    /// Vorgelesener Wert, wenn er vom angezeigten abweicht.
    var accessibilityValue: String?

    var id: String { label }
}

/// Zwei bis drei Kennzahlen nebeneinander, ohne Karte: kleines Etikett,
/// darunter der Wert. Bei sehr großer Schrift untereinander als Zeilen.
struct PlainFactStrip: View {
    let facts: [PlainFact]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: AppSpacing.s) {
                ForEach(facts) { fact in
                    PlainAdaptiveRow {
                        Text(fact.label).foregroundStyle(.secondary)
                    } trailing: {
                        Text(fact.value).fontWeight(.semibold).monospacedDigit().foregroundStyle(fact.tint)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(fact.label)
                    .accessibilityValue(fact.accessibilityValue ?? fact.value)
                }
            }
        } else {
            HStack(alignment: .top, spacing: AppSpacing.m) {
                ForEach(facts) { fact in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(fact.label)
                            .font(AppTypography.sectionSubtitle)
                            .foregroundStyle(.secondary)
                        Text(fact.value)
                            .font(AppTypography.metric)
                            .monospacedDigit()
                            .foregroundStyle(fact.tint)
                            .minimumScaleFactor(0.7)
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(fact.label)
                    .accessibilityValue(fact.accessibilityValue ?? fact.value)
                }
            }
        }
    }
}

extension View {
    /// Beträge: Systemschrift mit gleich breiten Ziffern.
    func amountStyle(_ font: Font = AppTypography.rowAmount) -> some View {
        self
            .font(font)
            .monospacedDigit()
    }

    /// Listenzeile auf weißer Fläche: ohne Trennlinie und Hintergrund, mit
    /// dem Seitenrand der Übersicht.
    func plainListRow() -> some View {
        self
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(
                top: 0,
                leading: AppLayout.pageHorizontalPadding,
                bottom: 0,
                trailing: AppLayout.pageHorizontalPadding
            ))
    }
}
