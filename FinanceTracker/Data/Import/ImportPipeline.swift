import CryptoKit
import Foundation

struct ImportResult: Sendable, Equatable {
    let providerIdentifier: String
    let totalRows: Int
    let importedCount: Int
    let updatedCount: Int
    let duplicateCount: Int
    let failedCount: Int
    /// FileHash-Frühwarnung (#1): exakt gleiche Datei wurde schon importiert.
    /// Zählung bleibt row-level (kein Doppelzählen, kein stilles Verwerfen).
    var isExactFileReplay: Bool = false
    /// Cross-Source-Prüfhinweise (Warnungen, keine Fehler): gleiche reale
    /// Buchung aus anderer Quelle. Zählt NICHT als Duplikat/Fehler (#18).
    var crossSourceHintCount: Int = 0
    /// Zeilen, die auf dem Konto schon aus einer anderen Quelle vorliegen
    /// (z. B. PDF-Auszug und CSV-Export derselben Karte) und deshalb nicht
    /// importiert wurden. Gezählt und sichtbar, nicht still verworfen.
    var crossSourceDuplicateCount: Int = 0
    /// Aus der Datei übernommener Kontostand.
    var savedBalance: ReportedBalance?
    /// Im `updatedCount` enthaltene Vormerkungen, die der Bankabruf
    /// storniert hat, weil die Bank sie nicht mehr meldet.
    var cancelledPendingCount: Int = 0
    /// Vormerkungen, deren Abrechnung schon in derselben Datei enthalten war.
    var resolvedPendingCount: Int = 0
    /// Frühestes und spätestes Buchungsdatum der importierten/aktualisierten
    /// Buchungen, damit nach dem Import sofort klar ist, in welchem Zeitraum
    /// sie erscheinen.
    var earliestTransactionDate: Date? = nil
    var latestTransactionDate: Date? = nil
    /// Der Kontostand aus der Datei konnte nicht gespeichert werden. Nicht
    /// fatal (die Buchungen sind gespeichert), aber sichtbar statt still
    /// verschluckt (§18).
    var reportedBalanceSaveFailed: Bool = false
    /// Nicht-fatale Hinweise zum Import, für die Zusammenfassung.
    var warnings: [String] = []

    /// UI-Label für Duplikate, bewusst identisch mit der ImportView-Preview
    /// („Duplikate übersprungen: N"), damit Summary + Preview konsistent bleiben (#5).
    static var duplicateLabel: String { String(localized: "Duplikate übersprungen") }

    static var reportedBalanceSaveFailedWarning: String {
        String(localized: "Kontostand aus der Datei konnte nicht gespeichert werden")
    }

    var summaryMessage: String {
        var parts = [String(localized: "Importiert: \(importedCount)")]
        if updatedCount > cancelledPendingCount {
            parts.append(String(localized: "Aktualisiert (Vorgemerkt → Gebucht): \(updatedCount - cancelledPendingCount)"))
        }
        if cancelledPendingCount > 0 {
            parts.append(String(localized: "Vormerkungen storniert: \(cancelledPendingCount)"))
        }
        if resolvedPendingCount > 0 {
            parts.append(String(localized: "Vormerkungen zusammengeführt: \(resolvedPendingCount)"))
        }
        if duplicateCount > 0 {
            parts.append("\(Self.duplicateLabel): \(duplicateCount)")
        }
        if failedCount > 0 {
            parts.append(String(localized: "Fehlgeschlagen: \(failedCount)"))
        }
        if crossSourceDuplicateCount > 0 {
            parts.append(String(localized: "Bereits vorhanden (andere Quelle): \(crossSourceDuplicateCount)"))
        }
        if crossSourceHintCount > 0 {
            parts.append(String(localized: "Prüfhinweise (andere Quelle): \(crossSourceHintCount)"))
        }
        if isExactFileReplay {
            parts.append(ImportDedupNotices.fileAlreadyImported)
        }
        parts.append(contentsOf: warnings)
        return parts.joined(separator: " · ")
    }
}

/// Zentrale UI-Hinweistexte für Dedup-Edge-Cases (keine Business-Logik
/// in Views: Views zeigen nur diese Strings an).
enum ImportDedupNotices: Sendable {
    /// FileHash-Frühwarnung: exakter Datei-Replay.
    static var fileAlreadyImported: String { String(localized: "Datei wurde bereits importiert") }
    static var fileReplayDetail: String {
        String(localized: "Datei wurde bereits importiert. Zeilen werden erneut als Duplikate geprüft, es wird nichts doppelt gezählt.")
    }
    /// Konto-scharfer Fingerprint: gleiche Zeilen auf einem
    /// anderen Konto sind bewusst KEINE Duplikate.
    static var differentAccountHint: String {
        String(localized: "Gleiche Zeilen auf einem anderen Konto werden bewusst nicht als Duplikate gewertet (konto-scharfer Fingerprint aus Konto, Quelle, Währung und Betrag/Text).")
    }
}

/// Dateiformat eines Imports. PDF-Auszug und CSV-Export derselben Karte
/// beschreiben dieselben Buchungen unterschiedlich und werden deshalb
/// unscharf abgeglichen.
enum ImportFileFormat: Sendable, Hashable {
    case pdf
    case spreadsheet
    case table

    init(_ file: ImportFile) {
        if PDFStatementConverter.isPDF(file.data) {
            self = .pdf
        } else if file.data.starts(with: [0x50, 0x4B]) {
            self = .spreadsheet
        } else {
            self = .table
        }
    }

    init?(fileName: String) {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "pdf": self = .pdf
        case "xlsx", "xls", "numbers": self = .spreadsheet
        case "csv", "tsv", "txt": self = .table
        default: return nil
        }
    }
}

private struct ExternalTransactionKey: Hashable, Sendable {
    let accountID: UUID
    let source: TransactionSource
    let currency: CurrencyCode
    let externalID: String
}

struct PreparedImport: Sendable, Equatable {
    let targetAccountID: UUID
    let providerIdentifier: String
    let totalRows: Int
    let transactions: [Transaction]
    let updates: [Transaction]
    let duplicateCount: Int
    let failedCount: Int
    var issues: [ImportRowIssue] = []
    var mutations: [ImportMutation] = []
    var newMerchants: [Merchant] = []
    var batch: ImportBatch?
    /// FileHash-Frühwarnung (#1): exakt gleiche Datei (gleicher Hash) wurde
    /// schon importiert. Preview zeigt den Hinweis, Zählung bleibt row-level.
    var isExactFileReplay: Bool = false
    /// Prüfhinweise: Zeilen, die trotz vorhandener Buchung aus anderer
    /// Quelle importiert werden (Bankabruf oder „Trotzdem importieren“).
    var crossSourceHints: [ImportRowIssue] = []
    /// Zeilen, die schon aus einer anderen Quelle auf dem Konto liegen und
    /// übersprungen werden (je Zeile ein Hinweis mit der vorhandenen Quelle).
    var crossSourceDuplicates: [ImportRowIssue] = []
    /// Buchungsarten, deren Bedeutung die App nicht kennt (nach Vorzeichen
    /// importiert); die Vorschau lässt sie zuordnen.
    var unknownTypes: [UnknownTransactionType] = []
    /// Dezimaltrenner, mit dem mehrdeutige Beträge vorläufig gelesen wurden;
    /// gesetzt heißt: der Import braucht eine Bestätigung.
    var assumedDecimalSeparator: Character?
    /// Ein mehrdeutiger Betrag aus der Datei für die Rückfrage.
    var ambiguousAmountExample: String?
    var ambiguousDateExample: String?
    var usedSavedFormat = false
    var pages: [StatementPage] = []
    var inferredDirection = false
    var reviewTextLayout = false
    var reconciliation: [StatementReconciliation] = []
    var mapping: GenericCSVMapping?
    var reviewConfirmed = false

