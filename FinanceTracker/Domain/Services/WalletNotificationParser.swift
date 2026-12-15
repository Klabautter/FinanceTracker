import Foundation

enum WalletNotificationParseResult: Equatable, Sendable {
    case payment(amount: Money, merchant: String?)
    case ignoredNonPurchase
}

/// Extrahiert Betrag und Händler aus Push-Mitteilungen (iOS-27-Mitteilungs-Trigger
/// in Kurzbefehlen für Apple Wallet, Bank- und Karten-Apps).
///
/// Sicherheitsregeln:
/// - Sperrwörter (Eingänge, Fehlschläge, Erstattungen, Kontostand, 2FA-Freigaben)
///   werden ausschließlich an Wortgrenzen geprüft (so wird „Pinterest“ nicht
///   durch „interest“ blockiert).
/// - Fließtext wird nur mit einem positiven Kaufsignal akzeptiert (z. B.
///   „bezahlt“, „ausgegeben“, „Kartenzahlung“, „spent“, „paid“). Ein reiner
///   Betragstext (wie Apple Wallets „4,50 €“ oder „4,50 € · Karte“) bleibt
///   ebenfalls zulässig.
/// - Betrag und Präpositionen („über“, „für“, „for“) werden vor der
///   Händler-Extraktion entfernt, damit nie ein neuer Händler je Betrag entsteht.
enum WalletNotificationParser {
    private static let ignoredWordPatterns: [String] = [
        #"\babgelehnt\b"#, #"\bdeclined\b"#, #"\bfehlgeschlagen\b"#, #"\bfailed\b"#,
        #"\bkonnte\s+nicht\b"#, #"\bnicht\s+ausgef(?:ü|ue)hrt\b"#, #"\bnicht\s+m(?:ö|oe)glich\b"#,
        #"\bstorniert\b"#, #"\bcancelled\b"#, #"\bcanceled\b"#, #"\breverted\b"#,
        #"\br(?:ü|ue)ckerstattung\b"#, #"\bzur(?:ü|ue)ckerstattet\b"#, #"\berstattung\b"#,
        #"\brefund(?:ed)?\b"#, #"\bgutschrift\b"#, #"\bgeldeingang\b"#,
        #"\berhalten\b"#, #"\breceived\b"#, #"\bgesendet\b"#, #"\bsent\s+you\b"#,
        #"\b(?:ü|ue)berwiesen\b"#, #"\b(?:ü|ue)berweisung\b"#,
        #"\beinzahlung\b"#, #"\bdeposit(?:ed)?\b"#,
        #"\bkontostand\b"#, #"\bbalance\b"#,
        #"\bverkauf(?:t)?\b"#, #"\bsold\b"#,
        #"\bbest(?:ä|ae)tig(?:e|en)\b"#, #"\bfreigabe\b"#, #"\bfreigeben\b"#,
        #"\bconfirm\b"#, #"\bapprove\b"#, #"\btan\b"#,
        #"\bzinsen\b"#, #"\binterest\b"#, #"\bdividende\b"#, #"\bdividend\b"#,
        #"\bsparplan\b"#, #"\bsavings\s+plan\b"#
    ]

    private static let purchaseSignalPatterns: [String] = [
        #"\bbezahlt\b"#, #"\bgezahlt\b"#, #"\bausgegeben\b"#, #"\bkartenzahlung\b"#,
        #"\bzahlung\b"#, #"\beinkauf\b"#, #"\bkauf\b"#, #"\bgebucht\b"#,
        #"\bgenehmigt\b"#, #"\bautorisiert\b"#, #"\bapple\s+pay\b"#,
        #"\bspent\b"#, #"\bpaid\b"#, #"\bpurchas(?:e|ed)\b"#, #"\bpayment\b"#,
        #"\bcharged\b"#, #"\bapproved\b"#, #"\bauthorized\b"#, #"\bcard\s+spend\b"#
    ]

