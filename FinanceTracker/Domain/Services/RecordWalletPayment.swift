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

    init(
        accountRepository: any AccountRepository,
        transactionRepository: any TransactionRepository,
        categoryRepository: any CategoryRepository,
        ruleRepository: any CategoryRuleRepository,
        merchantRepository: any MerchantRepository,
        importBatchRepository: any ImportBatchRepository,
        gate: WalletPaymentGate = WalletPaymentGate()
    ) {
        self.accountRepository = accountRepository
        self.transactionRepository = transactionRepository
        self.categoryRepository = categoryRepository
        self.ruleRepository = ruleRepository
        self.merchantRepository = merchantRepository
        self.importBatchRepository = importBatchRepository
        self.gate = gate
    }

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
            var merchantIndex = MerchantKeyIndex(try await merchantRepository.merchants())
            let resolution = MerchantNormalizer().resolve(rawDescriptor: rawMerchant, index: &merchantIndex)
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
/// Sicherheitsregeln:
/// - Speichert die übernommene Zeile IMMER vor dem Löschen des Duplikats,
///   damit deren `ImportBatch` nicht als vermeintlich leer mitgelöscht wird
///   (sonst scheitern Backups an „Importnachweis fehlt“).
/// - Schützt Splits, Belege, Gruppenanteile und Sammlungs-Overrides auf
///   beiden Seiten: Besitzt ausschließlich die Bankzeile solche Nutzerdaten,
///   bleibt die Bank-ID erhalten; besitzen beide Seiten eigene Splits/Belege
///   oder würde eine Betragsänderung bestehende Splits ungültig machen, wird
///   nicht automatisch gelöscht.
struct ReconcileWalletPayments: Sendable {
    let transactionRepository: any TransactionRepository
    let annotationRepository: (any TransactionAnnotationRepository)?
    let splitRepository: (any TransactionSplitRepository)?
    let attachmentRepository: (any TransactionAttachmentRepository)?
    let sharedExpenseShareRepository: (any SharedExpenseShareRepository)?
    let collectionOverrideRepository: (any TransactionCollectionOverrideRepository)?

    init(
        transactionRepository: any TransactionRepository,
        annotationRepository: (any TransactionAnnotationRepository)? = nil,
        splitRepository: (any TransactionSplitRepository)? = nil,
        attachmentRepository: (any TransactionAttachmentRepository)? = nil,
        sharedExpenseShareRepository: (any SharedExpenseShareRepository)? = nil,
        collectionOverrideRepository: (any TransactionCollectionOverrideRepository)? = nil
    ) {
        self.transactionRepository = transactionRepository
        self.annotationRepository = annotationRepository
        self.splitRepository = splitRepository
        self.attachmentRepository = attachmentRepository
        self.sharedExpenseShareRepository = sharedExpenseShareRepository
        self.collectionOverrideRepository = collectionOverrideRepository
    }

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

            var rowsToUpsert: [Transaction] = []
            var redundantIDsToDelete = Set<UUID>()
            let now = Date()

            for pending in pendings {
                guard let bank = matcher.matchAuthoritative(for: pending, among: candidates) else {
                    continue
                }
                candidates.removeAll { $0.id == bank.id }

                let pendingDependents = try await userDependentsSummary(for: pending.id)
                let bankDependents = try await userDependentsSummary(for: bank.id)

                // Besitzen beide Seiten eigene Splits/Belege/Anteile/Overrides,
                // nicht still verwerfen.
                if pendingDependents.hasAny && bankDependents.hasAny {
                    continue
                }
                // Würde ein abweichender Bankbetrag bestehende Wallet-Splits
                // ungültig machen (Backup-Invariante), nicht still überschreiben.
                if pendingDependents.hasSplits && pending.amount != bank.amount {
                    continue
                }

                if bankDependents.hasAny && !pendingDependents.hasAny {
                    // Bank-ID trägt Splits/Belege → Bank-ID behalten und
                    // Wallet-Metadaten (authorizedAt, fehlende Kategorie/Annotation) übertragen.
                    var keptBank = bank
                    keptBank.authorizedAt = pending.authorizedAt ?? bank.authorizedAt
                    if keptBank.categoryID == nil {
                        keptBank.categoryID = pending.categoryID
                    }
                    keptBank.updatedAt = now
                    rowsToUpsert.append(keptBank)
                    redundantIDsToDelete.insert(pending.id)

                    try await mergeMissingAnnotation(from: pending.id, into: bank.id, now: now)
                } else {
                    // Standardfall: Wallet-ID behalten (Belege/Splits/Overrides/Kategorie
                    // bleiben erhalten) und führende Bank-/Auszugsdaten übernehmen.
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
                    adopted.updatedAt = now
                    rowsToUpsert.append(adopted)
                    redundantIDsToDelete.insert(bank.id)

                    try await mergeMissingAnnotation(from: bank.id, into: pending.id, now: now)
                }
            }

