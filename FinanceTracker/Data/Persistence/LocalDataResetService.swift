import Foundation

/// WP2 (§13-16): Vollständiger Reset lokaler Finanzdaten.
///
/// Dieser Service behandelt alle lokalen Finance-Daten konsistent:
/// Attachment-Dateien + Metadaten, Tag-Join-Rows, Suchindex, Annotationen,
/// Collection-Overrides, Collections, Splits, Gruppenanteile, Occurrences, Commitments,
/// Budget-History, Budgets, Import-Batches,
/// Connections, Transaktionen, Konten, Kategorien, Merchants, Rules, Tags.
///
/// Referenzielle Integrität (§15): Join-/Child-Rows vor Parent-Entities.
/// Dateisystem und Metadaten der Attachments laufen nicht auseinander:
/// Dateien werden zuerst gelöscht, schlägt eine Datei-Operation fehl, bricht
/// der Reset ab, bevor Metadaten entfernt werden.
///
/// Keychain (§16): Dieser Reset löscht KEINE Verbindungs-Credentials. Ein
/// „Alle App-Daten und Verbindungen löschen"-Flow mit Keychain-Wipe wäre
/// eine separate, explizite Nutzeraktion.
struct LocalDataResetService: Sendable {
    typealias Dependencies = any HasAccountRepository & HasBudgetRepository & HasCategoryRepository & HasChangeTracker & HasConnectionRepository & HasImportBatchRepository & HasMerchantRepository & HasRecurringCommitmentRepository & HasRuleRepository & HasSharedExpenseShareRepository & HasTagRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionCollectionOverrideRepository & HasTransactionCollectionRepository & HasTransactionRepository & HasTransactionSplitRepository & HasWalletCaptureStore

    let dependencies: Dependencies

    func wipe() async throws {
        let attachments = try await dependencies.transactionAttachmentRepository.allAttachments()
        if !attachments.isEmpty {
            let baseDirectory = try AttachmentService.defaultBaseDirectory()
            let service = AttachmentService(attachmentsBaseDirectory: baseDirectory)
            for attachment in attachments {
                try service.delete(relativePath: attachment.localRelativePath)
            }
        }
        try await dependencies.transactionAttachmentRepository.deleteAll()

        try await dependencies.tagRepository.deleteAll()
        try await dependencies.transactionAnnotationRepository.deleteAll()
        try await dependencies.transactionCollectionOverrideRepository.deleteAll()
        try await dependencies.transactionCollectionRepository.deleteAll()
        try await dependencies.transactionSplitRepository.deleteAll()
        try await dependencies.sharedExpenseShareRepository.deleteAll()
        try await dependencies.recurringCommitmentRepository.deleteAll()
        try await dependencies.budgetRepository.deleteAll()
        try await dependencies.importBatchRepository.deleteAll()
        try await dependencies.connectionRepository.deleteAll()

        // Transaktionen (inkl. abgeleiteter Suchindex), dann Parents.
        try await dependencies.transactionRepository.deleteAll()
        try await dependencies.accountRepository.deleteAll()
        try await dependencies.categoryRepository.deleteAll()
        try await dependencies.merchantRepository.deleteAll()
        try await deleteAllRules()
        try await dependencies.walletCaptureStore.deleteAll()

        await dependencies.changeTracker.markChanged()
    }

    private func deleteAllRules() async throws {
        for rule in try await dependencies.ruleRepository.rules() {
            try await dependencies.ruleRepository.delete(id: rule.id)
        }
    }
}
