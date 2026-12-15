import Foundation

/// Kennzeichnung und Hilfsregeln für per Apple-Wallet-/Kurzbefehle-Automation
/// vorgemerkte Kartenzahlungen.
///
/// Gespeichert wird mit `source = .manual`, `status = .pending`,
/// `paymentMethod = .cardPresent` und einem eigenen `ImportBatch`
/// (`providerIdentifier = "wallet_shortcut"`), damit ältere Geräte im
/// iCloud-Sync niemals an einem unbekannten `TransactionSource`-Wert
/// scheitern und jeder Eintrag im Importverlauf nachvollziehbar bleibt.
enum WalletPaymentOrigin {
    static let providerIdentifier = "wallet_shortcut"
    static let fingerprintPrefix = "wallet:"
    /// Zeitfenster zum Abfangen doppelter Kurzbefehl-Aufrufe, ohne zwei
    /// echte gleiche Käufe (z. B. 2× Kaffee) zu verschlucken.
    static let duplicateTriggerWindow: TimeInterval = 90
    /// Nach dieser Dauer taucht eine nicht von Bank/Datei bestätigte
    /// Wallet-Vormerkung in der Prüfliste auf – sofern auf dem Konto
    /// bereits neuere Bank- oder Auszugsdaten über diesen Zeitraum vorliegen.
    static let unconfirmedPendingReviewAge: TimeInterval = 10 * 24 * 3600
    /// Mindestabstand, um den eine Bank-/Dateibuchung jünger als die
    /// Vormerkung sein muss, damit der Zeitraum als abgedeckt gilt.
    static let authoritativeCoverageMargin: TimeInterval = 3 * 24 * 3600
}

extension Transaction {
    var isWalletShortcutPending: Bool {
        status == .pending
            && source == .manual
            && (sourceFingerprint?.hasPrefix(WalletPaymentOrigin.fingerprintPrefix) == true)
    }

    var isWalletShortcutOrigin: Bool {
        sourceFingerprint?.hasPrefix(WalletPaymentOrigin.fingerprintPrefix) == true
    }
}

/// Ordnet den Text „Karte oder Pass“ (oder einen Mitteilungstext) eindeutig
/// einem aktiven Konto zu, wenn der Nutzer in Kurzbefehlen eine einzige
/// übergreifende Automation für alle Karten ohne festes Konto verwendet.
/// Bei Mehrdeutigkeit wird niemals geraten (`nil`).
enum WalletAccountMatcher {
    static func matchAccount(for cardName: String?, among accounts: [Account]) -> Account? {
        guard let raw = cardName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let active = accounts.filter(\.isActive)
        guard !active.isEmpty else { return nil }

        // 1. Eindeutiger Treffer über Karten-/IBAN-Endziffern (genau 4 isolierte Ziffern).
        let byLast4 = active.filter { account in
            guard let digits = trailingFourDigits(of: account) else { return false }
            return containsStandaloneDigits(digits, in: raw)
        }
        if byLast4.count == 1 { return byLast4[0] }

        // 2. Exakter (normalisierter) Kontoname.
        let compactCard = compactAlphanumeric(raw)
        guard !compactCard.isEmpty else { return nil }
        let exact = active.filter { compactAlphanumeric($0.name) == compactCard }
        if exact.count == 1 { return exact[0] }

        // 3. Eindeutiger Treffer über ganze markante Wörter des Kontonamens
        //    (kein Teilstring-Raten: „Visa“ oder „a“ darf nie matchen).
        let cardWords = Set(wordTokens(in: raw))
        let byToken = active.filter { account in
            let accountTokens = distinctiveTokens(in: account.name)
            guard !accountTokens.isEmpty else { return false }
            return accountTokens.allSatisfy { cardWords.contains($0) }
        }
        if byToken.count == 1 { return byToken[0] }

        return nil
    }

    private static func containsStandaloneDigits(_ digits: String, in text: String) -> Bool {
        let pattern = #"(?<!\d)"# + NSRegularExpression.escapedPattern(for: digits) + #"(?!\d)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    private static func trailingFourDigits(of account: Account) -> String? {
        if let masked = account.maskedIdentifier?.filter(\.isNumber), masked.count >= 4 {
            return String(masked.suffix(4))
        }
        if let ibanLast4 = account.ibanLast4?.filter(\.isNumber), ibanLast4.count == 4 {
            return ibanLast4
        }
        return nil
    }

    private static func compactAlphanumeric(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
            .filter { $0.isLetter || $0.isNumber }
    }

    private static let genericTokens: Set<String> = [
        "konto", "karte", "card", "visa", "mastercard", "debit", "credit",
        "kreditkarte", "kreditbank", "deutsche", "giro", "girokonto", "bank",
        "cash", "krypto", "crypto", "eur", "usd", "gbp", "chf", "apple",
        "pay", "wallet", "privatkonto", "tagesgeld", "hauptkonto"
    ]

