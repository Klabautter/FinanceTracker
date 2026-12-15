import Foundation

struct ReviewItem: Identifiable, Hashable, Sendable {
    enum Reason: String, Sendable, Hashable, CaseIterable {
        case uncategorized = "Ohne Kategorie"
        case unknownMerchant = "Händler unbekannt"
        case possibleTransfer = "Möglicher Transfer"
        case foreignCurrency = "Fremdwährung"
        case unconfirmedPending = "Nicht bestätigt"
    }

    let transaction: Transaction
    let reason: Reason
    var linkedTransactionID: UUID?

    var id: String { "\(reason.rawValue)|\(transaction.id.uuidString)" }

    init(transaction: Transaction, reason: Reason, linkedTransactionID: UUID? = nil) {
        self.transaction = transaction
        self.reason = reason
        self.linkedTransactionID = linkedTransactionID
    }
}

/// WP13 (§97): Globale Review-Kennzahl, das Dashboard zeigt „N Transaktionen
/// prüfen" als GESAMT offene Anzahl (nicht nur einen Zeitraum-Ausschnitt).
/// Alle Counts stammen aus derselben buildItems-Semantik wie die Queue
/// (§209: eine Implementierung, keine divergierenden Zähllogiken).
struct ReviewSummary: Sendable, Equatable {
    let uncategorizedCount: Int
    let unknownMerchantCount: Int
    let transferCandidateCount: Int
    let foreignCurrencyCount: Int
    let unconfirmedPendingCount: Int

    init(
        uncategorizedCount: Int,
        unknownMerchantCount: Int,
        transferCandidateCount: Int,
        foreignCurrencyCount: Int,
        unconfirmedPendingCount: Int = 0
    ) {
        self.uncategorizedCount = uncategorizedCount
        self.unknownMerchantCount = unknownMerchantCount
        self.transferCandidateCount = transferCandidateCount
        self.foreignCurrencyCount = foreignCurrencyCount
        self.unconfirmedPendingCount = unconfirmedPendingCount
    }

    var totalCount: Int {
        uncategorizedCount + unknownMerchantCount + transferCandidateCount + foreignCurrencyCount + unconfirmedPendingCount
    }
}

struct ReviewQueueBuilder: Sendable {
    private let transferDetector = TransferDetector()

    /// „Fremdwährung" ist ein Prüffall, wenn die Buchung nicht zur Währung
    /// ihres Kontos passt oder kein Kurs in die Basiswährung vorliegt. Eine
    /// Dollar-Buchung auf dem Dollar-Konto ist normal: sie zählt zum
    /// Tageskurs mit (Nutzer-Entscheid 10.11.2026). Ohne Kontowährung gilt
    /// die Basiswährung als Maßstab.
    static func isUnusualCurrency(
        _ transaction: Transaction,
        baseCurrency: CurrencyCode,
        accountCurrencies: [UUID: CurrencyCode],
        converter: CurrencyConverter?
    ) -> Bool {
        let accountCurrency = accountCurrencies[transaction.accountID] ?? baseCurrency
        if transaction.amount.currency != accountCurrency { return true }
        if transaction.amount.currency != baseCurrency, let converter,
           converter.rate(for: transaction, to: baseCurrency) == nil {
            return true
        }
        return false
    }

    /// Eine per Apple-Wallet-Kurzbefehl vorgemerkte Kartenzahlung, die nach
    /// zehn Tagen noch nicht bestätigt wurde – aber NUR, wenn auf demselben
    /// Konto bereits neuere Bank- oder Auszugsbuchungen mindestens drei Tage
    /// über diesen Tag hinaus vorliegen (kein Fehlalarm auf reinen Manuell-
    /// Konten oder vor einem monatlichen PDF-Import).
    static func isStaleWalletPending(
        _ transaction: Transaction,
        latestAuthoritativeDateByAccount: [UUID: Date],
        now: Date
    ) -> Bool {
        guard transaction.isWalletShortcutPending else { return false }
        guard now.timeIntervalSince(transaction.displayDate) >= WalletPaymentOrigin.unconfirmedPendingReviewAge else {
            return false
        }
        guard let latestAuthoritative = latestAuthoritativeDateByAccount[transaction.accountID] else {
            return false
        }
        return latestAuthoritative.timeIntervalSince(transaction.displayDate) >= WalletPaymentOrigin.authoritativeCoverageMargin
    }

