import Foundation
import os

/// Eingebauter System-Katalog (Standardkategorien und Händler-Merkregeln,
/// etwa REWE → Lebensmittel): gehört zu JEDER Installation.
///
/// Eigenschaften:
/// - Idempotent: Kategorien und System-Regeln haben stabile IDs
///   (Category.defaultCatalog()/stableSystemRuleID) → Upsert ohne Duplikate.
/// - Versioniert: Einmal pro Katalog-Version läuft ein Rückfill, der noch
///   offene (kategorielose) Buchungen per Regel matcht. Nur positive
///   Treffer, niemals ein „Sonstiges"-Fallback.
/// - User gewinnt: User-Regeln schlagen System-Regeln (RuleEngine sortiert
///   origin-first), bestehende Kategorien werden nie überschrieben, und
///   deaktivierte System-Regeln bleiben deaktiviert.
/// - Abseits des MainActors: Der Rückfill liest den ganzen Bestand in
///   Scheiben und schreibt ggf. viele Buchungen (Kategorien, Umbuchungen).
///   Der Seeder ist deshalb nicht MainActor-gebunden; `seedIfNeeded()` läuft
///   als nonisolated async auf dem globalen Executor, nur die
///   Änderungsmeldung springt auf den MainActor (Regel 24).
struct SystemCatalogSeeder: Sendable {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasCategoryRepository & HasChangeTracker & HasRuleRepository & HasTransactionAnnotationRepository & HasTransactionRepository & HasUserDefaults

    private static let logger = Logger(
        subsystem: "de.klabautter.FinanceTracker",
        category: "SystemCatalogSeeder"
    )

    static let defaultsKey = "systemCatalog.appliedVersion"

    /// Bei neuen Katalog-Einträgen hochzählen: löst Re-Seed + Rückfill aus.
    static let catalogVersion = 14

    let dependencies: Dependencies
    private let defaultsBox: DefaultsBox
    private var defaults: UserDefaults { defaultsBox.defaults }

    /// `UserDefaults` ist laut Dokumentation threadsicher, aber nicht als
    /// `Sendable` markiert. Die Hülle macht das für den Seeder explizit,
    /// der abseits des MainActors läuft.
    private final class DefaultsBox: @unchecked Sendable {
        let defaults: UserDefaults
        init(_ defaults: UserDefaults) { self.defaults = defaults }
    }

    /// Ohne eigene Angabe der Einstellungsbereich der Abhängigkeiten: In
    /// isolierten Läufen (Rauchtest, Demo) bleibt die Katalog-Version so
    /// beim isolierten Store, statt die der echten Installation zu setzen.
    init(dependencies: Dependencies, defaults: UserDefaults? = nil) {
        self.dependencies = dependencies
        self.defaultsBox = DefaultsBox(defaults ?? dependencies.userDefaults)
    }

