import Foundation

/// Was eine Buchungsart aus einem Export bedeutet, unabhängig von Bank und
/// Sprache. Bestimmt Art und Vorzeichen der importierten Buchung.
enum TransactionTypeMeaning: String, Codable, Sendable, CaseIterable, Identifiable {
    case expense
    case income
    case transfer
    case refund
    case cashback
    case fee

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .expense: String(localized: "Ausgabe")
        case .income: String(localized: "Einnahme")
        case .transfer: String(localized: "Umbuchung")
        case .refund: String(localized: "Erstattung")
        case .cashback: String(localized: "Cashback")
        case .fee: String(localized: "Gebühr")
        }
    }

    /// Art und Betrag einer Zeile, immer zusammen: In einer Datei ohne
    /// Vorzeichen gibt die Art die Richtung vor, sonst gilt sie nur, wenn
    /// das Vorzeichen zu ihr passt.
    func applied(to money: Money, fileHasSigns: Bool) -> (kind: TransactionKind, money: Money) {
        guard fileHasSigns else { return (kind, signed(money)) }
        return (agrees(withSignOf: money) ? kind : .unknown, money)
    }

    /// Passt das Vorzeichen einer vorzeichenbehafteten Datei zur Art? Eine
    /// Gutschrift mit „Kartenzahlung" ist keine Ausgabe: dann entscheidet
    /// das Vorzeichen, nicht das Wort.
    private func agrees(withSignOf money: Money) -> Bool {
        isOutflow.map { $0 ? money.amount <= 0 : money.amount >= 0 } ?? true
    }

    /// Ob Geld abgeht (`true`) oder ankommt; eine Umbuchung kann beides sein.
    var isOutflow: Bool? {
        switch self {
        case .expense, .fee: true
        case .income, .refund, .cashback: false
        case .transfer: nil
        }
    }

    private var kind: TransactionKind {
        switch self {
        case .expense: .purchase
        case .income: .income
        case .transfer: .transfer
        case .refund: .refund
        case .cashback: .cashback
        case .fee: .fee
        }
    }

    /// Für Dateien ohne Vorzeichen (alle Beträge positiv, die Richtung steht
    /// in der Art): Ausgaben und Gebühren gehen ab, Einnahmen, Erstattungen
    /// und Cashback kommen an. Bei Umbuchungen bleibt der Betrag, wie er ist.
    private func signed(_ money: Money) -> Money {
        guard let isOutflow else { return money }
        return Money(amount: isOutflow ? -abs(money.amount) : abs(money.amount), currency: money.currency)
    }
}

