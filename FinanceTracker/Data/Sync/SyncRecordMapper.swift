import CryptoKit
import Foundation

/// Lokaler Schnappschuss eines einzelnen Datensatzes vor der Verschlüsselung.
struct SyncLocalRecord: Sendable {
    let id: SyncRecordID
    let modifiedAt: Date
    let canonicalJSON: Data
    let contentHash: String
    let attachmentRelativePath: String?
}

/// Ein entfernter Datensatz ließ sich lokal nicht einspielen.
enum SyncApplyError: LocalizedError, Equatable, Sendable {
    case deletionUnsupported(kind: String)
    case applyUnsupported(kind: String)

    var errorDescription: String? {
        switch self {
        case .deletionUnsupported:
            String(localized: "Eine Löschung aus iCloud konnte auf diesem Gerät nicht übernommen werden.")
        case .applyUnsupported:
            String(localized: "Eine Änderung aus iCloud konnte auf diesem Gerät nicht übernommen werden.")
        }
    }
}

/// Inhalt des Planbetrag-Datensatzes; ohne `amount` wurde er entfernt.
private struct PlannedSpendingPayload: Codable {
    let amount: Money?
}

/// Bildet alle 18 Domänen-Repositories und den Planbetrag auf deterministische, verschlüsselbare
/// Sync-Datensätze ab und wendet entschlüsselte Remote-Änderungen in
/// Abhängigkeitsreihenfolge an.
struct SyncRecordMapper: Sendable {
    typealias Dependencies = any HasAccountRepository & HasBudgetRepository & HasCategoryRepository & HasConnectionRepository & HasImportBatchRepository & HasMerchantRepository & HasRecurringCommitmentRepository & HasRuleRepository & HasSharedExpenseShareRepository & HasTagRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionCollectionOverrideRepository & HasTransactionCollectionRepository & HasTransactionRepository & HasTransactionSplitRepository & HasPreferences

    private let dependencies: Dependencies
    private let attachmentsDirectoryURL: URL?