    var needsReview: Bool {
        reviewTextLayout || pages.contains(where: \.needsReview) || reconciliation.contains(where: \.needsReview)
    }

    var canCommit: Bool { !requiresFormatChoice && (!needsReview || reviewConfirmed) }

    /// Stand nach der letzten Buchung der Datei (Saldo-Spalte), in der
    /// Währung des Zielkontos.
    var reportedBalance: ReportedBalance?
    var withheldBalance = false
    /// Der Stand aus der Datei ist neuer als der gespeicherte. Dann lässt er
    /// sich auch übernehmen, wenn alle Buchungen schon vorhanden sind.
    var reportedBalanceIsNew = false

    /// Vormerkungen, die der Bankabruf storniert hat, weil die Bank sie
    /// nicht mehr meldet. Sie stehen auch in `updates`.
    var cancelledPendingCount = 0
    var resolvedPendingCount = 0

    /// Währung, in der (fast) alle neuen Buchungen der Datei stehen, wenn
    /// sie nicht die des Kontos ist. Sie zählen dann nicht im Kontostand.
    var foreignFileCurrency: CurrencyCode?
    /// Das Zielkonto hat noch keine Buchungen: Seine Währung lässt sich
    /// noch an die Datei anpassen.
    var targetAccountIsEmpty = false

    var requiresFormatChoice: Bool { ambiguousDateExample != nil || assumedDecimalSeparator != nil }

    func validateForCommit() throws {
        if needsReview && !reviewConfirmed {
            throw ImportError.unsupportedFormat(reason: String(localized: "Bitte prüfe zuerst die Hinweise zu den Seiten und Kontoständen."))
        }
        if requiresFormatChoice {
            throw ImportError.unsupportedFormat(reason: String(localized: "Bitte bestätige zuerst das Datums- und Zahlenformat."))
        }
    }

    var hasChanges: Bool {
        !transactions.isEmpty || !updates.isEmpty || reportedBalanceIsNew
    }

    var fileReplayNotice: String? {
        isExactFileReplay ? ImportDedupNotices.fileReplayDetail : nil
    }

    var importResultPreview: ImportResult {
        let dates = (transactions + updates).map(\.displayDate)
        return ImportResult(
            providerIdentifier: providerIdentifier,
            totalRows: totalRows,
            importedCount: transactions.count,
            updatedCount: updates.count,
            duplicateCount: duplicateCount,
            failedCount: failedCount,
            isExactFileReplay: isExactFileReplay,
            crossSourceHintCount: crossSourceHints.count,
            crossSourceDuplicateCount: crossSourceDuplicates.count,
            cancelledPendingCount: cancelledPendingCount,
            resolvedPendingCount: resolvedPendingCount,
            earliestTransactionDate: dates.min(),
            latestTransactionDate: dates.max()
        )
    }
}

struct ImportPipeline: Sendable {
    private let providers: [any ImportProvider]
    private let transactionRepository: any TransactionRepository
    private let ruleRepository: (any CategoryRuleRepository)?
    private let importBatchRepository: (any ImportBatchRepository)?
    private let merchantRepository: (any MerchantRepository)?
    private let categoryRepository: (any CategoryRepository)?
    private let accountRepository: (any AccountRepository)?

    init(
        providers: [any ImportProvider],
        transactionRepository: any TransactionRepository,
        ruleRepository: (any CategoryRuleRepository)? = nil,
        importBatchRepository: (any ImportBatchRepository)? = nil,
        merchantRepository: (any MerchantRepository)? = nil,
        categoryRepository: (any CategoryRepository)? = nil,
        accountRepository: (any AccountRepository)? = nil
    ) {
        self.providers = providers
        self.transactionRepository = transactionRepository
        self.ruleRepository = ruleRepository
        self.importBatchRepository = importBatchRepository
        self.merchantRepository = merchantRepository
        self.categoryRepository = categoryRepository
        self.accountRepository = accountRepository
    }

    func run(
        _ file: ImportFile,
        into accountID: UUID,
        preferredProviderIdentifier: String? = nil
    ) async throws -> ImportResult {
        let prepared = try await prepare(file, into: accountID, preferredProviderIdentifier: preferredProviderIdentifier)
        return try await commit(prepared)
    }

    /// Abstand, um den das Datumsfenster des Abgleichs über die gemeldeten
    /// Buchungen hinausreicht. Deckt den Abgleich mit Datei-Importen
    /// (`CrossSourceDuplicateMatcher.dateTolerance`, drei Tage) mit Reserve.
    static let reconciliationMargin: TimeInterval = 7 * 24 * 3600

    /// Die gespeicherten Buchungen, die zu den gemeldeten gehören können:
    /// - gleicher Fingerabdruck heißt gleiches Datum, also im Fenster der
    ///   gemeldeten Tage;
    /// - dieselbe Bank-ID, egal an welchem Tag;
    /// - offene (und vom Abruf stornierte) Vormerkungen, egal an welchem Tag;
    /// - dieselbe Buchung aus einer Datei, wenige Tage daneben.
    /// Trägt eine gemeldete Zeile gar kein Datum, lässt sich kein Fenster
    /// bilden; dann wird wie bisher der ganze Kontobestand geladen.
    private func reconciliationCandidates(
        for imported: [ImportedTransaction],
        accountID: UUID,
        tracksPending: Bool
    ) async throws -> [Transaction] {
        let dates = imported.map { $0.bookedAt ?? $0.authorizedAt }
        guard !dates.contains(where: { $0 == nil }) else {
            var accountQuery = TransactionQuery()
            accountQuery.accountIDs = [accountID]
            return try await transactionRepository.transactions(matching: accountQuery)
        }
        let known = dates.compactMap { $0 }
        let window: DateInterval? = known.min().flatMap { earliest in
            known.max().map { latest in
                DateInterval(
                    start: earliest.addingTimeInterval(-Self.reconciliationMargin),
                    end: latest.addingTimeInterval(Self.reconciliationMargin)
                )
            }
        }
        return try await transactionRepository.reconciliationCandidates(
            accountID: accountID,
            window: window,
            externalIDs: Set(imported.compactMap(\.externalID)),
            statuses: tracksPending ? [.pending, .cancelled] : [.pending]
        )
    }

