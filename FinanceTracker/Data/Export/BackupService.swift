import Foundation

/// Vollständiges Backup (Roadmap #151–153 / WP29): versioniert, ohne
/// Secrets. Die Wiederherstellung übernimmt BackupRestoreService.
struct FinanceTrackerBackup: Codable, Sendable {
    /// V4: P2 Sparziele (Budget.targetAmount/targetDate). V3: Transaction
    /// Collections + Overrides. V4+Shares: optionales
    /// `sharedExpenseShares`-Feld (kein Bump: abwärtskompatibel).
    static let formatVersion = 4

    let formatVersion: Int
    let exportedAt: Date

    let accounts: [Account]
    let transactions: [Transaction]
    let annotations: [TransactionAnnotation]
    let transactionCollections: [TransactionCollection]
    let transactionCollectionOverrides: [TransactionCollectionOverride]
    let categories: [Category]
    let merchants: [Merchant]
    let rules: [CategoryRule]
    let tags: [Tag]
    let budgets: [Budget]
    let budgetAmountHistory: [BudgetAmountHistory]
    let recurringCommitments: [RecurringCommitment]
    let recurringOccurrences: [RecurringOccurrence]
    let splitLines: [TransactionSplitLine]
    let importBatches: [ImportBatch]
    /// P2 Gruppenanteile (User-Sidecar, #27): je Transaktion N Zeilen.
    /// Optionaler Key (V4-Append): fehlt er, gilt [].
    let sharedExpenseShares: [SharedExpenseShare]
    /// Attachment-Metadaten (Dateiinhalte liegen im Package unter attachments/).
    var attachments: [TransactionAttachment]
    /// Connections nur als Metadaten (ohne Secrets: die liegen in der
    /// Keychain, Roadmap #151/#186).
    let connections: [Connection]
    /// Vom Nutzer gelöschte Standardkategorien (V4-Append, optionaler Key).
    let deletedDefaultCategoryIDs: [Category.ID]
}

extension FinanceTrackerBackup {
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let sourceVersion = try container.decode(Int.self, forKey: .formatVersion)
        guard (1...Self.formatVersion).contains(sourceVersion) else {
            throw BackupError.unsupportedFormatVersion(sourceVersion)
        }

        formatVersion = Self.formatVersion
        exportedAt = try container.decode(Date.self, forKey: .exportedAt)
        accounts = try container.decode([Account].self, forKey: .accounts)
        transactions = try container.decode([Transaction].self, forKey: .transactions)
        annotations = try container.decode([TransactionAnnotation].self, forKey: .annotations)
        categories = try container.decode([Category].self, forKey: .categories)
        merchants = try container.decodeIfPresent([Merchant].self, forKey: .merchants) ?? []
        rules = try container.decode([CategoryRule].self, forKey: .rules)
        tags = try container.decode([Tag].self, forKey: .tags)
        budgets = try container.decode([Budget].self, forKey: .budgets)
        budgetAmountHistory = try container.decode([BudgetAmountHistory].self, forKey: .budgetAmountHistory)
        recurringCommitments = try container.decode([RecurringCommitment].self, forKey: .recurringCommitments)
        splitLines = try container.decode([TransactionSplitLine].self, forKey: .splitLines)
        importBatches = try container.decode([ImportBatch].self, forKey: .importBatches)
        connections = try container.decode([Connection].self, forKey: .connections)

        if sourceVersion >= 2 {
            recurringOccurrences = try container.decode([RecurringOccurrence].self, forKey: .recurringOccurrences)
            attachments = try container.decode([TransactionAttachment].self, forKey: .attachments)
        } else {
            recurringOccurrences = try container.decodeIfPresent(
                [RecurringOccurrence].self,
                forKey: .recurringOccurrences
            ) ?? []
            attachments = try container.decodeIfPresent(
                [TransactionAttachment].self,
                forKey: .attachments
            ) ?? []
        }

        if sourceVersion >= 3 {
            transactionCollections = try container.decode(
                [TransactionCollection].self,
                forKey: .transactionCollections
            )
            transactionCollectionOverrides = try container.decode(
                [TransactionCollectionOverride].self,
                forKey: .transactionCollectionOverrides
            )
        } else {
            transactionCollections = []
            transactionCollectionOverrides = []
        }