    static func isAuthoritativeSource(_ source: TransactionSource) -> Bool {
        switch source {
        case .openBanking, .genericCSV, .legacyCardExportCSV, .legacyCardStatementCSV:
            true
        case .demo, .manual, .blockchain:
            false
        }
    }

    func buildItems(
        transactions: [Transaction],
        baseCurrency: CurrencyCode,
        accountCurrencies: [UUID: CurrencyCode] = [:],
        converter: CurrencyConverter? = nil,
        calendar: Calendar = .current,
        now: Date = Date()
    ) -> [ReviewItem] {
        let policy = CashflowPolicy.shared
        var latestAuthoritativeByAccount: [UUID: Date] = [:]
        for txn in transactions where txn.status.isEffective && Self.isAuthoritativeSource(txn.source) {
            let date = txn.displayDate
            if let existing = latestAuthoritativeByAccount[txn.accountID] {
                if date > existing { latestAuthoritativeByAccount[txn.accountID] = date }
            } else {
                latestAuthoritativeByAccount[txn.accountID] = date
            }
        }
        var items: [ReviewItem] = []

        for txn in transactions where txn.status.isEffective {
            guard !txn.reviewed else { continue }

            if policy.countsTowardBreakdowns(txn), txn.categoryID == nil {
                items.append(ReviewItem(transaction: txn, reason: .uncategorized))
            }

            if txn.effectiveMerchantName == "Unbekannt" || (txn.merchantID == nil && txn.rawMerchantName == nil) {
                items.append(ReviewItem(transaction: txn, reason: .unknownMerchant))
            }

            if Self.isUnusualCurrency(txn, baseCurrency: baseCurrency, accountCurrencies: accountCurrencies, converter: converter) {
                items.append(ReviewItem(transaction: txn, reason: .foreignCurrency))
            }

            if Self.isStaleWalletPending(txn, latestAuthoritativeDateByAccount: latestAuthoritativeByAccount, now: now) {
                items.append(ReviewItem(transaction: txn, reason: .unconfirmedPending))
            }
        }

        let candidates = transferDetector.detect(
            transactions: transactions,
            baseCurrency: baseCurrency,
            calendar: calendar
        )

        let byID = Dictionary(uniqueKeysWithValues: transactions.map { ($0.id, $0) })
        for candidate in candidates {
            if let debit = byID[candidate.debitTransactionID], !debit.reviewed {
                items.append(ReviewItem(transaction: debit, reason: .possibleTransfer, linkedTransactionID: candidate.creditTransactionID))
            }
            if let credit = byID[candidate.creditTransactionID], !credit.reviewed {
                items.append(ReviewItem(transaction: credit, reason: .possibleTransfer, linkedTransactionID: candidate.debitTransactionID))
            }
        }

        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
            .sorted { $0.transaction.displayDate > $1.transaction.displayDate }
    }

    /// WP13 (§97): Globale Counts ohne ReviewItem-Allokation und Sortierung.
    /// Die Bedingungen bleiben deckungsgleich mit `buildItems`; Transferpaare
    /// sind durch den Detector eins-zu-eins und daher bereits eindeutig.
    func buildSummary(
        transactions: [Transaction],
        baseCurrency: CurrencyCode,
        accountCurrencies: [UUID: CurrencyCode] = [:],
        converter: CurrencyConverter? = nil,
        calendar: Calendar = .current,
        now: Date = Date()
    ) -> ReviewSummary {
        var accumulator = ReviewSummaryAccumulator(
            baseCurrency: baseCurrency,
            accountCurrencies: accountCurrencies,
            converter: converter,
            now: now
        )
        for transaction in transactions { accumulator.add(transaction) }
        return accumulator.summary(calendar: calendar)
    }
}