    /// Strenge Betragsmuster für Fließtext: KEIN Leerzeichen innerhalb der Zahl,
    /// damit „Lidl 5 123,45 €“ strikt „123,45 €“ und „Karte 1234 12,50 €“
    /// strikt „12,50 €“ findet.
    private static let numberCore = #"(?:\d{1,3}(?:[.,'’]\d{3})+|\d+)(?:[.,]\d{1,2})?"#

    private static let amountPatterns: [String] = [
        #"(?:US\$|CA\$|AU\$|HK\$|NZ\$|S\$|SFr\.?|Fr\.|€|£|\$|¥)\s*"# + numberCore + #"(?![0-9.,])"#,
        #"(?<![0-9.,'’])"# + numberCore + #"\s*(?:US\$|CA\$|AU\$|HK\$|NZ\$|S\$|SFr\.?|Fr\.|Kč|zł|Ft|€|£|\$|¥|kr\.?)(?![A-Za-z])"#,
        #"\b(?:EUR|USD|GBP|CHF|CZK|PLN|SEK|NOK|DKK|CAD|AUD|JPY|HUF|RON|TRY|THB|SGD|AED|MXN)\s*"# + numberCore + #"(?![0-9.,])"#,
        #"(?<![0-9.,'’])"# + numberCore + #"\s*(?:EUR|USD|GBP|CHF|CZK|PLN|SEK|NOK|DKK|CAD|AUD|JPY|HUF|RON|TRY|THB|SGD|AED|MXN)\b"#
    ]

    static func containsIgnoredSignal(title: String?, body: String?) -> Bool {
        let combined = [title, body]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !combined.isEmpty else { return false }
        return matchesAny(ignoredWordPatterns, in: combined)
    }

    static func parse(
        title: String?,
        body: String,
        fallbackCurrency: CurrencyCode,
        accountNames: [String] = []
    ) throws -> WalletNotificationParseResult {
        let normalizedTitle = title?
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedBody = body
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let combined = [normalizedTitle, normalizedBody]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !combined.isEmpty else {
            throw WalletAmountParseError.empty
        }

        if matchesAny(ignoredWordPatterns, in: combined) {
            return .ignoredNonPurchase
        }

        let amountMatch = firstAmountMatch(in: normalizedBody)
            ?? normalizedTitle.flatMap(firstAmountMatch(in:))

        let money: Money
        let bodyWithoutAmount: String
        if let amountMatch {
            money = try WalletAmountParser.parse(text: amountMatch.token, fallbackCurrency: fallbackCurrency)
            bodyWithoutAmount = removingRange(amountMatch.range, from: normalizedBody, onlyIfMatches: amountMatch.token)
        } else {
            // Reiner Betrag ohne Währungssymbol (z. B. "4,50") als gesamter Body.
            money = try WalletAmountParser.parse(text: normalizedBody, fallbackCurrency: fallbackCurrency)
            bodyWithoutAmount = ""
        }

        // Fließtext braucht ein positives Kaufsignal; reine Betrags-Mitteilungen
        // (wie Apple Wallet: Titel = Händler, Body = "4,50 €" oder "4,50 € · Karte")
        // kommen ohne Fließtext aus.
        let isBareAmountBody = isCompactAmountOnlyBody(bodyWithoutAmount, accountNames: accountNames)
        if !isBareAmountBody && !matchesAny(purchaseSignalPatterns, in: combined) {
            return .ignoredNonPurchase
        }

        let merchantFromBody = extractMerchant(from: bodyWithoutAmount, accountNames: accountNames)
        let merchantFromTitle = cleanMerchantCandidate(normalizedTitle, accountNames: accountNames)
        let merchant = merchantFromBody ?? merchantFromTitle

        return .payment(amount: money, merchant: merchant)
    }

    private struct AmountMatch {
        let range: NSRange
        let token: String
    }