    private static func wordTokens(in text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    private static func distinctiveTokens(in name: String) -> [String] {
        wordTokens(in: name)
            .filter { $0.count >= 3 && !genericTokens.contains($0) }
    }
}

/// Ordnet eine per Wallet-Kurzbefehl vorgemerkte Kartenzahlung einer
/// Bank- oder Datei-Buchung zu (und umgekehrt).
///
/// Asymmetrisches Zeitfenster:
/// - Bankbuchung höchstens 1 Tag vor dem Tap (deckt reine Tagesdaten `00:00`
///   am Zahltag und Zeitzonen ab, schließt aber Wiederholungskäufe früherer
///   Tage strikt aus),
/// - bis zu 7 Tage nach dem Tap (reguläre Kartenabrechnung).
/// - Besitzt die Bankbuchung bereits eine echte Autorisierungszeit (nicht
///   Mitternacht) von einem früheren Tap, muss diese innerhalb von 2 Stunden
///   liegen, damit ein Folgekauf am selben/nächsten Tag nie verschluckt wird.
struct WalletPaymentMatcher: Sendable {
    static let maxBeforeTapTolerance: TimeInterval = 24 * 3600
    static let maxAfterTapTolerance: TimeInterval = 7 * 24 * 3600
    static let existingAuthorizationTolerance: TimeInterval = 2 * 3600
    static let amountTolerance = Decimal(string: "0.01")!

    /// Prüft, ob ein frischer Kurzbefehl-Aufruf innerhalb des 90-Sekunden-Fensters
    /// als doppelter Trigger zu einer bestehenden Wallet-Vormerkung zählt –
    /// auch wenn gleichzeitig NFC-Transaktion („REWE Markt GmbH“) und
    /// Push-Mitteilung („REWE“) kurz hintereinander feuern.
    func duplicateTrigger(
        accountID: UUID,
        amount: Money,
        merchant: String?,
        at occurredAt: Date,
        among candidates: [Transaction]
    ) -> Transaction? {
        let incomingKey = CategoryRuleEngine.normalizedKey(merchant ?? "")
        return candidates
            .filter { candidate in
                candidate.isWalletShortcutPending
                    && candidate.accountID == accountID
                    && candidate.amount == amount
                    && abs(candidate.displayDate.timeIntervalSince(occurredAt)) <= WalletPaymentOrigin.duplicateTriggerWindow
                    && merchantsMatchForDuplicate(candidate, incomingKey: incomingKey)
            }
            .min {
                abs($0.displayDate.timeIntervalSince(occurredAt)) < abs($1.displayDate.timeIntervalSince(occurredAt))
            }
    }

    /// Sucht zu einer eingehenden Bank- oder Datei-Buchung die beste offene
    /// Wallet-Vormerkung auf demselben Konto.
    func matchWalletPending(
        for incoming: Transaction,
        among candidates: [Transaction]
    ) -> Transaction? {
        guard incoming.status.isEffective,
              incoming.amount.isNegative,
              !incoming.isWalletShortcutOrigin else {
            return nil
        }
        return bestMatch(
            walletCandidates: candidates.filter(\.isWalletShortcutPending),
            authoritative: incoming
        )
    }

    /// Sucht zu einer Wallet-Vormerkung eine passende Bank- oder Datei-Buchung
    /// auf demselben Konto (z. B. nach iCloud-Sync oder verspätetem Kurzbefehl).
    func matchAuthoritative(
        for walletPending: Transaction,
        among candidates: [Transaction]
    ) -> Transaction? {
        guard walletPending.isWalletShortcutPending else { return nil }
        var best: (candidate: Transaction, key: RankKey)?
        for candidate in candidates where candidate.status.isEffective
            && candidate.amount.isNegative
            && candidate.source != .manual
            && !candidate.isWalletShortcutOrigin {
            guard let key = rank(wallet: walletPending, authoritative: candidate) else { continue }
            if let current = best, !(key < current.key) { continue }
            best = (candidate, key)
        }
        return best?.candidate
    }

    private func bestMatch(
        walletCandidates: [Transaction],
        authoritative: Transaction
    ) -> Transaction? {
        var best: (candidate: Transaction, key: RankKey)?
        for wallet in walletCandidates {
            guard let key = rank(wallet: wallet, authoritative: authoritative) else { continue }
            if let current = best, !(key < current.key) { continue }
            best = (wallet, key)
        }
        return best?.candidate
    }

    private struct RankKey: Comparable {
        /// 0 = Händler bestätigt ähnlich, 1 = mindestens einer unbekannt.
        let merchantRank: Int
        let dateDistance: TimeInterval
        let amountDifference: Decimal
        let candidateDate: Date
        let candidateID: String

        static func < (lhs: RankKey, rhs: RankKey) -> Bool {
            if lhs.merchantRank != rhs.merchantRank { return lhs.merchantRank < rhs.merchantRank }
            if lhs.dateDistance != rhs.dateDistance { return lhs.dateDistance < rhs.dateDistance }
            if lhs.amountDifference != rhs.amountDifference { return lhs.amountDifference < rhs.amountDifference }
            if lhs.candidateDate != rhs.candidateDate { return lhs.candidateDate < rhs.candidateDate }
            return lhs.candidateID < rhs.candidateID
        }
    }