    /// - Parameter pendingCompleteSince: Nur beim Bankabruf gesetzt: Die
    ///   Liste enthält ALLE Umsätze des Kontos ab diesem Zeitpunkt, auch die
    ///   vorgemerkten. Eine gespeicherte Vormerkung ab diesem Datum, die
    ///   nicht mehr vorkommt, hat die Bank verworfen oder unter anderem
    ///   Betrag gebucht: Sie wird storniert (bleibt sichtbar, zählt nicht
    ///   mehr; AGENTS #21) und steht mit ihrem alten Zustand im Importverlauf.
    ///   Bucht oder meldet die Bank sie später doch, lebt dieselbe Zeile
    ///   wieder auf. `nil` (Dateien): keine Aussage, nichts wird storniert.
    @discardableResult
    func commitParsedTransactions(
        _ importedTransactions: [ImportedTransaction],
        source: TransactionSource,
        providerIdentifier: String,
        into accountID: UUID,
        pendingCompleteSince: Date? = nil
    ) async throws -> ImportResult {
        let tracksPending = pendingCompleteSince != nil
        // Nur der Teil des Kontos, gegen den diese Antwort abgeglichen werden
        // kann (Roadmap 3.3), statt des ganzen Kontobestands; die Zeilen
        // dieser Quelle sind eine Teilmenge davon.
        let accountWideExisting = try await reconciliationCandidates(
            for: importedTransactions,
            accountID: accountID,
            tracksPending: tracksPending
        )
        let existing = accountWideExisting.filter { $0.source == source }
        var existingByFingerprint: [String: Transaction] = [:]
        for txn in existing {
            guard let fp = txn.sourceFingerprint else { continue }
            if existingByFingerprint[fp] == nil {
                existingByFingerprint[fp] = txn
            }
        }
        let existingExternalIDs = Set(existing.compactMap { txn -> ExternalTransactionKey? in
            guard let externalID = txn.externalID else { return nil }
            return Self.externalKey(
                accountID: txn.accountID,
                source: txn.source,
                currency: txn.amount.currency,
                externalID: externalID
            )
        })
        var existingByExternalKey: [ExternalTransactionKey: Transaction] = [:]
        for txn in existing {
            guard let externalID = txn.externalID else { continue }
            let key = Self.externalKey(
                accountID: txn.accountID,
                source: txn.source,
                currency: txn.amount.currency,
                externalID: externalID
            )
            if existingByExternalKey[key] == nil { existingByExternalKey[key] = txn }
        }
        // Vom Abruf stornierte Vormerkungen bleiben Ziel einer späteren Buchung.
        let pendingCandidates = existing.filter {
            $0.status == .pending || (tracksPending && $0.status == .cancelled)
        }
        /// Gespeicherte Zeilen, die in dieser Antwort wieder vorkommen.
        var reportedExistingIDs = Set<UUID>()

        // Liegt dieselbe Buchung schon aus einer Datei auf dem Konto, legt
        // der Abruf keinen zweiten Eintrag an, sondern übernimmt den
        // vorhandenen: Bankdaten kommen dazu, Kategorie, Notiz, Tags und
        // Belege bleiben (gleiche ID). Danach greift die Bank-Kennung.
        let crossSourceMatcher = CrossSourceDuplicateMatcher()
        let walletMatcher = WalletPaymentMatcher()
        var crossSourceCandidates = accountWideExisting.filter { $0.source != source }

        let rules: [CategoryRule]
        if let ruleRepository {
            rules = try await ruleRepository.rules()
        } else {
            rules = []
        }
        let assignableCategoryIDs = try await loadAssignableCategoryIDs()
        let compiledCategoryRules = CategoryRuleEngine().compile(
            rules,
            assignableCategoryIDs: assignableCategoryIDs
        )
        var knownMerchants = MerchantKeyIndex(try await merchantRepository?.merchants() ?? [])
        var merchantUpserts: [Merchant.ID: Merchant] = [:]
        let reconciler = PendingBookedReconciler()
        var availableCandidates = pendingCandidates

        var seenFingerprints = Set<String>()
        var seenExternalKeys = Set<ExternalTransactionKey>()
        var inserts: [Transaction] = []
        var updates: [Transaction] = []
        var mutations: [ImportMutation] = []
        var duplicateCount = 0

        let startedAt = Date()
        let batchID = UUID()
        let fileHash = ImportBatch.fileHash(of: Data("\(batchID.uuidString)|\(importedTransactions.count)".utf8))

        var occurrencesByBaseFingerprint: [String: Int] = [:]
        for imported in importedTransactions {
            let bookingDate = imported.bookedAt ?? imported.authorizedAt
            let baseFingerprint = TransactionFingerprinter.fingerprint(
                source: source,
                accountID: accountID,
                bookingDate: bookingDate,
                amount: imported.amount,
                merchantOrDescription: imported.rawMerchantName ?? imported.rawDescription ?? "",
                balanceAfter: imported.balanceAfter
            )
            let occurrence = (occurrencesByBaseFingerprint[baseFingerprint] ?? 0) + 1
            occurrencesByBaseFingerprint[baseFingerprint] = occurrence
            let fingerprint = occurrence == 1 ? baseFingerprint : TransactionFingerprinter.fingerprint(
                source: source,
                accountID: accountID,
                bookingDate: bookingDate,
                amount: imported.amount,
                merchantOrDescription: imported.rawMerchantName ?? imported.rawDescription ?? "",
                balanceAfter: imported.balanceAfter,
                occurrence: occurrence
            )

            var draft = Self.makeTransaction(
                from: imported,
                source: source,
                accountID: accountID,
                fingerprint: fingerprint
            )
            normalizeAndCategorize(
                &draft,
                rawDescriptor: imported.rawMerchantName ?? imported.rawDescription ?? imported.merchantDisplayName,
                knownMerchants: &knownMerchants,
                merchantUpserts: &merchantUpserts,
                categoryRules: compiledCategoryRules,
                suggestedCategoryID: imported.suggestedCategoryID,
                counterpartyClass: imported.counterpartyClass,
                counterpartyLabel: imported.counterpartyLabel,
                assignableCategoryIDs: assignableCategoryIDs
            )

            if let exact = existingByFingerprint[fingerprint] {
                let isFirstReport = reportedExistingIDs.insert(exact.id).inserted
                let booksPending = exact.status == .pending && imported.status != .pending
                // Die Bank meldet eine vom Abruf stornierte Vormerkung wieder.
                let revivesCancelled = tracksPending && exact.status == .cancelled
                if isFirstReport, booksPending || revivesCancelled {
                    mutations.append(ImportMutation(
                        transactionID: exact.id,
                        kind: .updated,
                        previousSnapshot: TransactionSnapshot(transaction: exact)
                    ))
                    updates.append(Self.merged(target: exact, with: draft))
                    availableCandidates.removeAll { $0.id == exact.id }
                } else {
                    duplicateCount += 1
                }
                continue
            }

            if let externalID = imported.externalID {
                let key = Self.externalKey(
                    accountID: accountID,
                    source: source,
                    currency: imported.amount.currency,
                    externalID: externalID
                )
                if existingExternalIDs.contains(key) || !seenExternalKeys.insert(key).inserted {
                    let storedWithSameID = existingByExternalKey[key]
                    let isFirstReport = storedWithSameID.map { reportedExistingIDs.insert($0.id).inserted } ?? false
                    if let stored = storedWithSameID, isFirstReport, draft.status != .pending,
                       stored.status == .pending || (tracksPending && stored.status == .cancelled),
                       stored.amount.isNegative == draft.amount.isNegative {
                        // Dieselbe Bank-Kennung, jetzt gebucht: Die Vormerkung
                        // wird zur Buchung und übernimmt deren Betrag (Trinkgeld,
                        // Tankstelle, Fremdwährung), auch wenn er abweicht.
                        mutations.append(ImportMutation(
                            transactionID: stored.id,
                            kind: .updated,
                            previousSnapshot: TransactionSnapshot(transaction: stored)
                        ))
                        let booked = Self.booked(target: stored, with: draft)
                        updates.append(booked)
                        existingByExternalKey[key] = booked
                        availableCandidates.removeAll { $0.id == stored.id }
                    } else if let target = reconciler.findTarget(
                        for: draft,
                        among: availableCandidates,
                        includingCancelled: tracksPending
                    ) {
                        reportedExistingIDs.insert(target.id)
                        mutations.append(ImportMutation(
                            transactionID: target.id,
                            kind: .updated,
                            previousSnapshot: TransactionSnapshot(transaction: target)
                        ))
                        updates.append(Self.merged(target: target, with: draft))
                        availableCandidates.removeAll { $0.id == target.id }
                    } else if let existingTransaction = existingByExternalKey[key],
                              let refreshed = Self.refreshedCounterparty(target: existingTransaction, with: draft) {
                        mutations.append(ImportMutation(
                            transactionID: existingTransaction.id,
                            kind: .updated,
                            previousSnapshot: TransactionSnapshot(transaction: existingTransaction)
                        ))
                        updates.append(refreshed)
                        existingByExternalKey[key] = refreshed
                    } else {
                        duplicateCount += 1
                    }
                    continue
                }
            }

            if !seenFingerprints.insert(fingerprint).inserted {
                duplicateCount += 1
                continue
            }

            if let target = reconciler.findTarget(
                for: draft,
                among: availableCandidates,
                includingCancelled: tracksPending
            ) {
                reportedExistingIDs.insert(target.id)
                mutations.append(ImportMutation(
                    transactionID: target.id,
                    kind: .updated,
                    previousSnapshot: TransactionSnapshot(transaction: target)
                ))
                updates.append(Self.merged(target: target, with: draft))
                availableCandidates.removeAll { $0.id == target.id }
                continue
            }

            if let walletPending = walletMatcher.matchWalletPending(for: draft, among: crossSourceCandidates) {
                crossSourceCandidates.removeAll { $0.id == walletPending.id }
                mutations.append(ImportMutation(
                    transactionID: walletPending.id,
                    kind: .updated,
                    previousSnapshot: TransactionSnapshot(transaction: walletPending)
                ))
                updates.append(Self.adoptedByBank(target: walletPending, with: draft))
                continue
            }

            if let fileTransaction = crossSourceMatcher.match(draft, among: crossSourceCandidates) {
                crossSourceCandidates.removeAll { $0.id == fileTransaction.id }
                // Die Datei kennt die Zahlung schon als gebucht, die Bank erst
                // als vorgemerkt: Übernommen wird sie mit der Buchung der Bank.
                if draft.status == .pending, fileTransaction.status == .booked {
                    duplicateCount += 1
                    continue
                }
                mutations.append(ImportMutation(
                    transactionID: fileTransaction.id,
                    kind: .updated,
                    previousSnapshot: TransactionSnapshot(transaction: fileTransaction)
                ))
                updates.append(Self.adoptedByBank(target: fileTransaction, with: draft))
                continue
            }

            draft.importBatchID = batchID
            inserts.append(draft)
            mutations.append(ImportMutation(transactionID: draft.id, kind: .inserted, previousSnapshot: nil))
        }

        // Vormerkungen, die die Bank im abgerufenen Zeitraum nicht mehr
        // meldet: storniert statt gelöscht, damit nichts still verschwindet.
        var cancelledPendingCount = 0
        if let pendingCompleteSince {
            let now = Date()
            for stale in existing where stale.status == .pending
                && !reportedExistingIDs.contains(stale.id)
                && stale.displayDate >= pendingCompleteSince {
                mutations.append(ImportMutation(
                    transactionID: stale.id,
                    kind: .updated,
                    previousSnapshot: TransactionSnapshot(transaction: stale)
                ))
                var cancelled = stale
                cancelled.status = .cancelled
                cancelled.updatedAt = now
                updates.append(cancelled)
                cancelledPendingCount += 1
            }
        }

        let prepared = PreparedImport(
            targetAccountID: accountID,
            providerIdentifier: providerIdentifier,
            totalRows: importedTransactions.count,
            transactions: inserts,
            updates: updates,
            duplicateCount: duplicateCount,
            failedCount: 0,
            issues: [],
            mutations: mutations,
            newMerchants: merchantUpserts.values.sorted { $0.id.uuidString < $1.id.uuidString },
            batch: ImportBatch(
                id: batchID,
                providerIdentifier: providerIdentifier,
                sourceRaw: source.rawValue,
                fileName: nil,
                fileHashSHA256: fileHash,
                startedAt: startedAt,
                completedAt: Date(),
                totalRows: importedTransactions.count,
                importedCount: inserts.count,
                updatedCount: updates.count,
                duplicateCount: duplicateCount,
                failedCount: 0,
                mutations: mutations
            ),
            cancelledPendingCount: cancelledPendingCount
        )

        return try await commit(prepared)
    }

