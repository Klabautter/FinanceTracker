import Foundation

/// Locale-aware Währungsformatierung (WP2).
///
/// FormatStyle-basiert: value-typ, thread-safe, kein mutable Formatter-Cache
/// und nicht an den MainActor gebunden. Keine Business-Konvertierung:
/// der Betrag wird nur dargestellt.
enum MoneyFormatter {
    static func string(_ money: Money, locale: Locale = .current) -> String {
        decimalString(money.amount, currency: money.currency, locale: locale)
    }

    static func signed(_ money: Money, locale: Locale = .current) -> String {
        if money.isNegative {
            return string(money, locale: locale)
        }
        return "+" + string(Money(amount: money.amount, currency: money.currency), locale: locale)
    }

    static func decimalString(
        _ value: Decimal,
        currency: CurrencyCode,
        locale: Locale = .current
    ) -> String {
        let style = Decimal.FormatStyle.Currency(
            code: currency.rawValue,
            locale: locale
        )
        // Typografisches Minus (U+2212) statt Bindestrich: gleiche Breite wie
        // „+“, damit Beträge in Listen und Summen einheitlich aussehen.
        return value.formatted(style).replacingOccurrences(of: "-", with: minusSign)
    }

    /// Großer Betrag, zerlegt in Zahl und
    /// Währungszeichen, damit das Zeichen kleiner gesetzt werden kann
    /// („1.240“ + „€“, „$“ + „1,240“). Nur Darstellung: gerundet wird für die
    /// Anzeige, nie für Berechnungen.
    struct AmountParts: Equatable, Sendable {
        let leading: String
        let number: String
        let trailing: String
    }

    static func amountParts(
        _ value: Decimal,
        currency: CurrencyCode,
        showsFraction: Bool,
        locale: Locale = .current
    ) -> AmountParts {
        let text = showsFraction
            ? decimalString(value, currency: currency, locale: locale)
            : wholeString(value, currency: currency, locale: locale)
        guard let first = text.firstIndex(where: { $0.isNumber }),
              let last = text.lastIndex(where: { $0.isNumber }) else {
            return AmountParts(leading: "", number: text, trailing: "")
        }
        // Das Minus gehört zur Zahl, auch wenn es vor dem Zeichen steht („−$1,241“).
        var prefix = String(text[..<first])
        let isNegative = prefix.contains(minusSign)
        prefix = prefix.replacingOccurrences(of: minusSign, with: "")
        return AmountParts(
            leading: prefix.trimmingCharacters(in: .whitespaces),
            number: (isNegative ? minusSign : "") + String(text[first...last]),
            trailing: String(text[text.index(after: last)...]).trimmingCharacters(in: .whitespaces)
        )
    }

    /// „1.240 €“: Betrag ohne Nachkommastellen, nur für die Anzeige.
    static func wholeString(
        _ value: Decimal,
        currency: CurrencyCode,
        locale: Locale = .current
    ) -> String {
        let style = Decimal.FormatStyle.Currency(code: currency.rawValue, locale: locale)
            .precision(.fractionLength(0))
        return value.formatted(style).replacingOccurrences(of: "-", with: minusSign)
    }

    /// Typografisches Minuszeichen aller angezeigten Beträge.
    static let minusSign = "\u{2212}"
}
