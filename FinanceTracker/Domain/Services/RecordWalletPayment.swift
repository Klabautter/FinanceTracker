import Foundation

enum RecordWalletPaymentError: Error, Equatable, Sendable {
    case accountNotFound
    case accountInactive
    case accountAmbiguous
    case invalidAmount(WalletAmountParseError)
}

enum RecordWalletPaymentOutcome: Equatable, Sendable {
    case recorded(Transaction, accountName: String)
    case duplicateTrigger(existing: Transaction, accountName: String)
    case alreadyConfirmed(existing: Transaction, accountName: String)
    case ignoredNotification(accountName: String?)
}

/// Serialisiert gleichzeitige Kurzbefehl-Aufrufe je Konto, sodass doppelte
/// parallele Auslösungen (z. B. Apple-Pay-Doppeltrigger) atomar abgefangen
/// werden, ohne globale Singletons zu nutzen (AGENTS #5).
actor WalletPaymentGate {
    private var activeLocks: Set<UUID> = []
    private var waiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]

    func withLock<T: Sendable>(
        accountID: UUID,
        operation: @Sendable () async throws -> T
    ) async rethrows -> T {
        if activeLocks.contains(accountID) {
            await withCheckedContinuation { continuation in
                waiters[accountID, default: []].append(continuation)
            }
        } else {
            activeLocks.insert(accountID)
        }

        defer {
            if var queue = waiters[accountID], !queue.isEmpty {
                let next = queue.removeFirst()
                if queue.isEmpty {
                    waiters.removeValue(forKey: accountID)
                } else {
                    waiters[accountID] = queue
                }
                next.resume()
            } else {
                activeLocks.remove(accountID)
            }
        }

        return try await operation()
    }
}

/// Erfasst eine per Apple-Wallet-/Kurzbefehle-Automation (Transaktions-Trigger
/// oder iOS-27-Mitteilungs-Trigger) gemeldete Kartenzahlung als vorgemerkte
/// Buchung (`status = .pending`).
///
/// Kein SwiftUI, kein SwiftData, kein AppIntents (AGENTS #1/#2).
struct RecordWalletPayment: Sendable {
    let accountRepository: any AccountRepository
    let transactionRepository: any TransactionRepository
    let categoryRepository: any CategoryRepository
    let ruleRepository: any CategoryRuleRepository
    let merchantRepository: any MerchantRepository
    let importBatchRepository: any ImportBatchRepository
    let gate: WalletPaymentGate

    struct Input: Sendable {
        let accountID: UUID?
        let amountText: String?
        let notificationText: String?
        let merchant: String?
        let cardName: String?
        let occurredAt: Date

        init(
            accountID: UUID? = nil,
            amountText: String? = nil,
            notificationText: String? = nil,
            merchant: String? = nil,
            cardName: String? = nil,
            occurredAt: Date = Date()
        ) {
            self.accountID = accountID
            self.amountText = amountText
            self.notificationText = notificationText
            self.merchant = merchant
            self.cardName = cardName
            self.occurredAt = occurredAt
        }
    }