/// Buchungsarten, wie Banken und Kartenanbieter sie auf Deutsch und Englisch
/// in ihre Exporte schreiben („Card purchase", „card_spend",
/// „Kartenzahlung", „Einzahlung", „Saveback"). Unbekanntes ergibt `nil`:
/// Die Import-Vorschau fragt dann nach, statt zu raten (#17).
///
/// Bewusst nicht enthalten sind mehrdeutige Arten: „Überweisung" und
/// „Transfer" sind auf dem Girokonto meist Zahlungen an andere, auf einer
/// Karte eher eigene Aufladungen; „Withdrawal" ist mal Bargeld, mal
/// Auszahlung auf ein eigenes Konto.
enum TransactionTypeVocabulary {
    /// Reihenfolge = Priorität: „Card cashback" ist Cashback, nicht Ausgabe;
    /// „Refund fee" ist eine Gebühr.
    private static let entries: [(meaning: TransactionTypeMeaning, phrases: [String])] = [
        (.fee, [
            "FEE", "FEES", "GEBUHR", "GEBUHREN", "GEBUEHR", "GEBUEHREN", "ENTGELT", "ENTGELTE",
            "KONTOFUHRUNG", "KONTOFUEHRUNG", "KONTOFUHRUNGSGEBUHR", "SERVICE CHARGE", "CHARGE FEE",
            "GAS FEE", "FX FEE", "ATM FEE", "ORDERGEBUHR", "DEPOTGEBUHR",
            "STEUER", "STEUERN", "KAPITALERTRAGSTEUER", "TAX", "TAXES", "WITHHOLDING TAX"
        ]),
        (.cashback, [
            "CASHBACK", "CASH BACK", "REWARD", "REWARDS", "CASH REWARD", "SAVEBACK",
            "EMPFEHLUNG", "EMPFEHLUNGSPRAMIE", "REFERRAL", "REFERRAL BONUS",
            "RUCKVERGUTUNG", "RUECKVERGUETUNG"
        ]),
        (.refund, [
            "REFUND", "CARD REFUND", "REIMBURSEMENT", "CHARGEBACK", "ERSTATTUNG", "RUCKERSTATTUNG",
            "RUECKERSTATTUNG", "GUTSCHRIFT RUCKGABE", "RUCKGABE", "RUECKGABE", "STORNO", "REVERSAL"
        ]),
        (.transfer, [
            "RECEIVE", "DEPOSIT", "TOP UP", "TOPUP", "TOP UPS", "LOAD", "CARD LOAD",
            "ADD MONEY", "MONEY ADDED", "FUNDING", "EINZAHLUNG", "AUFLADUNG", "KARTENAUFLADUNG",
            "UMBUCHUNG", "EIGENUBERTRAG", "EIGENUEBERTRAG", "INTERNAL TRANSFER", "OWN TRANSFER",
            "EXCHANGE", "CURRENCY EXCHANGE", "CONVERSION", "CONVERT", "SWAP", "WECHSEL", "WAHRUNGSWECHSEL",
            "WAEHRUNGSWECHSEL", "GELDWECHSEL", "POT TRANSFER", "SAVINGS POT TRANSFER", "BALANCE TRANSFER"
        ]),
        (.income, [
            "INTEREST", "INTEREST PAYMENT", "ZINSEN", "ZINSZAHLUNG", "ZINSGUTSCHRIFT", "HABENZINSEN",
            "DIVIDEND", "DIVIDENDE", "CASH DIVIDEND", "ERTRAG", "ERTRAGE", "ERTRAEGE", "AUSSCHUTTUNG", "AUSSCHUETTUNG", "SALARY", "GEHALT",
            "LOHN", "INCOME", "EINKOMMEN", "EINNAHME"
        ]),
        (.income, [
            "SELL", "SELL TRADE", "VERKAUF", "WERTPAPIERVERKAUF"
        ]),
        (.expense, [
            "BUY", "BUY TRADE", "SAVINGS PLAN", "SAVINGS PLAN EXECUTION", "SPARPLAN", "SPARPLANAUSFUHRUNG",
            "SPARPLANAUSFUEHRUNG", "WERTPAPIERKAUF",
            "PURCHASE", "CARD PURCHASE", "CARD SPEND", "CARD PAYMENT", "CARD TRANSACTION", "SPEND", "PRESENTMENT", "DIRECT DEBIT",
            "PAYMENT", "POS", "POS PAYMENT", "INWALLETPOS", "OUTOFWALLETPOS", "IN WALLET POS",
            "OUT OF WALLET POS", "ONLINE", "ONLINE PURCHASE", "ONLINE PAYMENT", "ECOMMERCE",
            "E COMMERCE", "KARTENZAHLUNG", "KARTENUMSATZ", "KARTENTRANSAKTION",
            "KARTENEINSATZ", "KAUF", "EINKAUF", "ZAHLUNG", "LASTSCHRIFT", "SEPA LASTSCHRIFT",
            "ABBUCHUNG", "AUSGABE", "BELASTUNG", "DEBIT CARD", "DEBITKARTE", "KREDITKARTE"
        ])
    ]

    /// Zahlung eines Kontos: auf dem Kontoauszug ein Abgang, auf der
    /// Kartenabrechnung der Ausgleich der Karte. Sagt deshalb nichts
    /// darüber, aus welcher Sicht eine Datei geschrieben ist.
    static let cardSettlements: Set<String> = [
        "PAYMENT", "PAYMENTS", "ZAHLUNG", "PAYMENT RECEIVED", "PAYMENT THANK YOU", "AUTOPAY", "AUTOPAY PAYMENT",
        "CREDIT CARD PAYMENT", "ZAHLUNG ERHALTEN", "KARTENAUSGLEICH", "KREDITKARTENAUSGLEICH"
    ]

    static func meaning(of rawType: String?) -> TransactionTypeMeaning? {
        guard let key = normalizedKey(rawType) else { return nil }
        // Ganze Bezeichnung zuerst, dann als Wortfolge darin („Card cashback").
        for entry in entries where entry.phrases.contains(key) {
            return entry.meaning
        }
        for entry in entries where entry.phrases.contains(where: { CategoryRuleEngine.containsTokenSequence(key, $0) }) {
            return entry.meaning
        }
        return nil
    }

    /// Nur eine Bezeichnung, die als Ganzes eine bekannte Art ist („Swap",
    /// „Top-up", „Refund"). Für Dateien ohne Spalte für die Art, deren
    /// Beschreibung dann die Art trägt; „Swap Shop Berlin" zählt nicht.
    static func exactMeaning(of rawText: String?) -> TransactionTypeMeaning? {
        guard let key = normalizedKey(rawText) else { return nil }
        return entries.first { $0.phrases.contains(key) }?.meaning
    }

    /// Schlüssel, unter dem die Vorschau Entscheidungen zu unbekannten Arten
    /// speichert („card_top-up" und „Card Top Up" sind dieselbe Art).
    static func normalizedKey(_ rawType: String?) -> String? {
        guard let rawType else { return nil }
        let key = CategoryRuleEngine.normalizedKey(rawType)
        return key.isEmpty ? nil : key
    }
}