    init(dependencies: Dependencies, attachmentsDirectoryURL: URL? = nil) {
        self.dependencies = dependencies
        self.attachmentsDirectoryURL = attachmentsDirectoryURL
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func resolvedAttachmentService() throws -> AttachmentService {
        let base = try attachmentsDirectoryURL ?? AttachmentService.defaultBaseDirectory()
        return AttachmentService(attachmentsBaseDirectory: base)
    }

    // MARK: - Snapshot (Local -> Records)

    func captureLocalSnapshot(fallbackTimestamps: [String: Date], syncedHashes: [String: String] = [:], now: Date = Date()) async throws -> [SyncRecordID: SyncLocalRecord] {
        async let accountsTask = dependencies.accountRepository.accounts()
        async let categoriesTask = dependencies.categoryRepository.categories()
        async let merchantsTask = dependencies.merchantRepository.merchants()
        async let tagsTask = dependencies.tagRepository.tags()
        async let connectionsTask = dependencies.connectionRepository.connections()
        async let batchesTask = dependencies.importBatchRepository.batches()
        async let annotationsTask = dependencies.transactionAnnotationRepository.annotations()
        async let collectionsTask = dependencies.transactionCollectionRepository.collections()
        async let overridesTask = dependencies.transactionCollectionOverrideRepository.allOverrides()
        async let rulesTask = dependencies.ruleRepository.rules()
        async let budgetsTask = dependencies.budgetRepository.budgets()
        async let historyTask = dependencies.budgetRepository.amountHistory(budgetID: nil)
        async let commitmentsTask = dependencies.recurringCommitmentRepository.commitments()
        async let occurrencesTask = dependencies.recurringCommitmentRepository.allOccurrences()
        async let splitLinesTask = dependencies.transactionSplitRepository.allSplitLines()
        async let sharesTask = dependencies.sharedExpenseShareRepository.allShares()
        async let attachmentsTask = dependencies.transactionAttachmentRepository.allAttachments()

        let transactions = try await pagedAllTransactions()

        let encoder = Self.makeEncoder()
        var records: [SyncRecordID: SyncLocalRecord] = [:]

        func register<T: Encodable>(
            kind: SyncEntityKind,
            key: String,
            modifiedAt: Date?,
            value: T,
            attachmentPath: String? = nil
        ) throws {
            let id = SyncRecordID(entityKind: kind, entityKey: key)
            let json = try encoder.encode(value)
            let hash = Self.sha256Hex(json)
            let lacksMutableTimestamp: Bool
            switch kind {
            case .account, .category, .merchant, .tag, .rule, .budgetAmountHistory, .splitLine:
                lacksMutableTimestamp = true
            default:
                lacksMutableTimestamp = modifiedAt == nil
            }
            let fallback = fallbackTimestamps[id.recordName]
            let effectiveDate: Date
            if lacksMutableTimestamp {
                effectiveDate = syncedHashes[id.recordName] != hash
                    ? max(now, fallback ?? .distantPast)
                    : fallback ?? modifiedAt ?? now
            } else {
                effectiveDate = modifiedAt ?? fallback ?? now
            }
            records[id] = SyncLocalRecord(
                id: id,
                modifiedAt: effectiveDate,
                canonicalJSON: json,
                contentHash: hash,
                attachmentRelativePath: attachmentPath
            )
        }

        for item in try await accountsTask {
            try register(kind: .account, key: item.id.uuidString.lowercased(), modifiedAt: item.reportedBalance?.asOf, value: item)
        }
        for item in try await categoriesTask {
            try register(kind: .category, key: item.id.uuidString.lowercased(), modifiedAt: nil, value: item)
        }
        for item in try await merchantsTask {
            try register(kind: .merchant, key: item.id.uuidString.lowercased(), modifiedAt: nil, value: item)
        }
        for item in try await tagsTask {
            try register(kind: .tag, key: item.id.uuidString.lowercased(), modifiedAt: nil, value: item)
        }
        for item in try await connectionsTask {
            try register(kind: .connection, key: item.id.uuidString.lowercased(), modifiedAt: item.updatedAt, value: item)
        }
        for item in try await batchesTask {
            try register(kind: .importBatch, key: item.id.uuidString.lowercased(), modifiedAt: item.completedAt, value: item)
        }
        for item in transactions {
            try register(kind: .transaction, key: item.id.uuidString.lowercased(), modifiedAt: item.updatedAt, value: item)
        }
        for item in try await annotationsTask {
            try register(kind: .annotation, key: item.transactionID.uuidString.lowercased(), modifiedAt: item.updatedAt, value: item)
        }
        for item in try await collectionsTask {
            try register(kind: .transactionCollection, key: item.id.uuidString.lowercased(), modifiedAt: item.updatedAt, value: item)
        }
        for item in try await overridesTask {
            try register(kind: .transactionCollectionOverride, key: item.id, modifiedAt: item.updatedAt, value: item)
        }
        for item in try await rulesTask {
            try register(kind: .rule, key: item.id.uuidString.lowercased(), modifiedAt: nil, value: item)
        }
        for item in try await budgetsTask {
            try register(kind: .budget, key: item.id.uuidString.lowercased(), modifiedAt: item.updatedAt, value: item)
        }
        for item in try await historyTask {
            try register(kind: .budgetAmountHistory, key: item.id.uuidString.lowercased(), modifiedAt: item.periodStart, value: item)
        }
        for item in try await commitmentsTask {
            try register(kind: .recurringCommitment, key: item.id.uuidString.lowercased(), modifiedAt: item.updatedAt, value: item)
        }
        for item in try await occurrencesTask {
            try register(kind: .recurringOccurrence, key: item.id.uuidString.lowercased(), modifiedAt: item.createdAt, value: item)
        }
        // Splits werden atomar pro Eltern-Transaktion synchronisiert, damit
        // die Summeninvariante niemals durch Teil-Syncs verletzt wird.
        let splitsByParent = Dictionary(grouping: try await splitLinesTask, by: \.parentTransactionID)
        for (parentID, lines) in splitsByParent {
            let sorted = lines.sorted { $0.id.uuidString < $1.id.uuidString }
            try register(kind: .splitLine, key: parentID.uuidString.lowercased(), modifiedAt: nil, value: sorted)
        }
        for item in try await sharesTask {
            try register(kind: .sharedExpenseShare, key: item.id.uuidString.lowercased(), modifiedAt: item.updatedAt, value: item)
        }
        for item in try await attachmentsTask {
            try register(
                kind: .attachment,
                key: item.id.uuidString.lowercased(),
                modifiedAt: item.createdAt,
                value: item,
                attachmentPath: item.localRelativePath
            )
        }

        // Nie festgelegt = kein Datensatz: Ein neues Gerät überschreibt damit
        // nicht den Betrag der anderen.
        if let change = dependencies.preferences.plannedSpendingChange {
            try register(
                kind: .plannedSpending,
                key: SyncRecordID.plannedSpending.entityKey,
                modifiedAt: change.changedAt,
                value: PlannedSpendingPayload(amount: change.amount)
            )
        }

        return records
    }

    // MARK: - Encrypt / Decrypt

    func encrypt(_ record: SyncLocalRecord, masterKey: Data, now: Date = Date()) throws -> EncryptedSyncRecord {
        let modifiedAt = record.modifiedAt > Date(timeIntervalSince1970: 0) ? record.modifiedAt : now
        let envelope = SyncRecordEnvelope(
            entityKind: record.id.entityKind,
            entityKey: record.id.entityKey,
            modifiedAt: modifiedAt,
            payload: record.canonicalJSON,
            attachmentRelativePath: record.attachmentRelativePath
        )
        let envelopeData = try Self.makeEncoder().encode(envelope)
        let encryptedPayload = try SyncEncryption.seal(
            envelopeData,
            key: masterKey,
            recordName: record.id.recordName
        )

        var encryptedAttachment: Data?
        if let relativePath = record.attachmentRelativePath {
            let service = try resolvedAttachmentService()
            let fileURL = service.absoluteURL(forRelativePath: relativePath)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let rawBytes = try service.data(forRelativePath: relativePath)
                encryptedAttachment = try SyncEncryption.sealAttachment(
                    rawBytes,
                    key: masterKey,
                    recordName: record.id.recordName
                )
            }
        }

        return EncryptedSyncRecord(
            recordID: record.id,
            formatVersion: SyncRecordEnvelope.currentFormatVersion,
            modifiedAt: modifiedAt,
            encryptedPayload: encryptedPayload,
            encryptedAttachmentData: encryptedAttachment
        )
    }