        // P2-Append (#34): optionale Shares, V4 ohne Key liest als [].
        // Korrupte Shares werden NICHT maskiert (#23): vorhandene, aber
        // unparsebare Einträge werfen statt still [] zu liefern.
        sharedExpenseShares = try container.decodeIfPresent(
            [SharedExpenseShare].self,
            forKey: .sharedExpenseShares
        ) ?? []
        deletedDefaultCategoryIDs = try container.decodeIfPresent(
            [Category.ID].self,
            forKey: .deletedDefaultCategoryIDs
        ) ?? []
    }
}

extension FinanceTrackerBackup {
    /// Ohne Verweise auf Einträge, die es nicht mehr gibt (Kategorie gelöscht,
    /// auf dem anderen Gerät entfernt). Ein einzelner solcher Verweis soll
    /// nicht das ganze Backup verhindern. Bereinigt wird nur die Kopie: Im
    /// Bestand kann der Eintrag bloß gerade unlesbar sein, und ein geleerter
    /// Verweis ginge per iCloud auf alle Geräte.
    ///
    /// Buchungen ohne Konto bleiben stehen und fallen in der Prüfung auf:
    /// Sie wegzulassen hieße, still Geldbeträge zu verlieren.
    func removingDanglingReferences() -> FinanceTrackerBackup {
        let transactionIDs = Set(transactions.map(\.id))
        let categoryIDs = Set(categories.map(\.id))
        let merchantIDs = Set(merchants.map(\.id))
        let tagIDs = Set(tags.map(\.id))
        let batchIDs = Set(importBatches.map(\.id))
        let connectionIDs = Set(connections.map(\.id))
        let budgetIDs = Set(budgets.map(\.id))
        let commitmentIDs = Set(recurringCommitments.map(\.id))
        let collectionIDs = Set(transactionCollections.map(\.id))

        func known(_ id: UUID?, in ids: Set<UUID>) -> UUID? {
            id.flatMap { ids.contains($0) ? $0 : nil }
        }
        func map<T>(_ rows: [T], _ change: (inout T) -> Void) -> [T] {
            rows.map { row in
                var row = row
                change(&row)
                return row
            }
        }

        return FinanceTrackerBackup(
            formatVersion: formatVersion,
            exportedAt: exportedAt,
            accounts: map(accounts) { $0.connectionID = known($0.connectionID, in: connectionIDs) },
            transactions: map(transactions) {
                $0.categoryID = known($0.categoryID, in: categoryIDs)
                $0.merchantID = known($0.merchantID, in: merchantIDs)
                $0.importBatchID = known($0.importBatchID, in: batchIDs)
                $0.tagIDs = $0.tagIDs?.filter(tagIDs.contains)
            },
            annotations: map(annotations.filter { transactionIDs.contains($0.transactionID) }) {
                $0.tagIDs = $0.tagIDs?.filter(tagIDs.contains)
            },
            transactionCollections: transactionCollections,
            transactionCollectionOverrides: transactionCollectionOverrides.filter {
                collectionIDs.contains($0.collectionID) && transactionIDs.contains($0.transactionID)
            },
            categories: map(categories) { $0.parentID = known($0.parentID, in: categoryIDs) },
            merchants: merchants,
            rules: rules.filter { categoryIDs.contains($0.categoryID) },
            tags: tags,
            budgets: map(budgets) {
                $0.categoryIDs.formIntersection(categoryIDs)
                $0.tagIDs.formIntersection(tagIDs)
            },
            budgetAmountHistory: budgetAmountHistory.filter { budgetIDs.contains($0.budgetID) },
            recurringCommitments: map(recurringCommitments) { $0.categoryID = known($0.categoryID, in: categoryIDs) },
            recurringOccurrences: recurringOccurrences.filter {
                commitmentIDs.contains($0.commitmentID) && transactionIDs.contains($0.transactionID)
            },
            splitLines: map(splitLines.filter { transactionIDs.contains($0.parentTransactionID) }) {
                $0.categoryID = known($0.categoryID, in: categoryIDs)
            },
            importBatches: importBatches,
            sharedExpenseShares: sharedExpenseShares.filter { transactionIDs.contains($0.transactionID) },
            attachments: attachments.filter { transactionIDs.contains($0.transactionID) },
            connections: connections,
            deletedDefaultCategoryIDs: deletedDefaultCategoryIDs
        )
    }
}