/// Die Prüfzahl Buchung für Buchung (effektive, also annotierte Buchungen):
/// Zähler und schlanke Umbuchungs-Datensätze statt aller Buchungen. So
/// liest die Übersicht den Bestand in Scheiben.
struct ReviewSummaryAccumulator: Sendable {
    private let baseCurrency: CurrencyCode
    private let accountCurrencies: [UUID: CurrencyCode]
    private let converter: CurrencyConverter?
    private let now: Date
    private var uncategorizedCount = 0
    private var unknownMerchantCount = 0
    private var foreignCurrencyCount = 0
    private var latestAuthoritativeByAccount: [UUID: Date] = [:]
    private var staleWalletPendingCandidates: [(accountID: UUID, displayDate: Date)] = []
    private var unreviewedIDs = Set<UUID>()
    private var transfers: TransferDetector.Collector

    init(
        baseCurrency: CurrencyCode,
        accountCurrencies: [UUID: CurrencyCode] = [:],
        converter: CurrencyConverter? = nil,
        now: Date = Date()
    ) {
        self.baseCurrency = baseCurrency
        self.accountCurrencies = accountCurrencies
        self.converter = converter
        self.now = now
        transfers = TransferDetector.Collector(baseCurrency: baseCurrency)
    }

    mutating func add(_ transaction: Transaction) {
        transfers.add(transaction)
        if transaction.status.isEffective && ReviewQueueBuilder.isAuthoritativeSource(transaction.source) {
            let date = transaction.displayDate
            if let existing = latestAuthoritativeByAccount[transaction.accountID] {
                if date > existing { latestAuthoritativeByAccount[transaction.accountID] = date }
            } else {
                latestAuthoritativeByAccount[transaction.accountID] = date
            }
        }
        guard !transaction.reviewed else { return }
        unreviewedIDs.insert(transaction.id)
        guard transaction.status.isEffective else { return }
        if CashflowPolicy.shared.countsTowardBreakdowns(transaction), transaction.categoryID == nil {
            uncategorizedCount += 1
        }
        if transaction.effectiveMerchantName == "Unbekannt"
            || (transaction.merchantID == nil && transaction.rawMerchantName == nil) {
            unknownMerchantCount += 1
        }
        if ReviewQueueBuilder.isUnusualCurrency(transaction, baseCurrency: baseCurrency, accountCurrencies: accountCurrencies, converter: converter) {
            foreignCurrencyCount += 1
        }
        if transaction.isWalletShortcutPending,
           now.timeIntervalSince(transaction.displayDate) >= WalletPaymentOrigin.unconfirmedPendingReviewAge {
            staleWalletPendingCandidates.append((transaction.accountID, transaction.displayDate))
        }
    }

    func summary(calendar: Calendar = .current) -> ReviewSummary {
        let transferCandidateCount = TransferDetector().detect(transfers, calendar: calendar)
            .reduce(into: 0) { count, candidate in
                if unreviewedIDs.contains(candidate.debitTransactionID) { count += 1 }
                if unreviewedIDs.contains(candidate.creditTransactionID) { count += 1 }
            }
        let unconfirmedPendingCount = staleWalletPendingCandidates.reduce(into: 0) { count, candidate in
            guard let latest = latestAuthoritativeByAccount[candidate.accountID],
                  latest.timeIntervalSince(candidate.displayDate) >= WalletPaymentOrigin.authoritativeCoverageMargin else {
                return
            }
            count += 1
        }
        return ReviewSummary(
            uncategorizedCount: uncategorizedCount,
            unknownMerchantCount: unknownMerchantCount,
            transferCandidateCount: transferCandidateCount,
            foreignCurrencyCount: foreignCurrencyCount,
            unconfirmedPendingCount: unconfirmedPendingCount
        )
    }
}