    /// Dedup/Import-Edge-Cases:
    /// - a) Gleiche Datei 2x → 2. Mal `duplicateCount == totalRows`, 0 Inserts,
    ///   `isExactFileReplay == true` (FileHash-Frühwarnung), trotzdem row-level
    ///   Dedup (kein Doppelzählen, kein stilles Verwerfen: Row Issues zählen).
    /// - b) Jan drin, dann Dez+Jan+Feb → nur Dez+Feb neu, Jan Duplicates
    ///   (row-level Fingerprint, kein FileHash-Block).
    /// - c) Gleiche Zeilen, anderer Account → KEIN Duplikat (accountID im
    ///   Fingerprint, #20); UI-Text via `ImportDedupNotices.differentAccountHint`.
    /// - d) pending (authorizedAt X) → booked (bookedAt X+2, gleicher
    ///   Betrag/Händler) → `updatedCount == 1` via `PendingBookedReconciler`
    ///   (±0.01, ±7 Tage, Merchant-Ähnlichkeit), kein Insert (Reconciliation,
    ///   nicht bloß Deduplication, #21).
    /// - e) booked-Datum >7 Tage verschoben → KEIN Reconcile (Reconciler-Limit),
    ///   neuer Insert; Limit ist per Test fixiert.
    /// - Cross-Source (dieselbe Buchung schon aus anderer Quelle auf dem Konto,
    ///   z. B. PDF-Auszug vs. CSV-Export): wird übersprungen und als
    ///   `crossSourceDuplicates` gezählt und angezeigt (#18: nicht still).
    ///   Mit `importCrossSourceDuplicates` importiert, dann als Prüfhinweis.
    func prepare(
        _ file: ImportFile,
        into accountID: UUID,
        preferredProviderIdentifier: String? = nil,
        importCrossSourceDuplicates: Bool = false
    ) async throws -> PreparedImport {
        try await prepare(StatementSource(file), into: accountID, preferredProviderIdentifier: preferredProviderIdentifier,
                          importCrossSourceDuplicates: importCrossSourceDuplicates)
    }