    func execute(_ input: Input) async throws -> RecordWalletPaymentOutcome {
        let trimmedAmountText = input.amountText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNotification = input.notificationText?.trimmingCharacters(in: .whitespacesAndNewlines)

        // Ablehnungs-/Eingangs-Signale in einer mitgegebenen Push-Mitteilung
        // immer ZUERST abfangen – auch wenn `amountText` gefüllt ist oder kein
        // Konto zugeordnet werden konnte.
        if let trimmedNotification, !trimmedNotification.isEmpty,
           WalletNotificationParser.containsIgnoredSignal(title: input.merchant, body: trimmedNotification) {
            let accounts = try? await accountRepository.accounts()
            let name = input.accountID.flatMap { id in accounts?.first(where: { $0.id == id })?.name }
            return .ignoredNotification(accountName: name)
        }

        let accounts = try await accountRepository.accounts()
        let account: Account
        if let accountID = input.accountID {
            guard let found = accounts.first(where: { $0.id == accountID }) else {
                throw RecordWalletPaymentError.accountNotFound
            }
            guard found.isActive else {
                throw RecordWalletPaymentError.accountInactive
            }
            account = found
        } else {
            guard let matched = WalletAccountMatcher.matchAccount(for: input.cardName, among: accounts) else {
                throw RecordWalletPaymentError.accountAmbiguous
            }
            account = matched
        }

        // Betrag und optional Händler parsen (direkter Text oder iOS-27-Mitteilungstext).
        let parsedMoney: Money
        var resolvedMerchantText = input.merchant?.trimmingCharacters(in: .whitespacesAndNewlines)

        if let trimmedAmountText, !trimmedAmountText.isEmpty {
            do {
                parsedMoney = try WalletAmountParser.parse(text: trimmedAmountText, fallbackCurrency: account.currency)
            } catch let error as WalletAmountParseError {
                throw RecordWalletPaymentError.invalidAmount(error)
            }
        } else if let trimmedNotification, !trimmedNotification.isEmpty {
            let notificationResult: WalletNotificationParseResult
            do {
                notificationResult = try WalletNotificationParser.parse(
                    title: resolvedMerchantText,
                    body: trimmedNotification,
                    fallbackCurrency: account.currency,
                    accountNames: accounts.map(\.name)
                )
            } catch let error as WalletAmountParseError {
                throw RecordWalletPaymentError.invalidAmount(error)
            }
            switch notificationResult {
            case .ignoredNonPurchase:
                return .ignoredNotification(accountName: account.name)
            case .payment(let money, let extractedMerchant):
                parsedMoney = money
                // Im Mitteilungspfad IMMER das bereinigte Parser-Ergebnis übernehmen
                // (auch `nil`), damit generische App-Titel wie „Kartenzahlung“ oder
                // „Trade Republic“ nie als Händler gespeichert werden.
                resolvedMerchantText = extractedMerchant
            }
        } else {
            throw RecordWalletPaymentError.invalidAmount(.empty)
        }

        let rawMerchant = (resolvedMerchantText?.isEmpty == false)
            ? resolvedMerchantText.map(Self.removingWalletLocation)
            : nil
        let trimmedCard = input.cardName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cardLabel = (trimmedCard?.isEmpty == false) ? trimmedCard : nil

        return try await gate.withLock(accountID: account.id) {
            try await recordLocked(
                account: account,
                parsedMoney: parsedMoney,
                rawMerchant: rawMerchant,
                cardLabel: cardLabel,
                occurredAt: input.occurredAt
            )
        }
    }

    /// Apple Wallet hängt den Ort an den Händler an („Bistro Nord. Musterstadt, Musterstadt“).
    /// Ohne Kürzung entstünde je Ort ein eigener Händler, und der Ortsname
    /// würde beim Bankabgleich als Händlerähnlichkeit zählen. Mindestens drei
    /// Zeichen vor dem Punkt, damit „Dr. Müller, Wien“ erhalten bleibt.
    static func removingWalletLocation(_ merchant: String) -> String {
        merchant.replacingOccurrences(
            of: #"^(.{3,})\.\s+[^.,\d]+,\s*[^.,\d]+$"#,
            with: "$1",
            options: .regularExpression
        )
    }