struct BackupAttachmentFile: Sendable {
    let relativePath: String
    let data: Data
}

enum BackupError: Error, Equatable, LocalizedError {
    case invalidRestore(String)
    case unsupportedFormatVersion(Int)
    case attachmentFileMissing(String)
    /// Der Datei-Export findet die Belegdatei einer Buchung nicht.
    case receiptFileMissing(fileName: String, booking: String)
    /// WP17 (§123): Gesamtgröße der Belege überschreitet die Policy-Grenze,
    /// kontrollierter Fehler statt OOM-Risiko.
    case attachmentBudgetExceeded(totalBytes: Int, limitBytes: Int)
    var errorDescription: String? {
        switch self {
        case .invalidRestore(let reason): reason
        case .unsupportedFormatVersion(let version): String(localized: "Backup-Version \(version) wird nicht unterstützt.")
        case .attachmentFileMissing(let path): String(localized: "Belegdatei fehlt: \(path).")
        case .receiptFileMissing(let fileName, let booking): String(localized: "Die Datei zum Beleg „\(fileName)“ fehlt (\(booking)). Entferne den Beleg bei dieser Transaktion und versuche es erneut.")
        case .attachmentBudgetExceeded(let bytes, let limit): String(localized: "Belege sind zu groß (\(bytes / 1024 / 1024) MB; Grenze \(limit / 1024 / 1024) MB).")
        }
    }

}

/// WP30: Backup-Aufbau läuft OFF-MAIN (Repository-Loads sind actor-
/// gekapselt, Encoding/Package-Bau detached). MainActor sieht nur den
/// UI-Progress.
enum BackupService {
    typealias Dependencies = any HasAccountRepository & HasBudgetRepository & HasCategoryRepository & HasConnectionRepository & HasImportBatchRepository & HasMerchantRepository & HasRecurringCommitmentRepository & HasRuleRepository & HasSharedExpenseShareRepository & HasTagRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionCollectionOverrideRepository & HasTransactionCollectionRepository & HasTransactionRepository & HasTransactionSplitRepository & HasUserDefaults

    /// - Parameter validate: Nur Tests schalten die Prüfung ab, um gezielt
    ///   ungültige Backups für die Restore-Prüfung zu bauen.
    nonisolated static func makeBackup(dependencies: Dependencies, validate: Bool = true) async throws -> FinanceTrackerBackup {
        async let accountsTask = dependencies.accountRepository.accounts()
        async let annotationsTask = dependencies.transactionAnnotationRepository.annotations()
        async let collectionsTask = dependencies.transactionCollectionRepository.collections()
        async let overridesTask = dependencies.transactionCollectionOverrideRepository.allOverrides()
        async let categoriesTask = dependencies.categoryRepository.categories()
        async let merchantsTask = dependencies.merchantRepository.merchants()
        async let rulesTask = dependencies.ruleRepository.rules()
        async let tagsTask = dependencies.tagRepository.tags()
        async let budgetsTask = dependencies.budgetRepository.budgets()
        async let historyTask = dependencies.budgetRepository.amountHistory(budgetID: nil)
        async let commitmentsTask = dependencies.recurringCommitmentRepository.commitments()
        async let occurrencesTask = dependencies.recurringCommitmentRepository.allOccurrences()
        async let splitLinesTask = dependencies.transactionSplitRepository.allSplitLines()
        async let sharesTask = dependencies.sharedExpenseShareRepository.allShares()
        async let batchesTask = dependencies.importBatchRepository.batches()
        async let connectionsTask = dependencies.connectionRepository.connections()
        async let attachmentsTask = dependencies.transactionAttachmentRepository.allAttachments()
        async let transactionsTask = dependencies.transactionRepository.transactions(matching: TransactionQuery())

        let stored = FinanceTrackerBackup(
            formatVersion: FinanceTrackerBackup.formatVersion,
            exportedAt: Date(),
            accounts: try await accountsTask,
            transactions: try await transactionsTask,
            annotations: try await annotationsTask,
            transactionCollections: try await collectionsTask,
            transactionCollectionOverrides: try await overridesTask,
            categories: try await categoriesTask,
            merchants: try await merchantsTask,
            rules: try await rulesTask,
            tags: try await tagsTask,
            budgets: try await budgetsTask,
            budgetAmountHistory: try await historyTask,
            recurringCommitments: try await commitmentsTask,
            recurringOccurrences: try await occurrencesTask,
            splitLines: try await splitLinesTask,
            importBatches: try await batchesTask,
            sharedExpenseShares: try await sharesTask,
            attachments: try await attachmentsTask,
            // Die Sitzungs-ID der Bank gehört nicht in eine Datei, die
            // weitergegeben werden kann (Rule 34). Nach einer Wiederherstellung
            // wird die Bank neu verbunden.
            connections: try await connectionsTask.map { connection in
                var exported = connection
                exported.providerConnectionID = nil
                return exported
            },
            deletedDefaultCategoryIDs: SystemCatalogSeeder.deletedDefaultCategoryIDs(
                stored: try await categoriesTask, defaults: dependencies.userDefaults
            )
        )
        guard validate else { return stored }
        let backup = stored.removingDanglingReferences()
        // Dieselbe Prüfung wie beim Wiederherstellen: ein Backup, das sich
        // nicht wiederherstellen ließe, wird gar nicht erst geschrieben.
        do {
            try BackupRestoreService.validate(backup)
        } catch {
            throw BackupExportError.notRestorable(reason: error.localizedDescription)
        }
        return backup
    }