    func prepare(
        _ input: StatementSource,
        into accountID: UUID,
        preferredProviderIdentifier: String? = nil,
        importCrossSourceDuplicates: Bool = false,
        progress: StatementSource.Progress = { _ in }
    ) async throws -> PreparedImport {
        let file = input.original
        let normalizedFile = input.normalized
        guard let provider = try await detectProvider(for: input, preferred: preferredProviderIdentifier) else {
            throw ImportError.unsupportedFormat(reason: String(localized: "Kein passender Import-Provider gefunden."))
        }
        try Task.checkCancellation()
        let parseResult: ProviderParseResult
        if let generic = provider as? GenericCSVProvider, let table = input.table {
            parseResult = try generic.parse(table, verifiedSigns: input.inferredDirection)
        } else {
            parseResult = try await provider.parse(normalizedFile)
        }
        try Task.checkCancellation()
        let importedTransactions = parseResult.transactions
        let source = provider.transactionSource
        let startedAt = Date()
        let fileHash = input.fileHash
        let importBatchID = UUID()

        let history = try await importBatchRepository?.batches() ?? []
        let matchingBatches = history.filter { $0.fileHashSHA256 == fileHash }
        let isExactFileReplay = !matchingBatches.isEmpty

        let existing = try await transactionRepository.transactions(accountID: accountID, source: source)
        let existingByFingerprint = Dictionary(
            existing.compactMap { txn -> (String, Transaction)? in
                txn.sourceFingerprint.map { ($0, txn) }
            },
            uniquingKeysWith: { first, _ in first }
        )
        var existingByExternalKey: [ExternalTransactionKey: Transaction] = [:]
        for txn in existing {
            guard let externalID = txn.externalID else { continue }
            let key = Self.externalKey(
                accountID: txn.accountID,
                source: txn.source,
                currency: txn.amount.currency,
                externalID: externalID
            )
            if existingByExternalKey[key] == nil { existingByExternalKey[key] = txn }
        }
        var reportedExistingIDs = Set<UUID>()
        let pendingCandidates = existing.filter {
            $0.status == .pending && $0.accountID == accountID && $0.source == source
        }

        var knownMerchants = MerchantKeyIndex(try await merchantRepository?.merchants() ?? [])
        var merchantUpserts: [Merchant.ID: Merchant] = [:]

        let rules: [CategoryRule]
        if let ruleRepository {
            rules = try await ruleRepository.rules()
        } else {
            rules = []
        }
        let assignableCategoryIDs = try await loadAssignableCategoryIDs()
        let compiledCategoryRules = CategoryRuleEngine().compile(
            rules,
            assignableCategoryIDs: assignableCategoryIDs
        )

        var seenFingerprintsInBatch = Set<String>()
        var seenExternalKeysInBatch = Set<ExternalTransactionKey>()
        var batch: [Transaction] = []
        var updates: [Transaction] = []
        var mutations: [ImportMutation] = []
        var crossSourceHints: [ImportRowIssue] = []
        var crossSourceDuplicates: [ImportRowIssue] = []
        var duplicateCount = parseResult.repeatedRowCount
        let reconciler = PendingBookedReconciler()
        var availablePendingCandidates = pendingCandidates

        // Dieselbe Buchung aus einer anderen Quelle oder einem anderen
        // Dateiformat (Bankabruf, PDF-Auszug vs. CSV-Export) auf demselben
        // Konto: wird übersprungen und gezählt. Auf Wunsch importiert die
        // Vorschau sie trotzdem, dann als Prüfhinweis. Jede vorhandene
        // Buchung deckt höchstens eine neue Zeile ab. Gleiches Format aus
        // gleicher Quelle (zwei CSV-Exporte) gleicht nur der exakte
        // Fingerprint ab: Zwei gleiche Einkäufe an Nachbartagen sind dort
        // zwei Buchungen.
        var accountQuery = TransactionQuery()
        accountQuery.accountIDs = [accountID]
        let accountWideExisting = try await transactionRepository.transactions(matching: accountQuery)
        let replay = VerifiedFileReplay.verify(
            matchingBatches: matchingBatches, existing: accountWideExisting, accountID: accountID,
            source: source, parsed: parseResult
        )
        let crossSourceMatcher = CrossSourceDuplicateMatcher()
        let walletMatcher = WalletPaymentMatcher()
        let currentFormat = ImportFileFormat(file)
        var formatByBatch: [UUID: ImportFileFormat] = [:]
        for batch in history {
            if let format = batch.fileName.flatMap(ImportFileFormat.init(fileName:)) {
                formatByBatch[batch.id] = format
            }
        }
        var crossSourceCandidates = accountWideExisting.filter { candidate in
            if candidate.source != source { return true }
            guard let batchID = candidate.importBatchID, let format = formatByBatch[batchID] else { return false }
            return format != currentFormat
        }
        let cardMatcher = CardStatementMatcher(candidates: crossSourceCandidates)

        var occurrencesByBaseFingerprint: [String: Int] = [:]
        for (rowOffset, imported) in importedTransactions.enumerated() {
            if rowOffset.isMultiple(of: 256) {
                try Task.checkCancellation()
                progress(.matching(completed: rowOffset, total: importedTransactions.count))
            }
            if replay?.duplicates.contains(rowOffset) == true {
                duplicateCount += 1
                continue
            }
            // Eine Kundenreferenz (etwa eine Vertragsnummer) identifiziert
            // keine Buchung, auch wenn sie in diesem Auszug nur einmal vorkommt.
            // Für die Detailansicht die Referenz dennoch unverändert erhalten.
            let transactionID = parseResult.hasStableTransactionIDs ? imported.externalID : nil
            let bookingDate = imported.bookedAt ?? imported.authorizedAt
            let baseFingerprint = TransactionFingerprinter.fingerprint(
                source: source,
                accountID: accountID,
                bookingDate: bookingDate,
                amount: imported.amount,
                merchantOrDescription: imported.rawMerchantName ?? imported.rawDescription ?? "",
                balanceAfter: imported.balanceAfter
            )
            let externalKey = transactionID.map {
                Self.externalKey(accountID: accountID, source: source, currency: imported.amount.currency, externalID: $0)
            }
            // Dieselbe Kennung auf einer anderen Karte ist keine Bestätigung
            // derselben Zahlung und wird nicht still zusammengeführt.
            let identified = externalKey.flatMap { existingByExternalKey[$0] }.flatMap { prior -> Transaction? in
                if let card = imported.cardEnding, let stored = CardStatementMatcher.ending(prior), card != stored { return nil }
                return prior
            }
            // Zwei gleich teure Käufe am selben Tag können in getrennten
            // Dateien stehen. Unterschiedliche Kennungen belegen zwei Käufe.
            var occurrence = occurrencesByBaseFingerprint[baseFingerprint] ?? 0
            var fingerprint: String
            repeat {
                occurrence += 1
                fingerprint = occurrence == 1 ? baseFingerprint : TransactionFingerprinter.fingerprint(
                    source: source, accountID: accountID, bookingDate: bookingDate, amount: imported.amount,
                    merchantOrDescription: imported.rawMerchantName ?? imported.rawDescription ?? "",
                    balanceAfter: imported.balanceAfter, occurrence: occurrence
                )
                guard let other = existingByFingerprint[fingerprint] else { break }
                if let id = transactionID, let otherID = other.externalID, otherID != id { continue }
                if let card = imported.cardEnding, let prior = CardStatementMatcher.ending(other), card != prior { continue }
                break
            } while true
            occurrencesByBaseFingerprint[baseFingerprint] = occurrence

            if var corrected = replay?.dateCorrections[rowOffset] {
                if let collision = existingByFingerprint[fingerprint], collision.id != corrected.id {
                    throw ImportError.unsupportedFormat(reason: String(localized: "Das korrigierte Buchungsdatum passt zu einer weiteren Transaktion. Bitte prüfe den Auszug."))
                }
                mutations.append(ImportMutation(transactionID: corrected.id, kind: .updated,
                                                previousSnapshot: TransactionSnapshot(transaction: corrected)))
                corrected.bookedAt = imported.bookedAt
                corrected.valueDate = imported.valueDate
                corrected.sourceFingerprint = fingerprint
                corrected.updatedAt = Date()
                updates.append(corrected)
                continue
            }

            var draft = Self.makeTransaction(
                from: imported,
                source: source,
                accountID: accountID,
                fingerprint: fingerprint
            )
            // Die Endziffern bleiben je Zahlung auch für den umgekehrten
            // Importweg (CSV vor PDF) erhalten, ohne den Händlernamen oder
            // den Fingerprint früherer Exporte zu ändern.
            if let suffix = imported.cardEnding, CardStatementMatcher.ending(draft) == nil {
                draft.rawDescription = [draft.rawDescription, "Card ending " + suffix].compactMap { $0 }.joined(separator: " ")
            }

            normalizeAndCategorize(
                &draft,
                rawDescriptor: imported.rawMerchantName ?? imported.rawDescription ?? imported.merchantDisplayName,
                knownMerchants: &knownMerchants,
                merchantUpserts: &merchantUpserts,
                categoryRules: compiledCategoryRules,
                suggestedCategoryID: imported.suggestedCategoryID,
                counterpartyClass: imported.counterpartyClass,
                counterpartyLabel: imported.counterpartyLabel,
                assignableCategoryIDs: assignableCategoryIDs
            )

            let sameCardReference: Transaction? = {
                guard currentFormat == .pdf, let reference = draft.externalID, UUID(uuidString: reference) != nil,
                      let prior = existingByExternalKey[Self.externalKey(accountID: accountID, source: source,
                          currency: draft.amount.currency, externalID: reference)],
                      !reportedExistingIDs.contains(prior.id),
                      CardStatementMatcher.sameCardReference(draft, prior) else { return nil }
                return prior
            }()
            if let stored = identified ?? existingByFingerprint[fingerprint] ?? sameCardReference {
                let isFirstReport = reportedExistingIDs.insert(stored.id).inserted
                let settles = stored.status == .pending && draft.status != .pending
                let reverses = stored.status == .booked && draft.status == .reversed
                if identified != nil, stored.amount.isNegative != draft.amount.isNegative
                    || (stored.status == .booked && draft.status == .booked && stored.amount != draft.amount) {
                    throw ImportError.unsupportedFormat(reason: String(localized: "Die Transaktions-ID einer gespeicherten Zahlung steht für einen widersprüchlichen Betrag. Prüfe die ID-Spalte und das Zielkonto."))
                }
                if isFirstReport, settles || reverses {
                    mutations.append(ImportMutation(
                        transactionID: stored.id,
                        kind: .updated,
                        previousSnapshot: TransactionSnapshot(transaction: stored)
                    ))
                    updates.append(Self.booked(target: stored, with: draft))
                    availablePendingCandidates.removeAll { $0.id == stored.id }
                } else {
                    duplicateCount += 1
                }
                crossSourceCandidates.removeAll { $0.id == stored.id }
                continue
            }

            if !seenFingerprintsInBatch.insert(fingerprint).inserted {
                duplicateCount += 1
                continue
            }
            if let externalKey, !seenExternalKeysInBatch.insert(externalKey).inserted {
                duplicateCount += 1
                continue
            }

            if let target = reconciler.findTarget(for: draft, among: availablePendingCandidates,
                                                  requireCompatibleIDs: parseResult.hasStableTransactionIDs) {
                reportedExistingIDs.insert(target.id)
                mutations.append(ImportMutation(
                    transactionID: target.id,
                    kind: .updated,
                    previousSnapshot: TransactionSnapshot(transaction: target)
                ))
                updates.append(Self.merged(target: target, with: draft))
                availablePendingCandidates.removeAll { $0.id == target.id }
                crossSourceCandidates.removeAll { $0.id == target.id }
                continue
            }

            if let walletPending = walletMatcher.matchWalletPending(for: draft, among: crossSourceCandidates) {
                crossSourceCandidates.removeAll { $0.id == walletPending.id }
                mutations.append(ImportMutation(
                    transactionID: walletPending.id,
                    kind: .updated,
                    previousSnapshot: TransactionSnapshot(transaction: walletPending)
                ))
                updates.append(Self.adoptedByBank(target: walletPending, with: draft))
                continue
            }

            if let existing = crossSourceMatcher.match(draft, among: crossSourceCandidates, compatible: {
                CardStatementMatcher.compatiblePayment(draft, $0)
            })
                ?? cardMatcher.matchOriginal(draft, excluding: reportedExistingIDs) {
                crossSourceCandidates.removeAll { $0.id == existing.id }
                availablePendingCandidates.removeAll { $0.id == existing.id }
                reportedExistingIDs.insert(existing.id)
                // Vorgemerkt vorhanden, jetzt gebucht: Reconciliation statt
                // Überspringen, sonst bliebe die Buchung ausstehend (#21).
                if existing.status == .pending && draft.status != .pending {
                    mutations.append(ImportMutation(
                        transactionID: existing.id,
                        kind: .updated,
                        previousSnapshot: TransactionSnapshot(transaction: existing)
                    ))
                    var booked = Self.merged(target: existing, with: draft)
                    if existing.source == .openBanking {
                        // Ab jetzt eine Buchung aus der Datei: Der nächste
                        // Bankabruf übernimmt sie, statt sie doppelt anzulegen.
                        booked.source = draft.source
                        booked.externalID = draft.externalID
                    }
                    updates.append(booked)
                    continue
                }
                let issue = Self.crossSourceIssue(rowIndex: rowOffset + 1, existing: existing)
                if importCrossSourceDuplicates {
                    crossSourceHints.append(issue)
                } else {
                    crossSourceDuplicates.append(issue)
                    continue
                }
            }

            draft.importBatchID = importBatchID
            batch.append(draft)
            mutations.append(ImportMutation(transactionID: draft.id, kind: .inserted, previousSnapshot: nil))
        }

        // Ein PDF-Auszug nennt den Stand oft nur im Kopf („Kontostand am …");
        // sonst die Saldo-Spalte der letzten Buchung.
        let targetAccount = try await accountRepository?.account(id: accountID)
        // Passt die Datei nicht zur Kontowährung, sagt die Vorschau es
        // (z. B. ein Dollar-Export auf ein Euro-Konto).
        var foreignFileCurrency: CurrencyCode?
        if let targetAccount, !batch.isEmpty {
            let counts = Dictionary(grouping: batch, by: \.amount.currency).mapValues(\.count)
            if let (currency, count) = counts.max(by: { $0.value < $1.value }),
               currency != targetAccount.currency, count * 5 >= batch.count * 4 {
                foreignFileCurrency = currency
            }
        }
        var emptinessQuery = TransactionQuery()
        emptinessQuery.accountIDs = [accountID]
        var targetAccountIsEmpty = false
        if foreignFileCurrency != nil {
            // Eine Zeile genügt für „leer oder nicht".
            targetAccountIsEmpty = try await transactionRepository.transactionPage(
                matching: emptinessQuery, sort: .dateDescending, offset: 0, limit: 1
            ).transactions.isEmpty
        }
        let accountCurrency = targetAccount?.currency ?? (provider as? GenericCSVProvider)?.fallbackCurrency ?? .eur
        let candidateBalance = targetAccount.flatMap { account in
            StatementBalanceExtractor.closingBalance(in: input.lines, currency: account.currency)
                ?? ImportedBalanceExtractor.latestBalance(in: importedTransactions, currency: account.currency)
        }
        let reconciliation = StatementReconciliation.check(importedTransactions, lines: input.lines,
                                                            defaultCurrency: accountCurrency, closing: candidateBalance)
        // Ein unvollständiger Auszug kann trotzdem einzeln geprüfte Umsätze
        // liefern. Sein letzter laufender Saldo ist kein verlässlicher Endstand.
        let untrusted = !parseResult.issues.isEmpty
            || input.pages.contains { $0.paginationMismatch || $0.status == .unreadable }
            || reconciliation.contains { $0.needsReview && $0.currency == candidateBalance?.amount.currency }
            || !parseResult.issues.isEmpty
        let reportedBalance = untrusted ? nil : candidateBalance
        let issues = parseResult.issues.map { issue -> ImportRowIssue in
            guard let page = input.pages.first(where: { page in
                issue.rowIndex >= page.firstRow && issue.rowIndex < page.firstRow + page.rowCount
            }) else { return issue }
            return ImportRowIssue(rowIndex: issue.rowIndex, reason: String(localized: "Seite \(page.id) · \(issue.reason)"))
        }
        try Task.checkCancellation()

        return PreparedImport(
            targetAccountID: accountID,
            providerIdentifier: provider.identifier,
            totalRows: parseResult.totalRows,
            transactions: batch,
            updates: updates,
            duplicateCount: duplicateCount,
            failedCount: parseResult.issues.count,
            issues: issues,
            mutations: mutations,
            newMerchants: merchantUpserts.values.sorted { $0.id.uuidString < $1.id.uuidString },
            batch: ImportBatch(
                id: importBatchID,
                providerIdentifier: provider.identifier,
                sourceRaw: source.rawValue,
                fileName: normalizedFile.fileName,
                fileHashSHA256: fileHash,
                startedAt: startedAt,
                completedAt: startedAt,
                totalRows: parseResult.totalRows,
                importedCount: batch.count,
                updatedCount: updates.count,
                duplicateCount: duplicateCount + crossSourceDuplicates.count,
                failedCount: parseResult.issues.count,
                mutations: mutations,
                // Gründe bleiben nach dem Commit nachvollziehbar (§18),
                // gekappt auf `ImportBatch.maxStoredRowIssues`.
                rowIssues: issues.prefix(ImportBatch.maxStoredRowIssues).map {
                    ImportBatchRowIssue(rowIndex: $0.rowIndex, reason: $0.reason)
                }
            ),
            isExactFileReplay: isExactFileReplay,
            crossSourceHints: crossSourceHints,
            crossSourceDuplicates: crossSourceDuplicates,
            unknownTypes: parseResult.unknownTypes,
            assumedDecimalSeparator: parseResult.assumedDecimalSeparator,
            ambiguousAmountExample: parseResult.ambiguousAmountExample,
            ambiguousDateExample: parseResult.ambiguousDateExample,
            usedSavedFormat: parseResult.usedSavedFormat,
            pages: input.pages,
            inferredDirection: input.inferredDirection,
            reviewTextLayout: input.reviewTextLayout,
            reconciliation: reconciliation,
            mapping: (provider as? GenericCSVProvider)?.forcedMapping ?? input.table?.mapping,
            reportedBalance: reportedBalance,
            withheldBalance: candidateBalance != nil && untrusted,
            reportedBalanceIsNew: reportedBalance.map { balance in
                targetAccount?.reportedBalance.map { balance.asOf > $0.asOf } ?? true
            } ?? false,
            resolvedPendingCount: parseResult.resolvedPendingCount,
            foreignFileCurrency: foreignFileCurrency,
            targetAccountIsEmpty: targetAccountIsEmpty
        )
    }

