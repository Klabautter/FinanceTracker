import SwiftUI

/// WP4 (§29): Wiederverwendbares Decimal-Eingabefeld.
///
/// Trennt Display-Formatierung von Edit-Input: das Feld führt einen
/// reinen Zahlen-String (kein Währungssymbol im editierbaren Wert) und
/// schreibt geparste Werte in ein typed `Decimal?`-Binding. Unparsebare
/// Eingaben werden als sichtbarer Validierungsfehler angezeigt, niemals
/// still ignoriert (§38).
struct DecimalInputField: View {

    let title: String
    /// Währung hinter dem Feld: ohne sie liest sich „985“ wie eine Zahl,
    /// nicht wie ein Betrag.
    var currency: CurrencyCode?
    @Binding var value: Decimal?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(title) {
                HStack(spacing: 4) {
                    field
                    if let currency {
                        Text(verbatim: Self.currencySymbol(currency))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
            }

            if isInvalid {
                Label("Bitte einen gültigen Betrag eingeben.", systemImage: "exclamationmark.triangle")
                    .font(AppTypography.metadata)
                    .foregroundStyle(AppPalette.critical)
            } else {
                DecimalInputEcho(text: text)
            }
        }
    }

    private var field: some View {
        TextField(fieldTitle, text: $text, prompt: Text(verbatim: Self.display(0)))
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            #if os(iOS)
            .keyboardType(.decimalPad)
            #else
            .accessibilityLabel(title)
            .frame(maxWidth: 160)
            #endif
            .onChange(of: text) { _, newValue in
                syncValue(from: newValue)
            }
            .onChange(of: value) { _, newValue in
                syncText(from: newValue)
            }
    }

    /// Auf iOS benennt `LabeledContent` das Feld bereits; ein eigener Titel
    /// ließe VoiceOver „Betrag, Betrag“ lesen.
    private var fieldTitle: String {
        #if os(iOS)
        ""
        #else
        title
        #endif
    }

    @State private var text: String = ""
    @State private var isInvalid = false

    /// Initialisiert das Feld mit dem Rohwert (ohne Währungssymbol).
    init(title: String, currency: CurrencyCode? = nil, value: Binding<Decimal?>) {
        self.title = title
        self.currency = currency
        _value = value
        if let initial = value.wrappedValue {
            _text = State(initialValue: Self.editText(initial))
        }
    }

    private func syncValue(from newValue: String) {
        guard !newValue.trimmingCharacters(in: .whitespaces).isEmpty else {
            value = nil
            isInvalid = false
            return
        }
        if let parsed = Self.parse(newValue) {
            value = parsed
            isInvalid = false
        } else {
            // §38: Invalid → Save blockieren (value = nil) und sichtbaren
            // Fehler zeigen. Kein stiller Fallback auf den alten Wert.
            value = nil
            isInvalid = true
        }
    }

    /// Externe Wert-Änderungen (z. B. Load im Sheet `.task`) ziehen den
    /// Text nach, aber nur, wenn der Text den Wert nicht bereits
    /// repräsentiert (kein Cursor-Sprung während der Eingabe).
    private func syncText(from newValue: Decimal?) {
        if let newValue {
            if Self.parse(text) != newValue {
                text = Self.editText(newValue)
            }
            isInvalid = false
        } else if Self.parse(text) != nil {
            text = ""
            isInvalid = false
        }
    }

    /// Dezimaltrenner der Systemsprache: „1.500" ist auf Deutsch 1500.
    nonisolated static func parse(_ text: String, locale: Locale = .current) -> Decimal? {
        DecimalParser.parse(text, decimalSeparator: locale.decimalSeparator?.first)
    }

    /// Bearbeitbarer Text im Format der Systemsprache, ohne Tausenderpunkte,
    /// mit zwei Nachkommastellen wie überall sonst („985,00“).
    nonisolated static func editText(
        _ value: Decimal, locale: Locale = .current, maximumFractionDigits: Int = 8
    ) -> String {
        value.formatted(.number.locale(locale).grouping(.never).precision(.fractionLength(2...maximumFractionDigits)))
    }

    /// „€“, „$“ … im Format der Systemsprache; sonst der ISO-Code.
    nonisolated static func currencySymbol(_ currency: CurrencyCode, locale: Locale = .current) -> String {
        var components = Locale.Components(locale: locale)
        components.currency = Locale.Currency(currency.rawValue)
        return Locale(components: components).currencySymbol ?? currency.rawValue
    }

    nonisolated static func display(_ value: Decimal, locale: Locale = .current) -> String {
        value.formatted(.number.locale(locale).precision(.fractionLength(2)))
    }

    /// Nur bei Trennzeichen lohnt der Hinweis; „500" versteht jeder. Steht
    /// der Betrag schon vollständig da, wäre er doppelt.
    nonisolated static func needsEcho(_ text: String, locale: Locale = .current) -> Bool {
        guard text.contains(",") || text.contains("."), let value = parse(text, locale: locale) else { return false }
        return text != editText(value, locale: locale) && text != display(value, locale: locale)
    }
}

/// Zeigt unter einem freien Betragsfeld, wie die Eingabe verstanden wurde
/// („1.500" → „= 1.500,00"). Für Felder, die ihren Text selbst halten
/// (neue Buchung, eigener Plan-Betrag) und deshalb nicht
/// `DecimalInputField` verwenden.
struct DecimalInputEcho: View {
    let text: String
    var locale: Locale = .current

    var body: some View {
        if DecimalInputField.needsEcho(text, locale: locale), let value = DecimalInputField.parse(text, locale: locale) {
            let shown = DecimalInputField.display(value, locale: locale)
            Text("= \(shown)")
                .font(AppTypography.metadata)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text("Verstanden als \(shown)"))
        }
    }
}