    private func recordLocked(
        account: Account,
        parsedMoney: Money,
        rawMerchant: String?,
        cardLabel: String?,
        occurredAt: Date
    ) async throws -> RecordWalletPaymentOutcome {
        let debitMoney = Money(amount: -abs(parsedMoney.amount), currency: parsedMoney.currency)
        let description: String? = switch (rawMerchant, cardLabel) {
        case (let m?, let c?): "\(m) (Apple Pay · \(c))"
        case (let m?, nil): m
        case (nil, let c?): "Apple Pay (\(c))"
        case (nil, nil): "Apple Pay"
        }

        // Zeitraum rund um den Tap abfragen (asymmetrisch: -24 h bis +7 Tage).
        let windowStart = occurredAt.addingTimeInterval(-WalletPaymentMatcher.maxBeforeTapTolerance)
        let windowEnd = occurredAt.addingTimeInterval(WalletPaymentMatcher.maxAfterTapTolerance)
        var recentQuery = TransactionQuery()
        recentQuery.accountIDs = [account.id]
        recentQuery.dateInterval = DateInterval(start: windowStart, end: windowEnd)
        let existingRecent = try await transactionRepository.transactions(matching: recentQuery)

        let matcher = WalletPaymentMatcher()
        if let duplicate = matcher.duplicateTrigger(
            accountID: account.id,
            amount: debitMoney,
            merchant: rawMerchant,
            at: occurredAt,
            among: existingRecent
        ) {
            return .duplicateTrigger(existing: duplicate, accountName: account.name)
        }

        let transactionID = UUID()
        let batchID = UUID()
        var draft = Transaction(
            id: transactionID,
            accountID: account.id,
            source: .manual,
            externalID: nil,
            sourceFingerprint: "\(WalletPaymentOrigin.fingerprintPrefix)\(transactionID.uuidString)",
            status: .pending,
            kind: .purchase,
            amount: debitMoney,
            bookedAt: nil,
            authorizedAt: occurredAt,
            rawDescription: description,
            rawMerchantName: rawMerchant,
            merchantDisplayName: nil,
            categoryID: nil,
            paymentMethod: .cardPresent,
            importBatchID: batchID,
            createdAt: occurredAt,
            updatedAt: occurredAt
        )

        if let existingBankOrFile = matcher.matchAuthoritative(for: draft, among: existingRecent) {
            return .alreadyConfirmed(existing: existingBankOrFile, accountName: account.name)
        }

        // Händler inkl. bekannter Aliasse auflösen (vermeidet doppelte Händler).
        var merchantToUpsert: Merchant?
        if let rawMerchant {
            let merchantIndex = MerchantKeyIndex(try await merchantRepository.merchants())
            let resolution = MerchantNormalizer().resolve(rawDescriptor: rawMerchant, index: merchantIndex)
            draft.merchantID = resolution.merchantID
            draft.merchantDisplayName = resolution.displayName
            merchantToUpsert = resolution.merchantToUpsert
        }

        // Leaf-only-Kategorisierung nach Nutzerregeln vor Systemregeln (AGENTS #22/#29).
        let categories = try await categoryRepository.categories()
        let assignableIDs = Set(CategoryHierarchy().assignableCategories(in: categories).map(\.id))
        let rules = try await ruleRepository.rules()
        let compiled = CategoryRuleEngine().compile(rules, assignableCategoryIDs: assignableIDs)
        _ = compiled.apply(to: &draft)

        if let merchantToUpsert {
            try await merchantRepository.upsert([merchantToUpsert])
        }

        let batch = ImportBatch(
            id: batchID,
            providerIdentifier: WalletPaymentOrigin.providerIdentifier,
            sourceRaw: TransactionSource.manual.rawValue,
            fileName: cardLabel ?? account.name,
            fileHashSHA256: ImportBatch.fileHash(of: Data("wallet|\(transactionID.uuidString)".utf8)),
            startedAt: occurredAt,
            completedAt: occurredAt,
            totalRows: 1,
            importedCount: 1,
            updatedCount: 0,
            duplicateCount: 0,
            failedCount: 0,
            mutations: [ImportMutation(transactionID: transactionID, kind: .inserted, previousSnapshot: nil)]
        )

        try await importBatchRepository.commitImport(batch: batch, inserts: [draft], updates: [])
        return .recorded(draft, accountName: account.name)
    }
}

/// Bereinigt nach dem iCloud-Einspielen (Mac-Bankabruf vs. iPhone-Kurzbefehl)
/// offene Wallet-Vormerkungen, für die bereits eine passende Bank- oder
/// Datei-Buchung auf demselben Konto vorliegt.
///
/// Die Vormerkung bleibt und übernimmt die Bankdaten; was der Nutzer an der
/// Bankzeile angelegt hat (Notiz, Splits, Belege, Zahlungszuordnungen …),
/// zieht mit um. Haben beide Zeilen eigene Splits oder Gruppenanteile, oder
/// passten die Splits nicht mehr zum Bankbetrag, ginge dabei etwas verloren:
/// Solche Paare bleiben stehen.
struct ReconcileWalletPayments: Sendable {
    let transactionRepository: any TransactionRepository
    let splitRepository: any TransactionSplitRepository
    let sharedExpenseShareRepository: any SharedExpenseShareRepository

