import Foundation

/// Ordnet eine importierte Datei (Dateiname + optional PDF-Kopftext) eindeutig
/// einem vorhandenen aktiven Konto zu, ohne bei Mehrdeutigkeit zu raten.
enum ImportAccountMatcher {
    /// Liefert genau dann eine Konto-ID, wenn exakt ein aktives Konto eindeutig
    /// zur Datei passt (zuerst über Endziffern/IBAN, sonst über den Kontonamen).
    static func matchAccountID(for file: ImportFile, accounts: [Account]) -> UUID? {
        let active = accounts.filter(\.isActive)
        guard !active.isEmpty else { return nil }

        let headerLines: [String] = PDFStatementConverter.isPDF(file.data)
            ? Array(PDFStatementConverter.textLines(from: file.data).prefix(20))
            : []
        let searchCorpus = ([file.fileName].compactMap { $0 } + headerLines).joined(separator: " ")
        guard !searchCorpus.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        // 1. Eindeutiger Treffer über IBAN- oder Karten-Endziffern (4 Ziffern).
        let last4Matches = active.filter { account in
            guard let digits = trailingFourDigits(of: account) else { return false }
            return containsStandaloneDigits(digits, in: searchCorpus)
        }
        if last4Matches.count == 1 {
            return last4Matches[0].id
        }

        // 2. Eindeutiger Treffer über markante Namensteile des Kontos
        //    (z. B. „ether.fi Karte" ↔ „etherfi-card-statement.pdf").
        let compactCorpus = compactAlphanumeric(searchCorpus)
        let nameMatches = active.filter { account in
            let tokens = distinctiveNameTokens(for: account.name)
            return tokens.contains { token in
                compactCorpus.contains(token)
            }
        }
        if nameMatches.count == 1 {
            return nameMatches[0].id
        }

        return nil
    }

    private static func trailingFourDigits(of account: Account) -> String? {
        if let ibanLast4 = account.ibanLast4?.filter(\.isNumber), ibanLast4.count == 4 {
            return ibanLast4
        }
        if let masked = account.maskedIdentifier?.filter(\.isNumber), masked.count >= 4 {
            return String(masked.suffix(4))
        }
        return nil
    }

    private static func containsStandaloneDigits(_ digits: String, in text: String) -> Bool {
        let pattern = "(?<!\\d)" + NSRegularExpression.escapedPattern(for: digits) + "(?!\\d)"
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func compactAlphanumeric(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
            .filter { $0.isLetter || $0.isNumber }
    }

    private static let genericAccountWords: Set<String> = [
        "bank", "konto", "giro", "girokonto", "karte", "card", "kredit", "kreditkarte",
        "credit", "debit", "cash", "bargeld", "depot", "tagesgeld", "sparkonto",
        "savings", "checking", "wallet", "account", "privat", "geschaft", "business",
        "eur", "usd", "chf", "gbp", "sek", "dkk", "hauptkonto", "nebenkonto"
    ]

    private static func distinctiveNameTokens(for name: String) -> [String] {
        let rawParts = name
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-_/")))
            .filter { !$0.isEmpty }

        var tokens: [String] = []
        for part in rawParts {
            let compact = part.filter { $0.isLetter || $0.isNumber }
            if compact.count >= 4, !genericAccountWords.contains(compact) {
                tokens.append(compact)
            }
        }
        let whole = compactAlphanumeric(name)
        if whole.count >= 4, !genericAccountWords.contains(whole), !tokens.contains(whole) {
            tokens.append(whole)
        }
        return tokens
    }
}