    struct DecryptedRecord: Sendable {
        let envelope: SyncRecordEnvelope
        let contentHash: String
        let decryptedAttachmentData: Data?
    }

    func decrypt(_ encrypted: EncryptedSyncRecord, masterKey: Data) throws -> DecryptedRecord {
        let envelopeData = try SyncEncryption.open(
            encrypted.encryptedPayload,
            key: masterKey,
            recordName: encrypted.recordID.recordName
        )
        let envelope = try Self.makeDecoder().decode(SyncRecordEnvelope.self, from: envelopeData)
        guard envelope.formatVersion == SyncRecordEnvelope.currentFormatVersion else {
            throw SyncEncryptionError.unsupportedFormat
        }
        var attachmentBytes: Data?
        if let encryptedAsset = encrypted.encryptedAttachmentData {
            attachmentBytes = try SyncEncryption.openAttachment(
                encryptedAsset,
                key: masterKey,
                recordName: encrypted.recordID.recordName
            )
        }
        return DecryptedRecord(
            envelope: envelope,
            contentHash: Self.sha256Hex(envelope.payload),
            decryptedAttachmentData: attachmentBytes
        )
    }

    // MARK: - Merge & Apply (Remote -> Local)

    /// Deterministische Last-Write-Wins-Entscheidung:
    /// `true`, wenn der empfangene Stand den lokalen Stand ersetzen soll.
    static func remoteWins(
        remoteModifiedAt: Date,
        remoteHash: String,
        local: SyncLocalRecord?,
        lastSyncedHash: String?
    ) -> Bool {
        guard let local else { return true }
        if local.contentHash == remoteHash { return false }
        // Lokaler Stand wurde seit dem letzten Sync gar nicht verändert: Remote gewinnt immer.
        if let lastSyncedHash, local.contentHash == lastSyncedHash { return true }
        // Beide Seiten wurden verändert: neuerer Zeitstempel gewinnt; bei Gleichstand
        // deterministischer Tie-Breaker über den Inhalts-Hash (beide Geräte wählen gleich).
        if remoteModifiedAt != local.modifiedAt {
            return remoteModifiedAt > local.modifiedAt
        }
        return remoteHash > local.contentHash
    }