    @discardableResult
    func run() async throws -> Int {
        var pendingQuery = TransactionQuery()
        pendingQuery.statuses = [.pending]
        pendingQuery.sources = [.manual]
        let pendingManuals = try await transactionRepository.transactions(matching: pendingQuery)
        let walletPendings = pendingManuals
            .filter(\.isWalletShortcutPending)
            .sorted { ($0.displayDate, $0.id.uuidString) < ($1.displayDate, $1.id.uuidString) }
        guard !walletPendings.isEmpty else { return 0 }

        let byAccount = Dictionary(grouping: walletPendings, by: \.accountID)
        let matcher = WalletPaymentMatcher()
        var mergedCount = 0

        for (accountID, pendings) in byAccount {
            guard let minDate = pendings.map(\.displayDate).min(),
                  let maxDate = pendings.map(\.displayDate).max() else {
                continue
            }
            var query = TransactionQuery()
            query.accountIDs = [accountID]
            query.dateInterval = DateInterval(
                start: minDate.addingTimeInterval(-WalletPaymentMatcher.maxBeforeTapTolerance),
                end: maxDate.addingTimeInterval(WalletPaymentMatcher.maxAfterTapTolerance)
            )
            var candidates = try await transactionRepository.transactions(matching: query)
                .filter { $0.status.isEffective && $0.source != .manual && !$0.isWalletShortcutOrigin }

            var keptRows: [Transaction] = []
            var removing: [Transaction.ID: Transaction.ID] = [:]

            for pending in pendings {
                guard let bank = matcher.matchAuthoritative(for: pending, among: candidates) else {
                    continue
                }
                candidates.removeAll { $0.id == bank.id }
                guard try await canMerge(bank, into: pending) else { continue }
                keptRows.append(Self.adopting(bank, into: pending))
                removing[bank.id] = pending.id
            }

            if !removing.isEmpty {
                try await transactionRepository.mergeTransactions(into: keptRows, removing: removing)
                mergedCount += removing.count
            }
        }

        return mergedCount
    }

    private func canMerge(_ bank: Transaction, into pending: Transaction) async throws -> Bool {
        let pendingSplits = try await splitRepository.splitLines(parentTransactionID: pending.id)
        if !pendingSplits.isEmpty {
            guard pending.amount == bank.amount,
                  try await splitRepository.splitLines(parentTransactionID: bank.id).isEmpty else { return false }
        }
        let pendingShares = try await sharedExpenseShareRepository.shares(transactionID: pending.id)
        guard !pendingShares.isEmpty else { return true }
        return try await sharedExpenseShareRepository.shares(transactionID: bank.id).isEmpty
    }

    private static func adopting(_ bank: Transaction, into pending: Transaction) -> Transaction {
        var adopted = pending
        adopted.source = bank.source
        adopted.externalID = bank.externalID
        adopted.sourceFingerprint = bank.sourceFingerprint
        if adopted.status.canTransition(to: bank.status) {
            adopted.status = bank.status
        }
        if bank.kind != .unknown { adopted.kind = bank.kind }
        adopted.amount = bank.amount
        adopted.originalAmount = bank.originalAmount ?? adopted.originalAmount
        adopted.originalCurrency = bank.originalCurrency ?? adopted.originalCurrency
        if let bookedAt = bank.bookedAt { adopted.bookedAt = bookedAt }
        if let valueDate = bank.valueDate { adopted.valueDate = valueDate }
        adopted.authorizedAt = pending.authorizedAt ?? bank.authorizedAt
        if let desc = bank.rawDescription { adopted.rawDescription = desc }
        if let rawMerchant = bank.rawMerchantName { adopted.rawMerchantName = rawMerchant }
        if let merchantID = bank.merchantID { adopted.merchantID = merchantID }
        if let displayName = bank.merchantDisplayName { adopted.merchantDisplayName = displayName }
        if adopted.categoryID == nil { adopted.categoryID = bank.categoryID }
        if let paymentMethod = bank.paymentMethod { adopted.paymentMethod = paymentMethod }
        if let cashback = bank.cashbackAmount { adopted.cashbackAmount = cashback }
        if let cashbackCurrency = bank.cashbackCurrency { adopted.cashbackCurrency = cashbackCurrency }
        adopted.importBatchID = bank.importBatchID
        adopted.updatedAt = Date()
        return adopted
    }
}
