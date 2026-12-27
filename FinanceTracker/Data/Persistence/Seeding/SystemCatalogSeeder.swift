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
///   deaktivierte System-Regeln bleiben deaktiviert. Gelöschte
///   Standardkategorien bleiben gelöscht: Der Seeder merkt sich, welche er
///   schon angelegt hat.
/// - Abseits des MainActors: Der Rückfill liest den ganzen Bestand in
///   Scheiben und schreibt ggf. viele Buchungen (Kategorien, Umbuchungen).
///   Der Seeder ist deshalb nicht MainActor-gebunden; `seedIfNeeded()` läuft
///   als nonisolated async auf dem globalen Executor, nur die
///   Änderungsmeldung springt auf den MainActor (Regel 24).
struct SystemCatalogSeeder: Sendable {
    typealias Dependencies = any HasCategoryRepository & HasChangeTracker & HasImportBatchRepository & HasMerchantRepository & HasRecurringCommitmentRepository & HasRuleRepository & HasTransactionAnnotationRepository & HasTransactionRepository & HasUserDefaults

    private static let logger = Logger(
        subsystem: "de.klabautter.FinanceTracker",
        category: "SystemCatalogSeeder"
    )

    static let defaultsKey = "systemCatalog.appliedVersion"
    /// IDs der Standardkategorien, die dieser Bestand schon einmal hatte.
    static let offeredCategoriesKey = "systemCatalog.offeredCategoryIDs"

    /// Bei neuen Katalog-Einträgen hochzählen: löst Re-Seed + Rückfill aus.
    static let catalogVersion = 15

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
            let storedCategoryIDs = Set(try await dependencies.categoryRepository.categories().map(\.id))

            // Nur neue Standardkategorien anlegen. Vorhandene bleiben, wie der
            // Nutzer sie hat: Name, Symbol, Farbe und Einordnung einer
            // umbenannten oder verschobenen Kategorie darf ein Katalog-Update
            // nicht zurücksetzen. Was der Bestand schon hatte und jetzt fehlt,
            // hat der Nutzer gelöscht.
            let offered = offeredCategoryIDs(stored: storedCategoryIDs, appliedVersion: appliedVersion)
            let defaultCategories = Category.defaultCatalog()
            let newCategories = defaultCategories.filter {
                !storedCategoryIDs.contains($0.id) && !offered.contains($0.id)
            }
            let categoryIDs = storedCategoryIDs.union(newCategories.map(\.id))
            let existingByID = Dictionary(
                uniqueKeysWithValues: storedRules.map { ($0.id, $0) }
            )
            // Mit einer Kategorie verschwinden auch ihre Händler-Regeln.
            var catalog = catalogTemplate.filter { categoryIDs.contains($0.categoryID) }
            guard appliedVersion < Self.catalogVersion
                    || !newCategories.isEmpty
                    || catalog.contains(where: { existingByID[$0.id] == nil }) else {
                rememberOffered(offered)
                return
            }

            if !newCategories.isEmpty {
                try await dependencies.categoryRepository.upsert(newCategories.map { category in
                    var category = category
                    if let parentID = category.parentID, !categoryIDs.contains(parentID) { category.parentID = nil }
                    return category
                })
            }
            rememberOffered(offered.union(defaultCategories.map(\.id)))

            for index in catalog.indices {
                if let existing = existingByID[catalog[index].id] {
                    catalog[index].enabled = existing.enabled
                }
            }
            try await dependencies.ruleRepository.upsert(catalog)

            let repairedCount = try await repairEarlierVersions()
            let categories = try await dependencies.categoryRepository.categories()
            let assignedCount = try await backfillUncategorized(with: catalog, categories: categories)
            let transferCount = try await backfillStrongTransferSignals()