    /// Meldet die Bank zu einer bekannten Buchung eine andere Gegenseite
    /// (z. B. nach der Korrektur „Absender statt Empfänger bei Gutschriften"),
    /// werden die Provider-Fakten aktualisiert. Eine vergebene Kategorie und
    /// damit der Typ bleiben unangetastet (User-Entscheidungen gehen vor, #22).
    static func refreshedCounterparty(target: Transaction, with draft: Transaction) -> Transaction? {
        guard let newName = draft.rawMerchantName, newName != target.rawMerchantName,
              // Nur dieselbe Buchung: Eine wiederverwendete Referenz darf
              // keiner anderen Buchung einen fremden Namen geben.
              draft.amount == target.amount,
              Calendar(identifier: .gregorian).isDate(draft.displayDate, inSameDayAs: target.displayDate)
        else { return nil }
        var updated = target
        updated.rawMerchantName = newName
        updated.merchantID = draft.merchantID
        updated.merchantDisplayName = draft.merchantDisplayName
        updated.sourceFingerprint = draft.sourceFingerprint
        if updated.categoryID == nil {
            updated.categoryID = draft.categoryID
            updated.kind = draft.kind
        }
        updated.updatedAt = Date()
        return updated
    }

    /// Eine aus einer Datei oder einem Wallet-Kurzbefehl stammende Buchung wird
    /// von Bankabruf oder Kontoauszug übernommen: Quelle, externe Kennung und
    /// führende Buchungsdaten kommen dazu, ID und Nutzerdaten bleiben.
    private static func adoptedByBank(target: Transaction, with draft: Transaction) -> Transaction {
        var adopted = merged(target: target, with: draft)
        adopted.source = draft.source
        adopted.externalID = draft.externalID
        if target.isWalletShortcutPending {
            adopted.amount = draft.amount
            adopted.originalAmount = draft.originalAmount ?? adopted.originalAmount
            adopted.originalCurrency = draft.originalCurrency ?? adopted.originalCurrency
            // Echten Tap-Zeitpunkt erhalten, damit Folgekauf am selben/nächsten Tag
            // nicht fälschlich an dieser Buchung hängen bleibt.
            adopted.authorizedAt = target.authorizedAt ?? draft.authorizedAt
        }
        if draft.rawMerchantName != nil { adopted.rawMerchantName = draft.rawMerchantName }
        if draft.valueDate != nil { adopted.valueDate = draft.valueDate }
        if draft.paymentMethod != nil { adopted.paymentMethod = draft.paymentMethod }
        return adopted
    }