    /// - Parameters:
    ///   - localSnapshot: Lokaler Stand vor dem Einspielen; nötig, damit
    ///     Datensätze mit fachlichem Schlüssel (Budget-Betragshistorie) gegen
    ///     ihr lokales Gegenstück nach derselben Last-Write-Wins-Regel
    ///     entscheiden wie gleich benannte Datensätze.
    ///   - syncedHashes: Manifest-Hashes zum selben Zeitpunkt.
    func apply(
        decrypted: DecryptedRecord,
        localSnapshot: [SyncRecordID: SyncLocalRecord] = [:],
        syncedHashes: [String: String] = [:]
    ) async throws {
        let decoder = Self.makeDecoder()
        let data = decrypted.envelope.payload

        switch decrypted.envelope.entityKind {
        case .account:
            let account = try decoder.decode(Account.self, from: data)
            try await dependencies.accountRepository.upsert([account])
            if let reported = account.reportedBalance {
                try await dependencies.accountRepository.saveReportedBalance(reported, accountID: account.id)
            }
        case .category:
            let category = try decoder.decode(Category.self, from: data)
            try await dependencies.categoryRepository.upsert([category])
        case .merchant:
            let merchant = try decoder.decode(Merchant.self, from: data)
            try await dependencies.merchantRepository.upsert([merchant])
        case .tag:
            let tag = try decoder.decode(Tag.self, from: data)
            try await dependencies.tagRepository.upsert([tag])
        case .connection:
            let connection = try decoder.decode(Connection.self, from: data)
            try await dependencies.connectionRepository.upsert([connection])
        case .importBatch:
            let batch = try decoder.decode(ImportBatch.self, from: data)
            try await dependencies.importBatchRepository.upsert([batch])
        case .transaction:
            let transaction = try decoder.decode(Transaction.self, from: data)
            try await dependencies.transactionRepository.upsert([transaction])
        case .annotation:
            let annotation = try decoder.decode(TransactionAnnotation.self, from: data)
            try await dependencies.transactionAnnotationRepository.upsert([annotation])
        case .transactionCollection:
            let collection = try decoder.decode(TransactionCollection.self, from: data)
            try await dependencies.transactionCollectionRepository.upsert([collection])
        case .transactionCollectionOverride:
            let override = try decoder.decode(TransactionCollectionOverride.self, from: data)
            try await dependencies.transactionCollectionOverrideRepository.upsert([override])
        case .rule:
            let rule = try decoder.decode(CategoryRule.self, from: data)
            try await dependencies.ruleRepository.upsert([rule])
        case .budget:
            let budget = try decoder.decode(Budget.self, from: data)
            try await dependencies.budgetRepository.upsert([budget])
        case .budgetAmountHistory:
            let entry = try decoder.decode(BudgetAmountHistory.self, from: data)
            try await applyAmountHistory(
                entry,
                decrypted: decrypted,
                localSnapshot: localSnapshot,
                syncedHashes: syncedHashes
            )
        case .recurringCommitment:
            let commitment = try decoder.decode(RecurringCommitment.self, from: data)
            try await dependencies.recurringCommitmentRepository.upsert([commitment])
        case .recurringOccurrence:
            let occurrence = try decoder.decode(RecurringOccurrence.self, from: data)
            let existing = try await dependencies.recurringCommitmentRepository.occurrences(commitmentID: occurrence.commitmentID)
            if !existing.contains(where: { $0.id == occurrence.id }) {
                try await dependencies.recurringCommitmentRepository.addOccurrence(occurrence)
            }
        case .splitLine:
            guard let parentID = UUID(uuidString: decrypted.envelope.entityKey) else { return }
            let lines = try decoder.decode([TransactionSplitLine].self, from: data)
            try await dependencies.transactionSplitRepository.replaceAll(parentTransactionID: parentID, with: lines)
        case .sharedExpenseShare:
            let share = try decoder.decode(SharedExpenseShare.self, from: data)
            try await dependencies.sharedExpenseShareRepository.upsert([share])
        case .attachment:
            let attachment = try decoder.decode(TransactionAttachment.self, from: data)
            if let fileBytes = decrypted.decryptedAttachmentData {
                let service = try resolvedAttachmentService()
                let destination = service.absoluteURL(forRelativePath: attachment.localRelativePath)
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try fileBytes.write(to: destination, options: .atomic)
            }
            let existing = try await dependencies.transactionAttachmentRepository.attachments(transactionID: attachment.transactionID)
            if existing.contains(where: { $0.id == attachment.id }) {
                try await dependencies.transactionAttachmentRepository.delete(id: attachment.id)
            }
            try await dependencies.transactionAttachmentRepository.add(attachment)
        case .plannedSpending:
            let payload = try decoder.decode(PlannedSpendingPayload.self, from: data)
            dependencies.preferences.setPlannedSpendingChange(
                PlannedSpendingChange(amount: payload.amount, changedAt: decrypted.envelope.modifiedAt)
            )
        }
    }