    func seedIfNeeded() async {
        do {
            let appliedVersion = defaults.integer(forKey: Self.defaultsKey)
            let storedRules = try await dependencies.ruleRepository.rules()
            let catalogTemplate = CategoryRule.defaultCatalog()
            let storedRuleIDs = Set(storedRules.map(\.id))
            let missingStableRules = catalogTemplate.contains { !storedRuleIDs.contains($0.id) }
            // „ruleCount == 0" fängt frische Installationen UND den Fall
            // „Demo-Daten entfernen" (Reset löscht auch Regeln) ab.
            guard appliedVersion < Self.catalogVersion
                    || storedRules.isEmpty
                    || missingStableRules else { return }

            // Nur fehlende Standardkategorien anlegen. Vorhandene bleiben,
            // wie der Nutzer sie hat: Name, Symbol, Farbe und Einordnung
            // einer umbenannten oder verschobenen Kategorie darf ein
            // Katalog-Update nicht zurücksetzen.
            let storedCategoryIDs = Set(try await dependencies.categoryRepository.categories().map(\.id))
            let missingCategories = Category.defaultCatalog().filter { !storedCategoryIDs.contains($0.id) }
            if !missingCategories.isEmpty {
                try await dependencies.categoryRepository.upsert(missingCategories)
            }

            let existingByID = Dictionary(
                uniqueKeysWithValues: storedRules.map { ($0.id, $0) }
            )
            var catalog = catalogTemplate
            for index in catalog.indices {
                if let existing = existingByID[catalog[index].id] {
                    catalog[index].enabled = existing.enabled
                }
            }
            try await dependencies.ruleRepository.upsert(catalog)

            let categories = try await dependencies.categoryRepository.categories()
            let assignedCount = try await backfillUncategorized(with: catalog, categories: categories)
            let transferCount = try await backfillStrongTransferSignals()

            defaults.set(Self.catalogVersion, forKey: Self.defaultsKey)
            await dependencies.changeTracker.markChanged()
            Self.logger.notice("System-Katalog v\(Self.catalogVersion) angewendet, Rückfill-Kategorien: \(assignedCount, privacy: .public), Rückfill-Transfers: \(transferCount, privacy: .public)")
        } catch {
            Self.logger.error("System-Katalog-Seeding fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Kategorie und Typ müssen dieselbe effektive Semantik liefern. Deshalb
    /// werden nur bereits durch eine aktive Regel als „Umbuchungen" erkannte
    /// Buchungen mit einem starken Textsignal zu Transfers. Eine User-Regel,
    /// die eine andere Kategorie gewählt hat, bleibt unangetastet.
    private func backfillStrongTransferSignals() async throws -> Int {
        let all = try await fullTransactions { transaction in
            transaction.categoryID == Category.transfers.id && transaction.kind != .transfer
        }
        let annotations = try await dependencies.transactionAnnotationRepository.annotations(
            transactionIDs: Set(all.map(\.id))
        )
        let manualKindIDs = Set(annotations.compactMap { annotation in
            annotation.manualKindOverride == nil ? nil : annotation.transactionID
        })

        let updates = all.compactMap { transaction -> Transaction? in
            guard transaction.categoryID == Category.transfers.id,
                  !manualKindIDs.contains(transaction.id),
                  TransactionKindInference.hasStrongTransferSignal(
                    rawDescription: transaction.rawDescription,
                    merchantName: transaction.rawMerchantName ?? transaction.effectiveMerchantName
                  ),
                  transaction.kind != .transfer else { return nil }
            var updated = transaction
            updated.kind = .transfer
            updated.updatedAt = Date()
            return updated
        }
        guard !updates.isEmpty else { return 0 }
        try await dependencies.transactionRepository.upsert(updates)
        return updates.count
    }

    /// Rückfill: nur Buchungen OHNE Kategorie, nur positive Regel-Treffer.
    /// User-Regeln schlagen System-Regeln (RuleEngine sortiert origin-first).
    private func backfillUncategorized(
        with catalog: [CategoryRule],
        categories: [Category]
    ) async throws -> Int {
        let userRules = try await dependencies.ruleRepository.rules().filter { $0.origin == .user }
        let allRules = userRules + catalog
        let assignableCategoryIDs = Set(CategoryHierarchy().assignableCategories(in: categories).map(\.id))
        return try await dependencies.transactionRepository.assignCategoriesToUncategorized(
            matching: allRules,
            assignableCategoryIDs: assignableCategoryIDs
        ).count
    }

    /// Umbuchungen betreffen meist wenige Buchungen: Kandidaten über die
    /// leichte Projection finden und nur diese vollständig laden, statt
    /// den ganzen Bestand (100.000 Buchungen: rund 700 MB je Durchgang).
    private func fullTransactions(where isCandidate: (Transaction) -> Bool) async throws -> [Transaction] {
        let repository = dependencies.transactionRepository
        var ids: [UUID] = []
        for try await slice in repository.lightTransactionSlices() {
            ids += slice.lazy.filter(isCandidate).map(\.id)
        }
        var result: [Transaction] = []
        for start in stride(from: 0, to: ids.count, by: 1_000) {
            result += try await repository.transactions(ids: Set(ids[start..<min(start + 1_000, ids.count)]))
        }
        return result
    }
}