    /// Vormerkung → Buchung über dieselbe Bank-Kennung: wie `merged`, dazu
    /// der gebuchte Betrag. Die Bank bucht nicht immer den vorgemerkten.
    private static func booked(target: Transaction, with draft: Transaction) -> Transaction {
        var updated = merged(target: target, with: draft)
        updated.amount = draft.amount
        updated.originalAmount = draft.originalAmount ?? updated.originalAmount
        updated.originalCurrency = draft.originalCurrency ?? updated.originalCurrency
        if draft.rawMerchantName != nil { updated.rawMerchantName = draft.rawMerchantName }
        return updated
    }

    private static func merged(target: Transaction, with draft: Transaction) -> Transaction {
        var updated = target
        // Nur gültige Statuswechsel (z. B. gebucht → vorgemerkt gibt es nicht).
        if target.status.canTransition(to: draft.status) {
            updated.status = draft.status
        }
        if let bookedAt = draft.bookedAt { updated.bookedAt = bookedAt }
        if let authorizedAt = draft.authorizedAt { updated.authorizedAt = authorizedAt }
        if let valueDate = draft.valueDate { updated.valueDate = valueDate }
        if draft.kind != .unknown && target.kind == .unknown { updated.kind = draft.kind }
        else if target.kind == .unknown { updated.kind = draft.kind }
        updated.sourceFingerprint = draft.sourceFingerprint
        if let merchantID = draft.merchantID { updated.merchantID = merchantID }
        if draft.rawDescription != nil { updated.rawDescription = draft.rawDescription }
        if draft.merchantDisplayName != nil { updated.merchantDisplayName = draft.merchantDisplayName }
        if updated.categoryID == nil { updated.categoryID = draft.categoryID }
        if draft.cashbackAmount != nil { updated.cashbackAmount = draft.cashbackAmount }
        if draft.cashbackCurrency != nil { updated.cashbackCurrency = draft.cashbackCurrency }
        updated.updatedAt = Date()
        return updated
    }

    private func loadAssignableCategoryIDs() async throws -> Set<Category.ID>? {
        guard let categoryRepository else { return nil }
        let categories = try await categoryRepository.categories()
        return Set(CategoryHierarchy().assignableCategories(in: categories).map(\.id))
    }

    private func normalizeAndCategorize(
        _ draft: inout Transaction,
        rawDescriptor: String?,
        knownMerchants: inout MerchantKeyIndex,
        merchantUpserts: inout [Merchant.ID: Merchant],
        categoryRules: CategoryRuleEngine.CompiledRules,
        suggestedCategoryID: Category.ID?,
        counterpartyClass: CounterpartyClass? = nil,
        counterpartyLabel: String? = nil,
        assignableCategoryIDs: Set<Category.ID>?
    ) {
        // Typ-Normalisierung: Provider liefern meist .unknown, der Typ wird
        // deterministisch aus dem Betragssignal abgeleitet, statt „Unbekannt"
        // zu persistieren (Produkt-Entscheid 30.08.2026).
        draft.kind = TransactionKindInference.inferredKind(
            for: draft.amount,
            current: draft.kind,
            rawDescription: draft.rawDescription,
            merchantName: rawDescriptor
        )

        // PayPal & Co.: Händler ist, wer hinter der Zahlung steht.
        let underlyingMerchant = PaymentIntermediaryResolver.underlyingMerchant(
            rawMerchantName: draft.rawMerchantName,
            rawDescription: draft.rawDescription
        ) ?? counterpartyLabel
        if merchantRepository != nil {
            let resolution = MerchantNormalizer().resolve(
                rawDescriptor: underlyingMerchant ?? rawDescriptor,
                index: &knownMerchants
            )
            draft.merchantDisplayName = resolution.displayName
            draft.merchantID = resolution.merchantID

            if let merchant = resolution.merchantToUpsert {
                merchantUpserts[merchant.id] = merchant
                knownMerchants.upsert(merchant)
            }
        } else if let underlyingMerchant {
            draft.merchantDisplayName = underlyingMerchant
        }

        categoryRules.apply(to: &draft, beforeKeywords: counterpartyClass?.categoryID)

        // Regeln (eigene vor Standard) haben Vorrang. Erst wenn keine greift,
        // gilt der Branchen-Vorschlag des Providers, und nur für Kategorien,
        // die es noch gibt und die zuweisbar sind.
        if draft.categoryID == nil,
           let suggestedCategoryID,
           assignableCategoryIDs?.contains(suggestedCategoryID) ?? true {
            draft.categoryID = suggestedCategoryID
        }

    }

