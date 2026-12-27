import Foundation

/// Währungszeichen, wie Banken und Apple sie schreiben. Eine Tabelle für
/// Datei-Import und Zahlungsmitteilungen: „R$" ist überall Real, nie Dollar.
enum CurrencySymbols {
    /// Zeichen mit Länderkürzel, längere zuerst: „US$" steckt nicht in „S$".
    static let prefixed: [(symbol: String, code: String)] = [
        ("US$", "USD"), ("CA$", "CAD"), ("AU$", "AUD"), ("NZ$", "NZD"), ("HK$", "HKD"),
        ("NT$", "TWD"), ("MX$", "MXN"), ("SG$", "SGD"), ("CN¥", "CNY"), ("JP¥", "JPY"),
        ("C$", "CAD"), ("A$", "AUD"), ("S$", "SGD"), ("R$", "BRL")
    ]

    /// Zeichen, die nur zu einer Währung gehören.
    static let unique: [Character: String] = [
        "€": "EUR", "£": "GBP", "₹": "INR", "₽": "RUB", "₺": "TRY", "₩": "KRW", "₪": "ILS",
        "₫": "VND", "฿": "THB", "₴": "UAH", "₸": "KZT", "₱": "PHP"
    ]

    private static let dollarCurrencies: Set<String> = ["USD", "CAD", "AUD", "NZD", "HKD", "SGD", "MXN", "TWD"]

    /// Ein „$" ohne Kürzel meint auf einem Konto in kanadischen Dollar diese,
    /// sonst US-Dollar.
    static func dollar(in context: CurrencyCode) -> CurrencyCode {
        dollarCurrencies.contains(context.rawValue) ? context : .usd
    }
}
