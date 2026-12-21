import Foundation

/// Ordnet eine importierte Datei (Dateiname + optional PDF-Kopftext) eindeutig
/// einem vorhandenen aktiven Konto zu, ohne bei Mehrdeutigkeit zu raten.
enum ImportAccountMatcher {
    /// Bei einer identischen Datei ist das frühere Importziel auch nach
    /// Umbenennen der Datei bekannt. Jeder Batch hat genau ein Zielkonto.
    /// Nur eine noch vorhandene, tatsächlich eingefügte Buchung belegt es.
    static func previousTarget(
        fileHash: String, accounts: [Account], batches: [ImportBatch],
        transactions: any TransactionRepository
    ) async throws -> UUID? {
        guard accounts.count > 1, !batches.isEmpty else { return nil }
        let active = Set(accounts.filter(\.isActive).map(\.id))
        var target: UUID?
        for batch in batches where batch.fileHashSHA256 == fileHash && batch.importedCount > 0 {
            try Task.checkCancellation()
            guard let first = batch.mutations.first(where: { $0.kind == .inserted }),
                  let transaction = try await transactions.transaction(id: first.transactionID),
                  transaction.importBatchID == batch.id, active.contains(transaction.accountID),
                  TransactionSource.genericCSV.filterQuerySources.contains(transaction.source) else { continue }
            if let target, target != transaction.accountID { return nil }
            target = transaction.accountID
        }
        return target
    }

    /// Liefert genau dann eine Konto-ID, wenn exakt ein aktives Konto eindeutig
    /// zur Datei passt (zuerst über Endziffern/IBAN, sonst über den Kontonamen).
    static func matchAccountID(for file: ImportFile, accounts: [Account], statementLines: [String]? = nil,
                               statedLast4: String? = nil) -> UUID? {
        let active = accounts.filter(\.isActive)
        guard !active.isEmpty else { return nil }
        if let statedLast4 {
            let matches = active.filter { trailingFourDigits(of: $0) == statedLast4 }
            return matches.count == 1 ? matches.first?.id : nil
        }

        let headerLines: [String]
        if let statementLines {
            headerLines = Array(statementLines.prefix(20))
        } else {
            headerLines = PDFStatementConverter.isPDF(file.data)
                ? Array(PDFStatementConverter.textLines(from: file.data).prefix(20)) : []
        }
        let searchCorpus = ([file.fileName].compactMap { $0 } + headerLines).joined(separator: " ")
        guard !searchCorpus.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        // 1. Eindeutiger Treffer über IBAN- oder Karten-Endziffern (4 Ziffern).
        let last4Matches = active.filter { account in
            guard let digits = trailingFourDigits(of: account) else { return false }
            // Ein Auszugsjahr im Dateinamen ist keine Karten-Endnummer.
            if let year = Int(digits), (1900...2200).contains(year) {
                let context = #"(?i)(?:[*x•]{2,}|ending in|endet auf|karte|card)[\s_:-]*"# + digits + #"(?!\d)"#
                return searchCorpus.range(of: context, options: .regularExpression) != nil
            }
            return containsStandaloneDigits(digits, in: searchCorpus)
        }
        if last4Matches.count == 1 {
            return last4Matches[0].id
        }

        // 2. Eindeutiger Treffer über markante Namensteile des Kontos
        //    (z. B. „Krypto-Karte" ↔ „kryptokarte-statement.pdf").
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

    static var multipleAccountsError: ImportError {
        .unsupportedFormat(reason: String(localized: "Dieser Auszug enthält mehrere Konten. Bitte exportiere jedes Konto einzeln."))
    }

    static func hasSeparateAccounts(_ lines: [String]) -> Bool {
        var accounts = Set<String>()
        for line in lines where line.count < 230 {
            let text = line.trimmingCharacters(in: .whitespaces).lowercased()
            guard text.contains("account number") || text.contains("kontonummer") ||
                  text.contains("checking") || text.contains("savings") || text.hasPrefix("id ") ||
                  text.contains("girokonto") || text.contains("tagesgeld") || text.contains("share") else { continue }
            if let match = text.firstMatch(of: #/\b(?:checking|savings|share|girokonto|tagesgeld)\b.{0,22}\bid\s+(\d{3,})\b/#)
                ?? text.firstMatch(of: #/\bid\s+(\d{3,})\s*-\s*(?:checking|savings|membership share)\b/#) {
                accounts.insert("id-" + match.1)
            }
            if let match = text.firstMatch(of: #/^(?:account number|kontonummer)\s*:?\s*([0-9*x]{6,})\b/#) {
                accounts.insert("account-" + match.1)
            }
        }
        let byKind = Dictionary(grouping: accounts) { $0.hasPrefix("id-") }
        return byKind.values.contains { $0.count > 1 }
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