    /// Ein Historieneintrag ist fachlich über `(budgetID, periodStart)`
    /// identifiziert, sein Sync-Schlüssel ist aber die Zeilen-ID. Haben zwei
    /// Geräte unabhängig einen Eintrag für dieselbe Periode angelegt, gewinnt
    /// der Inhalt nach derselben Regel wie bei gleichen IDs (`remoteWins`
    /// gegen jedes lokale Gegenstück); die überlebende ID ist auf beiden
    /// Geräten die kleinste UUID. So bleibt pro Periode genau ein Datensatz.
    private func applyAmountHistory(
        _ entry: BudgetAmountHistory,
        decrypted: DecryptedRecord,
        localSnapshot: [SyncRecordID: SyncLocalRecord],
        syncedHashes: [String: String]
    ) async throws {
        guard let merger = dependencies.budgetRepository as? any BudgetAmountHistorySyncMerging else {
            throw SyncApplyError.applyUnsupported(kind: SyncEntityKind.budgetAmountHistory.rawValue)
        }
        let localCounterparts = try await dependencies.budgetRepository.amountHistory(budgetID: entry.budgetID)
            .filter { $0.periodStart == entry.periodStart && $0.id != entry.id }
        let remoteContentWins = localCounterparts.allSatisfy { counterpart in
            let counterpartID = SyncRecordID(
                entityKind: .budgetAmountHistory,
                entityKey: counterpart.id.uuidString.lowercased()
            )
            return Self.remoteWins(
                remoteModifiedAt: decrypted.envelope.modifiedAt,
                remoteHash: decrypted.contentHash,
                local: localSnapshot[counterpartID],
                lastSyncedHash: syncedHashes[counterpartID.recordName]
            )
        }
        try await merger.mergeRemoteAmountHistory(entry, remoteContentWins: remoteContentWins)
    }