    private func rank(wallet: Transaction, authoritative: Transaction) -> RankKey? {
        guard wallet.accountID == authoritative.accountID else { return nil }
        guard wallet.amount.isNegative && authoritative.amount.isNegative else { return nil }

        // Asymmetrisches Zeitfenster: Buchung darf höchstens 24 h vor dem Tap
        // liegen (Tagesdatum 00:00 / Zeitzone) und höchstens 7 Tage danach.
        let walletTime = wallet.displayDate
        let authTime = authoritative.bookedAt ?? authoritative.displayDate
        let delta = authTime.timeIntervalSince(walletTime)
        guard delta >= -Self.maxBeforeTapTolerance, delta <= Self.maxAfterTapTolerance else {
            return nil
        }

        // Trägt die Bankbuchung bereits eine echte Autorisierungs-Uhrzeit
        // (z. B. von einem früheren bereits abgeglichenen Tap), darf sie nicht
        // einen zweiten Kauf Stunden oder Tage später verschlucken.
        if let existingAuth = authoritative.authorizedAt, !isMidnight(existingAuth) {
            guard abs(existingAuth.timeIntervalSince(walletTime)) <= Self.existingAuthorizationTolerance else {
                return nil
            }
        }

        guard let amountDifference = matchedAmountDifference(wallet: wallet, authoritative: authoritative) else {
            return nil
        }

        let merchantRank: Int
        switch merchantSimilarity(wallet, authoritative) {
        case .similar:
            merchantRank = 0
        case .unknown:
            guard amountDifference == 0 else { return nil }
            merchantRank = 1
        case .different:
            return nil
        }

        return RankKey(
            merchantRank: merchantRank,
            dateDistance: abs(delta),
            amountDifference: amountDifference,
            candidateDate: walletTime,
            candidateID: wallet.id.uuidString
        )
    }

    private func isMidnight(_ date: Date) -> Bool {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let utcComps = utc.dateComponents([.hour, .minute, .second], from: date)
        if utcComps.hour == 0 && utcComps.minute == 0 && utcComps.second == 0 {
            return true
        }
        let localComps = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        return localComps.hour == 0 && localComps.minute == 0 && localComps.second == 0
    }

    private func matchedAmountDifference(wallet: Transaction, authoritative: Transaction) -> Decimal? {
        let walletAbs = abs(wallet.amount.amount)
        if wallet.amount.currency == authoritative.amount.currency {
            let authAbs = abs(authoritative.amount.amount)
            let diff = walletAbs > authAbs ? walletAbs - authAbs : authAbs - walletAbs
            return diff <= Self.amountTolerance ? diff : nil
        }
        if let originalCurrency = authoritative.originalCurrency,
           let originalAmount = authoritative.originalAmount,
           originalCurrency == wallet.amount.currency {
            let origAbs = abs(originalAmount)
            let diff = walletAbs > origAbs ? walletAbs - origAbs : origAbs - walletAbs
            return diff <= Self.amountTolerance ? diff : nil
        }
        return nil
    }

    private enum MerchantSimilarity {
        case similar, unknown, different
    }

    private func merchantSimilarity(_ lhs: Transaction, _ rhs: Transaction) -> MerchantSimilarity {
        let left = CategoryRuleEngine.normalizedKey(lhs.rawMerchantName ?? lhs.merchantDisplayName ?? lhs.rawDescription ?? "")
        let right = CategoryRuleEngine.normalizedKey(rhs.rawMerchantName ?? rhs.merchantDisplayName ?? rhs.rawDescription ?? "")
        guard !left.isEmpty, !right.isEmpty else { return .unknown }
        if left.contains(right) || right.contains(left) { return .similar }
        let rightWords = significantWords(right)
        let sharesWord = significantWords(left).contains { word in
            rightWords.contains { $0.hasPrefix(word) || word.hasPrefix($0) }
        }
        return sharesWord ? .similar : .different
    }

    private func significantWords(_ key: String) -> [String] {
        key.split(separator: " ")
            .map(String.init)
            .filter { $0.count >= 4 && !$0.allSatisfy(\.isNumber) }
    }

    private func merchantsMatchForDuplicate(_ candidate: Transaction, incomingKey: String) -> Bool {
        let candidateKey = CategoryRuleEngine.normalizedKey(
            candidate.rawMerchantName ?? candidate.merchantDisplayName ?? ""
        )
        if candidateKey == incomingKey { return true }
        // Wenn einer leer ist (z. B. Push ohne Händler, NFC mit Händler) innerhalb 90 s:
        // identisches Konto + identischer Betrag = derselbe Vorgang.
        if candidateKey.isEmpty || incomingKey.isEmpty { return true }
        if candidateKey.contains(incomingKey) || incomingKey.contains(candidateKey) { return true }
        let incomingWords = significantWords(incomingKey)
        return significantWords(candidateKey).contains { word in
            incomingWords.contains { $0.hasPrefix(word) || word.hasPrefix($0) }
        }
    }
}