    /// Übernimmt aus einer Datei nur den Kontostand, ohne Buchungen und ohne
    /// Eintrag im Importverlauf (z. B. ein Auszug nur für den Stand, wenn
    /// die Buchungen schon aus einem anderen Export stammen).
    func commitBalanceOnly(_ prepared: PreparedImport) async throws {
        try prepared.validateForCommit()
        guard prepared.reportedBalanceIsNew, let balance = prepared.reportedBalance, let accountRepository else { return }
        try await accountRepository.saveReportedBalance(balance, accountID: prepared.targetAccountID)
    }

    func commit(_ prepared: PreparedImport) async throws -> ImportResult {
        try prepared.validateForCommit()
        // Nur der Stand ist neu: kein leerer Eintrag im Importverlauf.
        if prepared.transactions.isEmpty, prepared.updates.isEmpty {
            try await commitBalanceOnly(prepared)
            var result = prepared.importResultPreview
            result.savedBalance = prepared.reportedBalanceIsNew ? prepared.reportedBalance : nil
            return result
        }
        if !prepared.newMerchants.isEmpty, let merchantRepository {
            try await merchantRepository.upsert(prepared.newMerchants)
        }

        if var batch = prepared.batch, let importBatchRepository {
            batch.importedCount = prepared.transactions.count
            batch.updatedCount = prepared.updates.count
            batch.completedAt = Date()
            batch.mutations = prepared.mutations

            try await importBatchRepository.commitImport(
                batch: batch,
                inserts: prepared.transactions,
                updates: prepared.updates
            )
        } else {
            try await transactionRepository.upsert(prepared.transactions + prepared.updates)
        }
        // Ist mit dieser Datei die Gegenseite einer Umbuchung angekommen,
        // werden beide Seiten verknüpft und zählen nicht mehr doppelt. Ein
        // neues Paar enthält immer eine Zeile dieser Datei: deren Zeitraum
        // reicht als Suchfenster.
        try await LinkOwnTransfers(transactionRepository: transactionRepository)
            .run(around: (prepared.transactions + prepared.updates).map(\.displayDate))
        var savedBalance: ReportedBalance?
        var reportedBalanceSaveFailed = false
        var warnings: [String] = []
        if let balance = prepared.reportedBalance, let accountRepository {
            // Nicht fatal: Die Buchungen sind schon gespeichert. Ein älterer
            // Auszug ersetzt keinen neueren Stand. Ein Fehler wird aber
            // gemeldet statt verschluckt (§18).
            do {
                try await accountRepository.saveReportedBalance(balance, accountID: prepared.targetAccountID)
                if prepared.reportedBalanceIsNew {
                    savedBalance = balance
                }
            } catch {
                reportedBalanceSaveFailed = true
                warnings.append(ImportResult.reportedBalanceSaveFailedWarning)
            }
        }

        let committedDates = (prepared.transactions + prepared.updates).map(\.displayDate)
        return ImportResult(
            providerIdentifier: prepared.providerIdentifier,
            totalRows: prepared.totalRows,
            importedCount: prepared.transactions.count,
            updatedCount: prepared.updates.count,
            duplicateCount: prepared.duplicateCount,
            failedCount: prepared.failedCount,
            isExactFileReplay: prepared.isExactFileReplay,
            crossSourceHintCount: prepared.crossSourceHints.count,
            crossSourceDuplicateCount: prepared.crossSourceDuplicates.count,
            savedBalance: savedBalance,
            cancelledPendingCount: prepared.cancelledPendingCount,
            resolvedPendingCount: prepared.resolvedPendingCount,
            earliestTransactionDate: committedDates.min(),
            latestTransactionDate: committedDates.max(),
            reportedBalanceSaveFailed: reportedBalanceSaveFailed,
            warnings: warnings
        )
    }

    /// Baut den source-agnostischen Index für Cross-Source-Hinweise:
    /// gleicher Account/Tag/Betrag/Währung/Text, aber andere Quelle.
    /// Gleiche Quelle wird ausgeschlossen (das ist exakter Dedup, kein Hinweis).
    private static func crossSourceIssue(rowIndex: Int, existing: Transaction) -> ImportRowIssue {
        ImportRowIssue(
            rowIndex: rowIndex,
            reason: String(localized: "Bereits vorhanden aus \(existing.source.displayName): \(existing.displayDate.formatted(date: .abbreviated, time: .omitted)), \(existing.effectiveMerchantName)")
        )
    }

    private static func makeTransaction(
        from imported: ImportedTransaction,
        source: TransactionSource,
        accountID: UUID,
        fingerprint: String
    ) -> Transaction {
        let now = Date()
        return Transaction(
            accountID: accountID,
            source: source,
            externalID: imported.externalID,
            sourceFingerprint: fingerprint,
            status: imported.status,
            kind: imported.kind,
            amount: imported.amount,
            bookedAt: imported.bookedAt,
            authorizedAt: imported.authorizedAt,
            valueDate: imported.valueDate,
            rawDescription: imported.rawDescription,
            rawMerchantName: imported.rawMerchantName,
            merchantDisplayName: imported.merchantDisplayName,
            categoryID: nil,
            paymentMethod: imported.paymentMethod,
            originalCurrency: imported.originalCurrency,
            originalAmount: imported.originalAmount,
            cryptoAsset: imported.cryptoAsset,
            cryptoAmount: imported.cryptoAmount,
            cashbackAmount: imported.cashbackAmount,
            cashbackCurrency: imported.cashbackCurrency,
            createdAt: now,
            updatedAt: now
        )
    }

    private static func externalKey(
        accountID: UUID,
        source: TransactionSource,
        currency: CurrencyCode,
        externalID: String
    ) -> ExternalTransactionKey {
        ExternalTransactionKey(
            accountID: accountID,
            source: source,
            currency: currency,
            externalID: externalID
        )
    }

    func detectProvider(
        for file: ImportFile,
        preferred preferredIdentifier: String? = nil
    ) async throws -> (any ImportProvider)? {
        try await detectProvider(for: StatementSource(file), preferred: preferredIdentifier)
    }

    func detectProvider(
        for input: StatementSource,
        preferred preferredIdentifier: String? = nil
    ) async throws -> (any ImportProvider)? {
        func matches(_ provider: any ImportProvider) async throws -> Bool {
            if let generic = provider as? GenericCSVProvider {
                return generic.forcedMapping != nil || input.table?.mapping != nil
            }
            return try await provider.canHandle(input.normalized)
        }
        if let preferredIdentifier, let preferred = providers.first(where: { $0.identifier == preferredIdentifier }) {
            if try await matches(preferred) { return preferred }
            throw ImportError.unsupportedFormat(
                reason: String(localized: "Die Datei entspricht nicht dem Format von \(preferred.displayName).")
            )
        }
        for provider in providers {
            if try await matches(provider) { return provider }
        }
        return nil
    }

    static func withNormalizedSpreadsheet(_ file: ImportFile) throws -> ImportFile {
        try StatementSource(file).normalized
    }

    func headers(of file: ImportFile) -> [String]? {
        guard let normalizedFile = try? Self.withNormalizedSpreadsheet(file),
              let document = try? CSVReader.parse(normalizedFile.data),
              !document.headers.isEmpty else {
            return nil
        }
        return document.headers
    }
}
