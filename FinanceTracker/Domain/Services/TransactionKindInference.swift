import Foundation

/// Normalisiert den Provider-„Unbekannt"-Zustand beim Import: Der Typ wird
/// deterministisch aus dem Betragssignal abgeleitet (positiv → Einnahme,
/// negativ → Kauf), exakt die Semantik, die die CashflowPolicy für
/// unbekannte Typen ohnehin anwendet. Damit stimmt der gespeicherte Typ mit
/// der überall konsumierten effektiven Semantik überein.
///
/// Explizite Provider-Typen bleiben unverändert. Transfer und Erstattung
/// werden nur bei einem ausdrücklichen Textsignal gesetzt; alles andere
/// bleibt Detektor- bzw. User-Entscheidung über die Prüfliste, keine
/// stillen Spekulationen.
enum TransactionKindInference: Sendable {
    static func inferredKind(
        for amount: Money,
        current: TransactionKind,
        rawDescription: String? = nil,
        merchantName: String? = nil
    ) -> TransactionKind {
        guard current == .unknown else { return current }
        if hasStrongTransferSignal(rawDescription: rawDescription, merchantName: merchantName) {
            return .transfer
        }
        if amount.amount > 0, hasStrongRefundSignal(rawDescription: rawDescription) {
            return .refund
        }
        return amount.amount >= 0 ? .income : .purchase
    }

    /// Ein Zahlungseingang, dessen Verwendungszweck ihn ausdrücklich als
    /// Erstattung bezeichnet, mindert die Ausgaben statt als Einnahme zu
    /// zählen. Nur ganze Wörter: „Steuererstattung" ist keine Händler-
    /// Rückzahlung und bleibt Einnahme.
    static func hasStrongRefundSignal(rawDescription: String?) -> Bool {
        let description = CategoryRuleEngine.normalizedKey(rawDescription ?? "").split(separator: " ")
        return refundPhrases.contains { CategoryRuleEngine.containsTokenSequence(description, $0) }
    }

    /// Nur explizite Eigenübertrags-Begriffe gelten als stark genug für eine
    /// automatische Transfer-Semantik. „Sparrate" allein ist mehrdeutig
    /// (z. B. ETF-Sparplan) und zählt daher nur zusammen mit einem klar als
    /// eigenes Konto bezeichneten Gegenkonto. Betragspaare ohne Textsignal
    /// bleiben weiterhin bestätigungspflichtige Kandidaten in der Review Queue.
    static func hasStrongTransferSignal(
        rawDescription: String?,
        merchantName: String?
    ) -> Bool {
        let description = CategoryRuleEngine.normalizedKey(rawDescription ?? "").split(separator: " ")
        let merchant = CategoryRuleEngine.normalizedKey(merchantName ?? "").split(separator: " ")
        if transferPhrases.contains(where: {
            CategoryRuleEngine.containsTokenSequence(description, $0)
                || CategoryRuleEngine.containsTokenSequence(merchant, $0)
        }) { return true }

        return CategoryRuleEngine.containsTokenSequence(description, ["SPARRATE"])
            && ownAccountPhrases.contains { CategoryRuleEngine.containsTokenSequence(merchant, $0) }
    }

    /// Einmal zerlegt statt für jede Buchung neu.
    private static let refundPhrases = phrases([
        "REFUND", "ERSTATTUNG", "RUCKERSTATTUNG", "RUECKERSTATTUNG", "RETOURE"
    ])
    private static let transferPhrases = phrases([
        "UMBUCHUNG", "EIGENUBERTRAG", "EIGENUEBERTRAG",
        "PAYOUT TO TRANSIT", "EINZAHLUNG AKZEPTIERT", "ADD TO BALANCE",
        // Währungswechsel zwischen eigenen Töpfen derselben Bank (Revolut:
        // „Exchanged to SEK" auf beiden Seiten). Keine Ausgabe, keine Einnahme.
        "EXCHANGED TO", "EXCHANGED FROM"
    ])
    private static let ownAccountPhrases = phrases(["EIGENES KONTO", "EIGENES GIROKONTO", "EIGENES TAGESGELD"])

    private static func phrases(_ texts: [String]) -> [[String]] {
        texts.map { $0.split(separator: " ").map(String.init) }
    }
}