    /// WP29 (§201): Vollständiges Backup als `.ftbackup`-Package (ZIP) mit
    /// manifest.json, data.json und den Attachment-Dateien.
    ///
    /// Fehlt eine Attachment-Datei im Dateisystem, schlägt das Backup
    /// kontrolliert fehl (kein stiller Fallback: §17/§18).
    ///
    /// WP17 (§120-124): Memory-Policy:
    /// - `includeAttachments: false` → Datenbackup ohne Belege (klein).
    /// - Mit Belegen wird die GESAMTGRÖSSE vor dem RAM-Load geprüft
    ///   (Default-Limit 500 MB); Überschreitung → kontrollierter Fehler,
    ///   nicht OOM. Der ZIP-Writer bleibt In-Memory, aber begrenzt.
    nonisolated static let maxTotalAttachmentBytesDefault = 500 * 1024 * 1024

    nonisolated static func makeBackupPackage(
        dependencies: Dependencies,
        appVersion: String = BackupService.appVersion,
        includeAttachments: Bool = true,
        maxTotalAttachmentBytes: Int = BackupService.maxTotalAttachmentBytesDefault,
        attachmentsBaseDirectory: URL? = nil
    ) async throws -> Data {
        let backup = try await makeBackup(dependencies: dependencies)

        guard includeAttachments, !backup.attachments.isEmpty else {
            // Datenbackup ohne Belege: Ohne Dateien wandern auch die Einträge
            // der Belege nicht mit. Ein Eintrag ohne Datei wäre nach der
            // Wiederherstellung ein toter Verweis, und das Archiv ließe sich
            // nicht mehr gegen sein Manifest prüfen.
            var stripped = backup
            stripped.attachments = []
            let dataOnly = stripped
            return try await Task.detached(priority: .userInitiated) {
                try PerfSignpost.measure("BackupExport") {
                    try verifiedPackage(backup: dataOnly, attachmentFiles: [], appVersion: appVersion)
                }
            }.value
        }

        guard let baseDirectory = attachmentsBaseDirectory ?? dependencies.attachmentsDirectory else {
            throw AttachmentService.AttachmentServiceError.applicationSupportUnavailable
        }

        // Gesamtgröße VOR dem RAM-Load bestimmen.
        let totalBytes = try await Task.detached(priority: .userInitiated) {
            try Self.totalAttachmentBytes(of: backup, baseDirectory: baseDirectory)
        }.value
        guard totalBytes <= maxTotalAttachmentBytes else {
            throw BackupError.attachmentBudgetExceeded(
                totalBytes: totalBytes,
                limitBytes: maxTotalAttachmentBytes
            )
        }

        let attachmentFiles: [BackupAttachmentFile] = try await Task.detached(priority: .userInitiated) {
            let service = AttachmentService(attachmentsBaseDirectory: baseDirectory)
            return try backup.attachments.map { attachment in
                guard let data = try? service.data(forRelativePath: attachment.localRelativePath), !data.isEmpty else {
                    throw missingFile(of: attachment, in: backup)
                }
                return BackupAttachmentFile(relativePath: attachment.localRelativePath, data: data)
            }
        }.value

        return try await Task.detached(priority: .userInitiated) {
            try PerfSignpost.measure("BackupExport") {
                try verifiedPackage(backup: backup, attachmentFiles: attachmentFiles, appVersion: appVersion)
            }
        }.value
    }