    private static func firstAmountMatch(in text: String) -> AmountMatch? {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        var best: AmountMatch?

        for pattern in amountPatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { continue }
            if let match = regex.firstMatch(in: text, options: [], range: range) {
                let candidate = ns.substring(with: match.range)
                if best == nil || match.range.location < best!.range.location {
                    best = AmountMatch(range: match.range, token: candidate)
                }
            }
        }
        return best
    }

    private static func removingRange(_ range: NSRange, from text: String, onlyIfMatches token: String) -> String {
        let ns = text as NSString
        guard range.location + range.length <= ns.length,
              ns.substring(with: range) == token else {
            return text
        }
        return ns.replacingCharacters(in: range, with: " ")
    }

    /// Prüft, ob nach Entfernen des Betrags im Body kein normaler Satz mehr steht
    /// (z. B. leer, Trennzeichen `·`/`-` oder nur ein Karten-/Kontoname).
    private static func isCompactAmountOnlyBody(_ remainder: String, accountNames: [String]) -> Bool {
        let stripped = remainder
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols))
        if stripped.isEmpty { return true }
        let normalizedRemainder = compactKey(stripped)
        return accountNames.contains { name in
            let key = compactKey(name)
            return !key.isEmpty && (normalizedRemainder == key || normalizedRemainder.contains(key))
        }
    }

    private static func extractMerchant(from bodyWithoutAmount: String, accountNames: [String]) -> String? {
        let patterns = [
            #"(?i)\b(?:bei|at)\s+([^\n.!?;·•]+)"#,
            #"(?i)\b(?:an)\s+([^\n.!?;·•]+?)\s+(?:bezahlt|gezahlt)"#
        ]
        let ns = bodyWithoutAmount as NSString
        let range = NSRange(location: 0, length: ns.length)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
                  let match = regex.firstMatch(in: bodyWithoutAmount, options: [], range: range),
                  match.numberOfRanges >= 2 else { continue }
            var extracted = ns.substring(with: match.range(at: 1))
            let trailingPatterns = [
                #"(?i)\s+(?:ausgegeben|bezahlt|gezahlt|genehmigt|autorisiert|online|mit\s+.+|via\s+.+|using\s+.+|with\s+.+)$"#,
                #"(?i)\s+(?:über|ueber|für|fuer|for|of|in\s+höhe\s+von)$"#
            ]
            // Zweimal laufen lassen, falls erst „bezahlt“ und dann „über“ am Ende stand.
            for _ in 0..<2 {
                for trailing in trailingPatterns {
                    if let rx = try? NSRegularExpression(pattern: trailing) {
                        let r = NSRange(location: 0, length: (extracted as NSString).length)
                        extracted = rx.stringByReplacingMatches(in: extracted, range: r, withTemplate: "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }
            if let cleaned = cleanMerchantCandidate(extracted, accountNames: accountNames) {
                return cleaned
            }
        }
        return nil
    }

    private static let genericTitles: Set<String> = [
        "wallet", "apple wallet", "apple pay",
        "trade republic", "revolut", "n26", "dkb", "ing", "c24",
        "comdirect", "sparkasse", "volksbank", "postbank", "klarna",
        "kartenzahlung", "card payment",
        "zahlung", "payment", "transaktion", "transaction",
        "kauf", "purchase", "benachrichtigung", "notification"
    ]

    private static func cleanMerchantCandidate(_ raw: String?, accountNames: [String]) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)),
              !trimmed.isEmpty else {
            return nil
        }
        let lowered = trimmed.lowercased()
        if genericTitles.contains(lowered) {
            return nil
        }
        let compactCandidate = compactKey(trimmed)
        if accountNames.contains(where: { !compactKey($0).isEmpty && compactKey($0) == compactCandidate }) {
            return nil
        }
        return trimmed
    }

    private static func compactKey(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
            .filter { $0.isLetter || $0.isNumber }
    }

    private static func matchesAny(_ patterns: [String], in text: String) -> Bool {
        let range = NSRange(location: 0, length: (text as NSString).length)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                continue
            }
            if regex.firstMatch(in: text, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }
}