            defaults.set(Self.catalogVersion, forKey: Self.defaultsKey)
            await dependencies.changeTracker.markChanged()
            Self.logger.notice("System-Katalog v\(Self.catalogVersion) angewendet, Rückfill-Kategorien: \(assignedCount, privacy: .public), Rückfill-Transfers: \(transferCount, privacy: .public), Korrekturen: \(repairedCount, privacy: .public)")
        } catch {
            Self.logger.error("System-Katalog-Seeding fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func offeredCategoryIDs(stored: Set<Category.ID>, appliedVersion: Int) -> Set<Category.ID> {
        // Leerer Bestand: erster Start oder alle Daten gelöscht.
        guard !stored.isEmpty else { return [] }
        if let known = defaults.stringArray(forKey: Self.offeredCategoriesKey) {
            return Set(known.compactMap(UUID.init(uuidString:)))
        }
        // Bis 0.9.2 nicht gemerkt. Mit Katalog v15 waren alle heutigen
        // Standardkategorien angelegt, davor ist es unbekannt.
        return appliedVersion >= 15 ? Set(Category.defaultCatalog().map(\.id)) : []
    }

    private func rememberOffered(_ ids: Set<Category.ID>) {
        let texts = ids.map(\.uuidString).sorted()
        guard defaults.stringArray(forKey: Self.offeredCategoriesKey) != texts else { return }
        defaults.set(texts, forKey: Self.offeredCategoriesKey)
    }

    /// Standardkategorien, die im heutigen Bestand gelöscht sind. Gehören in
    /// ein Backup: Sonst legte der nächste Start sie nach dem
    /// Wiederherstellen wieder an.
    static func deletedDefaultCategoryIDs(stored: [Category], defaults: UserDefaults) -> [Category.ID] {
        let storedIDs = Set(stored.map(\.id))
        let offered = Set(defaults.stringArray(forKey: offeredCategoriesKey) ?? [])
        return Category.defaultCatalog().map(\.id)
            .filter { offered.contains($0.uuidString) && !storedIDs.contains($0) }
    }

    /// Übernimmt nach einer Wiederherstellung, was das Backup über den
    /// Katalog weiß. Standardkategorien, die es nicht kennt, sind neu.
    func adoptCatalog(of backup: FinanceTrackerBackup) {
        rememberOffered(Set(backup.categories.map(\.id))
            .union(backup.deletedDefaultCategoryIDs)
            .intersection(Category.defaultCatalog().map(\.id)))
    }

    /// Ein Backup einer früheren Version bringt auch deren Fehler zurück. Den
    /// Katalog selbst lässt die Wiederherstellung, wie das Backup ihn hat.
    func repairRestoredData() async {
        do {
            guard try await repairEarlierVersions() > 0 else { return }
            await dependencies.changeTracker.markChanged()
        } catch {
            Self.logger.error("Korrekturen nach der Wiederherstellung fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Ändert nichts an Daten, die schon in Ordnung sind.
    private func repairEarlierVersions() async throws -> Int {
        let separated = try await separateMergedPharmacies()
        let rounded = try await roundSpreadsheetAmounts()
        return try await separated + rounded + storeDefaultCategoryNamesInGerman()
    }

    /// Bis 0.9.2 schrieb ein englisches Gerät beim Bearbeiten einer
    /// Standardkategorie ihren englischen Anzeigenamen in die Datenbank.
    private func storeDefaultCategoryNamesInGerman() async throws -> Int {
        let updates = try await dependencies.categoryRepository.categories().compactMap { stored in
            var category = stored
            category.name = stored.storedName
            return category == stored ? nil : category
        }
        guard !updates.isEmpty else { return 0 }
        try await dependencies.categoryRepository.upsert(updates)
        return updates.count
    }

    /// Bis Katalog v14 übernahm der Import Beträge aus Tabellen samt dem Rest
    /// der binären Speicherung („43.270000000000003"). Sie glichen dann
    /// keinem Betrag aus einer anderen Quelle.
    private func roundSpreadsheetAmounts() async throws -> Int {
        let now = Date()
        let spreadsheetBatchIDs = Set(try await dependencies.importBatchRepository.batches()
            .filter { $0.fileName.flatMap(ImportFileFormat.init(fileName:)) == .spreadsheet }
            .map(\.id))
        let updates = try await fullTransactions { SpreadsheetNumber.rounded($0.amount.amount) != $0.amount.amount }
            .filter { $0.importBatchID.map(spreadsheetBatchIDs.contains) == true }
            .map { transaction in
                var transaction = transaction
                transaction.amount = Money(
                    amount: SpreadsheetNumber.rounded(transaction.amount.amount), currency: transaction.amount.currency
                )
                transaction.updatedAt = now
                return transaction
            }
        guard !updates.isEmpty else { return 0 }
        try await dependencies.transactionRepository.upsert(updates)
        return updates.count
    }

    /// Bis Katalog v14 stand jede Buchung mit dem Wort „Apotheke" unter dem
    /// Händler „Shop Apotheke". Der Banktext nennt die richtige Apotheke, er
    /// wird hier wie beim Import neu aufgelöst. Unverändert bleiben Buchungen,
    /// deren Text nur „Apotheke" sagt, und Händler, an denen eine Regel des
    /// Nutzers oder ein Zahlungsplan hängt: Dort entschiede die App, welche
    /// Apotheke gemeint war.
    private func separateMergedPharmacies() async throws -> Int {
        let userRules = try await dependencies.ruleRepository.rules().filter { $0.origin == .user }
        let mergedName = "Shop Apotheke"
        let mergedKey = CategoryRuleEngine.normalizedKey(mergedName)
        let genericKey = "APOTHEKE"
        let normalizer = MerchantNormalizer()

        func namesMergedMerchant(_ text: String) -> Bool {
            CategoryRuleEngine.containsTokenSequence(CategoryRuleEngine.normalizedKey(text), mergedKey)
        }

        let planKeys = Set(try await dependencies.recurringCommitmentRepository.commitments()
            .compactMap(\.matchingMerchantKey)
            .map(CategoryRuleEngine.normalizedKey))
        let compiledRules = CategoryRuleEngine().compile(userRules)
        func isUsedByUser(_ merchant: Merchant) -> Bool {
            if planKeys.contains(mergedKey) || planKeys.contains(CategoryRuleEngine.normalizedKey(merchant.id.uuidString)) {
                return true
            }
            var booking = Transaction(accountID: UUID(), source: .manual, amount: Money(amount: -1, currency: .eur))
            booking.merchantID = merchant.id
            booking.merchantDisplayName = mergedName
            let ruleBefore = compiledRules.firstMatch(for: booking)?.id
            booking.merchantID = nil
            booking.merchantDisplayName = genericKey
            return ruleBefore != compiledRules.firstMatch(for: booking)?.id
        }

        let merchants = try await dependencies.merchantRepository.merchants()
        // Jeder andere Banktext steht beim Händler als Alias: ohne solche
        // Aliasse ist nichts zu trennen.
        let merged = merchants.filter { merchant in
            merchant.displayName == mergedName
                && !merchant.aliases.allSatisfy(namesMergedMerchant)
                && !isUsedByUser(merchant)
        }
        guard !merged.isEmpty else { return 0 }

        let cleaned = merged.map { merchant in
            var merchant = merchant
            merchant.aliases.removeAll { !namesMergedMerchant($0) }
            return merchant
        }
        var index = MerchantKeyIndex(merchants)
        for merchant in cleaned { index.upsert(merchant) }

        let mergedIDs = Set(merged.map(\.id))
        let bookings = try await fullTransactions { transaction in
            transaction.merchantDisplayName == mergedName && transaction.merchantID.map(mergedIDs.contains) == true
        }
        let separable = bookings.compactMap { booking -> (booking: Transaction, bankText: String)? in
            guard let bankText = PaymentIntermediaryResolver.underlyingMerchant(
                rawMerchantName: booking.rawMerchantName, rawDescription: booking.rawDescription
            ) ?? booking.rawMerchantName ?? booking.rawDescription,
                CategoryRuleEngine.containsTokenSequence(CategoryRuleEngine.normalizedKey(bankText), genericKey),
                !namesMergedMerchant(bankText),
                let name = normalizer.canonicalDisplayName(from: bankText),
                CategoryRuleEngine.normalizedKey(name) != genericKey else { return nil }
            return (booking, bankText)
        }

        var separatedMerchants: [Merchant.ID: Merchant] = [:]
        var updates: [Transaction] = []
        // Kürzere Texte zuerst: „Löwen Apotheke" vor „Löwen Apotheke Wien",
        // damit beide denselben Händler bekommen.
        for (booking, bankText) in separable.sorted(by: { ($0.bankText.count, $0.bankText) < ($1.bankText.count, $1.bankText) }) {
            let resolution = normalizer.resolve(rawDescriptor: bankText, index: index)
            if let merchant = resolution.merchantToUpsert {
                separatedMerchants[merchant.id] = merchant
                index.upsert(merchant)
            }
            var updated = booking
            updated.merchantID = resolution.merchantID
            updated.merchantDisplayName = resolution.displayName
            updated.updatedAt = Date()
            updates.append(updated)
        }
        try await dependencies.merchantRepository.upsert(Array(separatedMerchants.values))
        try await dependencies.transactionRepository.upsert(updates)
        // Zuletzt: Die Aliasse sind das Merkmal, an dem ein unterbrochener
        // Lauf beim nächsten Start weitermacht.
        try await dependencies.merchantRepository.upsert(cleaned)
        return updates.count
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
        ).assignedIDs.count
    }

    /// Korrekturen betreffen meist wenige Buchungen: Kandidaten über die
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