            // WICHTIG: Erst upserten (hängt `importBatchID` auf die behaltene Zeile um),
            // DANACH das Duplikat löschen – sonst löscht `deleteTransactions` den
            // vermeintlich leeren ImportBatch und bricht anschließende Backups!
            if !rowsToUpsert.isEmpty {
                try await transactionRepository.upsert(rowsToUpsert)
                mergedCount += rowsToUpsert.count
            }
            if !redundantIDsToDelete.isEmpty {
                try await transactionRepository.deleteTransactions(ids: redundantIDsToDelete)
            }
        }

        return mergedCount
    }

    private struct UserDependentsSummary {
        let hasSplits: Bool
        let hasAttachments: Bool
        let hasShares: Bool
        let hasCollectionOverrides: Bool

        var hasAny: Bool {
            hasSplits || hasAttachments || hasShares || hasCollectionOverrides
        }
    }

    private func userDependentsSummary(for transactionID: UUID) async throws -> UserDependentsSummary {
        let hasSplits: Bool
        if let splitRepository {
            hasSplits = !(try await splitRepository.splitLines(parentTransactionID: transactionID)).isEmpty
        } else {
            hasSplits = false
        }

        let hasAttachments: Bool
        if let attachmentRepository {
            hasAttachments = !(try await attachmentRepository.attachments(transactionID: transactionID)).isEmpty
        } else {
            hasAttachments = false
        }

        let hasShares: Bool
        if let sharedExpenseShareRepository {
            hasShares = !(try await sharedExpenseShareRepository.shares(transactionID: transactionID)).isEmpty
        } else {
            hasShares = false
        }

        let hasOverrides: Bool
        if let collectionOverrideRepository {
            hasOverrides = try await collectionOverrideRepository.allOverrides()
                .contains { $0.transactionID == transactionID }
        } else {
            hasOverrides = false
        }

        return UserDependentsSummary(
            hasSplits: hasSplits,
            hasAttachments: hasAttachments,
            hasShares: hasShares,
            hasCollectionOverrides: hasOverrides
        )
    }

    private func mergeMissingAnnotation(from sourceID: UUID, into targetID: UUID, now: Date) async throws {
        guard let annotationRepository,
              let sourceAnnotation = try await annotationRepository.annotation(transactionID: sourceID) else {
            return
        }
        var targetAnnotation = try await annotationRepository.annotation(transactionID: targetID)
            ?? TransactionAnnotation(transactionID: targetID)
        var changed = false
        if targetAnnotation.note == nil, let note = sourceAnnotation.note {
            targetAnnotation.note = note
            changed = true
        }
        if (targetAnnotation.tagIDs ?? []).isEmpty,
           let sourceTags = sourceAnnotation.tagIDs,
           !sourceTags.isEmpty {
            targetAnnotation.tagIDs = sourceTags
            changed = true
        }
        if targetAnnotation.manualKindOverride == nil, let kindOverride = sourceAnnotation.manualKindOverride {
            targetAnnotation.manualKindOverride = kindOverride
            changed = true
        }
        if !targetAnnotation.reviewed && sourceAnnotation.reviewed {
            targetAnnotation.reviewed = true
            changed = true
        }
        if !targetAnnotation.excludedFromAnalytics && sourceAnnotation.excludedFromAnalytics {
            targetAnnotation.excludedFromAnalytics = true
            changed = true
        }
        if changed {
            targetAnnotation.updatedAt = now
            try await annotationRepository.upsert([targetAnnotation])
        }
    }
}