    /// Packt das Backup und prüft das fertige Archiv mit den Regeln der
    /// Wiederherstellung (Manifest, Dateiliste, Belege). Ein Archiv, das
    /// sich nicht wiederherstellen ließe, wird nicht zurückgegeben.
    private nonisolated static func verifiedPackage(
        backup: FinanceTrackerBackup,
        attachmentFiles: [BackupAttachmentFile],
        appVersion: String
    ) throws -> Data {
        let data = try package(backup: backup, attachmentFiles: attachmentFiles, appVersion: appVersion)
        do {
            try BackupRestoreService.verifyRestorable(data)
        } catch {
            throw BackupExportError.notRestorable(reason: error.localizedDescription)
        }
        return data
    }

    /// WP17 (§123): Gesamtgröße der Attachment-Dateien (Dateisystem-Attribute,
    /// kein RAM-Load).
    nonisolated static func totalAttachmentBytes(
        of backup: FinanceTrackerBackup,
        baseDirectory: URL
    ) throws -> Int {
        let service = AttachmentService(attachmentsBaseDirectory: baseDirectory)
        var total = 0
        for attachment in backup.attachments {
            let url = service.absoluteURL(forRelativePath: attachment.localRelativePath)
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
                throw missingFile(of: attachment, in: backup)
            }
            total += size
        }
        return total
    }

    /// Nennt die Buchung statt des internen Pfads, damit sich der Beleg in
    /// der App finden und entfernen lässt.
    private nonisolated static func missingFile(
        of attachment: TransactionAttachment,
        in backup: FinanceTrackerBackup
    ) -> BackupError {
        let booking = backup.transactions.first { $0.id == attachment.transactionID }
        return .receiptFileMissing(
            fileName: attachment.fileName,
            booking: booking.map { "\($0.effectiveMerchantName), \(AppDateFormatter.day($0.displayDate))" } ?? ""
        )
    }

    nonisolated static func package(
        backup: FinanceTrackerBackup,
        attachmentFiles: [BackupAttachmentFile],
        appVersion: String
    ) throws -> Data {
        let dataJSON = try encode(backup)

        struct Manifest: Codable {
            let formatVersion: Int
            let appVersion: String
            let exportedAt: Date
            let attachmentCount: Int
        }
        let manifest = Manifest(
            formatVersion: FinanceTrackerBackup.formatVersion,
            appVersion: appVersion,
            exportedAt: backup.exportedAt,
            attachmentCount: attachmentFiles.count
        )
        let manifestJSON = try encode(manifest)

        var entries: [BackupArchiveWriter.Entry] = [
            .init(name: "manifest.json", data: manifestJSON),
            .init(name: "data.json", data: dataJSON)
        ]
        for file in attachmentFiles {
            try BackupRestoreService.validatePath(file.relativePath)
            let sanitized = file.relativePath
            entries.append(.init(name: "attachments/\(sanitized)", data: file.data))
        }

        return try BackupArchiveWriter.archive(entries: entries)
    }

    nonisolated static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(value)
    }

    nonisolated static func decode(_ data: Data) throws -> FinanceTrackerBackup {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(FinanceTrackerBackup.self, from: data)
    }

    private static var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"
        return "\(version) (\(build))"
    }
}

/// Fehler beim Erstellen eines Backups.
enum BackupExportError: LocalizedError, Equatable {
    case notRestorable(reason: String)

    var errorDescription: String? {
        switch self {
        case .notRestorable(let reason):
            String(localized: "Das Backup wurde nicht gespeichert, weil es sich nicht wiederherstellen ließe: \(reason)")
        }
    }
}