    /// Wendet eine entfernte Löschung an.
    /// - Returns: `true`, wenn lokal etwas entfernt wurde; `false`, wenn der
    ///   Datensatz bewusst bleibt (Händler mit lokalen Verweisen). Der Engine
    ///   lädt ihn dann erneut hoch, sodass beide Geräte wieder gleich sind.
    @discardableResult
    func applyDeletion(recordID: SyncRecordID) async throws -> Bool {
        switch recordID.entityKind {
        case .account:
            guard let id = UUID(uuidString: recordID.entityKey) else { return false }
            try await dependencies.accountRepository.deleteAccountWithTransactions(id: id)
        case .category:
            guard let id = UUID(uuidString: recordID.entityKey) else { return false }
            try await dependencies.categoryRepository.delete(id: id, reassignTo: nil)
        case .merchant:
            guard let id = UUID(uuidString: recordID.entityKey) else { return false }
            // Kinder (Transaktionen, Regeln, Wiederkehrendes) werden vorher
            // gelöscht (umgekehrte applyOrder). Was danach noch verweist, hält
            // den Händler am Leben – nie eine hängende Referenz.
            return try await dependencies.merchantRepository.deleteIfUnreferenced(id: id)
        case .tag:
            guard let id = UUID(uuidString: recordID.entityKey) else { return false }
            try await dependencies.tagRepository.delete(id: id)
        case .connection:
            guard let id = UUID(uuidString: recordID.entityKey) else { return false }
            try await dependencies.connectionRepository.delete(id: id)
        case .importBatch:
            guard let id = UUID(uuidString: recordID.entityKey) else { return false }
            try await dependencies.importBatchRepository.delete(id: id)
        case .transaction:
            guard let id = UUID(uuidString: recordID.entityKey) else { return false }
            try await dependencies.transactionRepository.deleteTransactions(ids: [id])
        case .annotation:
            guard let transactionID = UUID(uuidString: recordID.entityKey) else { return false }
            try await dependencies.transactionAnnotationRepository.delete(transactionID: transactionID)
        case .transactionCollection:
            guard let id = UUID(uuidString: recordID.entityKey) else { return false }
            try await dependencies.transactionCollectionRepository.delete(id: id)
        case .transactionCollectionOverride:
            let parts = recordID.entityKey.split(separator: "|", maxSplits: 1)
            guard parts.count == 2,
                  let collectionID = UUID(uuidString: String(parts[0])),
                  let transactionID = UUID(uuidString: String(parts[1])) else { return false }
            try await dependencies.transactionCollectionOverrideRepository.delete(
                collectionID: collectionID,
                transactionID: transactionID
            )
        case .rule:
            guard let id = UUID(uuidString: recordID.entityKey) else { return false }
            try await dependencies.ruleRepository.delete(id: id)
        case .budget:
            guard let id = UUID(uuidString: recordID.entityKey) else { return false }
            try await dependencies.budgetRepository.delete(id: id)
        case .budgetAmountHistory:
            guard let id = UUID(uuidString: recordID.entityKey) else { return false }
            // Keine stille Auslassung: Ohne Lösch-Fähigkeit bricht der Sync
            // sichtbar ab, statt den Eintrag lokal stehen zu lassen.
            guard let repository = dependencies.budgetRepository as? any BudgetAmountHistoryDeleting else {
                throw SyncApplyError.deletionUnsupported(kind: recordID.entityKind.rawValue)
            }
            try await repository.deleteAmountHistory(id: id)
        case .recurringCommitment:
            guard let id = UUID(uuidString: recordID.entityKey) else { return false }
            try await dependencies.recurringCommitmentRepository.delete(id: id)
        case .recurringOccurrence:
            guard let id = UUID(uuidString: recordID.entityKey) else { return false }
            try await dependencies.recurringCommitmentRepository.removeOccurrence(id: id)
        case .splitLine:
            guard let parentID = UUID(uuidString: recordID.entityKey) else { return false }
            try await dependencies.transactionSplitRepository.deleteAll(parentTransactionID: parentID)
        case .sharedExpenseShare:
            guard let id = UUID(uuidString: recordID.entityKey) else { return false }
            try await dependencies.sharedExpenseShareRepository.delete(id: id)
        case .attachment:
            guard let id = UUID(uuidString: recordID.entityKey) else { return false }
            let all = try await dependencies.transactionAttachmentRepository.allAttachments()
            if let existing = all.first(where: { $0.id == id }) {
                if let service = try? resolvedAttachmentService() {
                    try? service.delete(relativePath: existing.localRelativePath)
                }
            }
            try await dependencies.transactionAttachmentRepository.delete(id: id)
        case .plannedSpending:
            // Entfernen läuft über einen Datensatz ohne Betrag. Eine Löschung
            // bedeutet nur, dass ein Gerät seine Einstellung verloren hat:
            // behalten und erneut hochladen.
            return false
        }
        return true
    }

    private func pagedAllTransactions() async throws -> [Transaction] {
        var result: [Transaction] = []
        var offset = 0
        while true {
            let page = try await dependencies.transactionRepository.transactionPage(
                matching: TransactionQuery(),
                sort: .dateDescending,
                offset: offset,
                limit: BackupService.transactionPageSize
            )
            result.append(contentsOf: page.transactions)
            if !page.hasMore || page.transactions.isEmpty { break }
            offset += page.transactions.count
        }
        return result
    }
}
