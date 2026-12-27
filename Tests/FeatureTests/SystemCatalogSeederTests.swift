import Foundation
import Testing

@testable import FinanceTracker

/// MacUX-Automatisierung: System-Katalog (Standardkategorien + Händler-
/// Regeln) für jede Installation, idempotentes Seeding, einmaliger
/// Rückfill offener Buchungen, User-Regeln und -Entscheidungen gewinnen.
@MainActor
@Suite("SystemCatalogSeeder")
struct SystemCatalogSeederTests {
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "SystemCatalogSeederTests-\(UUID().uuidString)")!
    }

    private func insertTransaction(
        _ dependencies: AppDependencies,
        accountID: UUID,
        merchant: String,
        categoryID: UUID? = nil
    ) async throws -> Transaction {
        var txn = Transaction(
            id: UUID(),
            accountID: accountID,
            source: .openBanking,
            externalID: "cat-\(UUID().uuidString)",
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -Decimal(10), currency: .eur),
            bookedAt: Date(),
            rawDescription: "\(merchant) Zahlung",
            rawMerchantName: merchant,
            merchantDisplayName: merchant
        )
        txn.categoryID = categoryID
        try await dependencies.transactionRepository.upsert([txn])
        return txn
    }

    private func makeAccount(_ dependencies: AppDependencies) async throws -> Account {
        try await dependencies.accountRepository.upsert([
            Account(name: "Giro", type: .checking, currency: .eur, source: .openBanking)
        ])
        return try #require(await dependencies.accountRepository.accounts().first)
    }

    @Test("Katalog wird geseedet, Rückfill kategorisiert nur offene positive Treffer")
    func seedBackfillsUncategorizedOnly() async throws {
        let dependencies = try AppDependencies.inMemory()
        let defaults = makeDefaults()
        let account = try await makeAccount(dependencies)

        let rewe = try await insertTransaction(dependencies, accountID: account.id, merchant: "REWE MARKT 1234")
        let mystery = try await insertTransaction(dependencies, accountID: account.id, merchant: "Mystery Shop 42")
        let ownCategory = Category(name: "Eigen", systemIconName: "tag")
        try await dependencies.categoryRepository.upsert([ownCategory])
        let alreadyCategorized = try await insertTransaction(
            dependencies, accountID: account.id, merchant: "REWE MARKT 1234", categoryID: ownCategory.id
        )

        await SystemCatalogSeeder(dependencies: dependencies, defaults: defaults).seedIfNeeded()

        #expect(try await dependencies.categoryRepository.categories().count >= Category.defaultCatalog().count)
        #expect(try await dependencies.ruleRepository.rules().count >= CategoryRule.defaultCatalog().count)
        #expect(defaults.integer(forKey: SystemCatalogSeeder.defaultsKey) == SystemCatalogSeeder.catalogVersion)

        let stored = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        let storedByID = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0) })
        let groceriesID = Category.groceries.id
        #expect(storedByID[rewe.id]?.categoryID == groceriesID, "REWE wird per System-Regel kategorisiert")
        #expect(storedByID[mystery.id]?.categoryID == nil, "Kein Treffer → kein stiller Fallback")
        #expect(storedByID[alreadyCategorized.id]?.categoryID == ownCategory.id, "Bestehende Kategorie bleibt")
    }

    @Test("Rückfill normalisiert sichere Eigenüberträge, User-Kategorie gewinnt")
    func backfillStrongTransfersWithoutOverridingUserCategory() async throws {
        let dependencies = try AppDependencies.inMemory()
        let defaults = makeDefaults()
        let account = try await makeAccount(dependencies)

        let savings = Transaction(
            id: UUID(),
            accountID: account.id,
            source: .openBanking,
            externalID: "transfer-savings",
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -400, currency: .eur),
            bookedAt: Date(),
            rawDescription: "Sparrate 08/2026",
            rawMerchantName: "Eigenes Tagesgeld",
            merchantDisplayName: "Eigenes Tagesgeld"
        )
        let customCategory = Category(name: "Eigene Entscheidung", systemIconName: "person.crop.circle")
        try await dependencies.categoryRepository.upsert([customCategory])
        var userClassified = Transaction(
            id: UUID(),
            accountID: account.id,
            source: .openBanking,
            externalID: "transfer-user-choice",
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -650, currency: .eur),
            bookedAt: Date(),
            rawDescription: "Umbuchung Urlaub",
            rawMerchantName: "Eigenes Girokonto",
            merchantDisplayName: "Eigenes Girokonto"
        )
        userClassified.categoryID = customCategory.id
        try await dependencies.transactionRepository.upsert([savings, userClassified])

        await SystemCatalogSeeder(dependencies: dependencies, defaults: defaults).seedIfNeeded()

        let storedSavings = try #require(await dependencies.transactionRepository.transaction(id: savings.id))
        #expect(storedSavings.categoryID == Category.transfers.id)
        #expect(storedSavings.kind == .transfer)

        let storedUserChoice = try #require(await dependencies.transactionRepository.transaction(id: userClassified.id))
        #expect(storedUserChoice.categoryID == customCategory.id)
        #expect(storedUserChoice.kind == .purchase)
    }

    @Test("Katalog-Update lässt umbenannte und verschobene Standardkategorien unangetastet")
    func catalogUpdateKeepsUserEditsToBuiltInCategories() async throws {
        let dependencies = try AppDependencies.inMemory()
        let defaults = makeDefaults()
        await SystemCatalogSeeder(dependencies: dependencies, defaults: defaults).seedIfNeeded()

        let catalog = FinanceTracker.Category.defaultCatalog()
        let child = try #require(catalog.first { $0.parentID != nil })
        let ownParent = FinanceTracker.Category(name: "Mein Bereich", systemIconName: "tag")
        var edited = try #require(await dependencies.categoryRepository.categories().first { $0.id == child.id })
        edited.name = "Umbenannt"
        edited.systemIconName = "star"
        edited.parentID = ownParent.id
        try await dependencies.categoryRepository.upsert([ownParent, edited])

        // Neue Katalog-Version: alles läuft erneut.
        defaults.set(SystemCatalogSeeder.catalogVersion - 1, forKey: SystemCatalogSeeder.defaultsKey)
        await SystemCatalogSeeder(dependencies: dependencies, defaults: defaults).seedIfNeeded()

        let categories = try await dependencies.categoryRepository.categories()
        let after = try #require(categories.first { $0.id == child.id })
        #expect(after.name == "Umbenannt")
        #expect(after.systemIconName == "star")
        #expect(after.parentID == ownParent.id)
        #expect(categories.contains { $0.id == ownParent.id })
        #expect(defaults.integer(forKey: SystemCatalogSeeder.defaultsKey) == SystemCatalogSeeder.catalogVersion)
        // Fehlende Standardkategorien legt das Update weiterhin an.
        #expect(Set(catalog.map(\.id)).isSubset(of: Set(categories.map(\.id))))
    }

    /// Bestand, wie ihn Katalog v14 hinterlassen hat: alles „Shop Apotheke".
    private func seedMergedPharmacies(_ dependencies: AppDependencies) async throws -> (merged: Merchant, bookings: [String: UUID]) {
        let account = try await makeAccount(dependencies)
        let texts = ["Shop Apotheke Europe", "GASOMETER APOTHEKE", "Löwen Apotheke", "Löwen Apotheke Wien 12", "APOTHEKE 4711"]
        let merged = Merchant(displayName: "Shop Apotheke", aliases: texts)
        try await dependencies.merchantRepository.upsert([merged])
        var bookings: [String: UUID] = [:]
        for text in texts {
            var booking = try await insertTransaction(
                dependencies, accountID: account.id, merchant: text, categoryID: Category.health.id
            )
            booking.merchantID = merged.id
            booking.merchantDisplayName = merged.displayName
            try await dependencies.transactionRepository.upsert([booking])
            bookings[text] = booking.id
        }
        return (merged, bookings)
    }

    @Test("Zusammengelegte Apotheken werden nach dem Banktext getrennt")
    func separatesMergedPharmacies() async throws {
        let dependencies = try AppDependencies.inMemory()
        let (merged, bookings) = try await seedMergedPharmacies(dependencies)

        await SystemCatalogSeeder(dependencies: dependencies, defaults: makeDefaults()).seedIfNeeded()

        func stored(_ text: String) async throws -> Transaction {
            let id = try #require(bookings[text])
            return try #require(await dependencies.transactionRepository.transaction(id: id))
        }
        #expect(try await stored("GASOMETER APOTHEKE").merchantDisplayName == "GASOMETER APOTHEKE")
        #expect(try await stored("GASOMETER APOTHEKE").categoryID == Category.health.id)
        let lion = try await stored("Löwen Apotheke")
        #expect(lion.merchantDisplayName == "Löwen Apotheke")
        #expect(try await stored("Löwen Apotheke Wien 12").merchantID == lion.merchantID)
        // Der echte Händler und der Text ohne Namen bleiben.
        #expect(try await stored("Shop Apotheke Europe").merchantID == merged.id)
        #expect(try await stored("APOTHEKE 4711").merchantID == merged.id)

        let merchants = try await dependencies.merchantRepository.merchants()
        #expect(merchants.first { $0.id == merged.id }?.aliases == ["Shop Apotheke Europe"])
        // Der nächste Import findet den getrennten Händler.
        let next = MerchantNormalizer().resolve(rawDescriptor: "GASOMETER APOTHEKE", index: MerchantKeyIndex(merchants))
        let gasometer = try await stored("GASOMETER APOTHEKE")
        #expect(next.merchantID == gasometer.merchantID)
    }

    @Test("Hängt eine Nutzerregel oder ein Zahlungsplan am Händler, bleibt er zusammen", arguments: [true, false])
    func keepsPharmaciesUsedByUser(hasRule: Bool) async throws {
        let dependencies = try AppDependencies.inMemory()
        let (merged, _) = try await seedMergedPharmacies(dependencies)
        if hasRule {
            try await dependencies.ruleRepository.upsert([
                CategoryRule(priority: 1, condition: .merchantIDEquals(merged.id), categoryID: Category.health.id)
            ])
        } else {
            try await dependencies.recurringCommitmentRepository.upsert([
                RecurringCommitment(name: "Apotheke", merchantKey: merged.id.uuidString, expectedAmount: 10)
            ])
        }

        await SystemCatalogSeeder(dependencies: dependencies, defaults: makeDefaults()).seedIfNeeded()

        let stored = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(stored.allSatisfy { $0.merchantID == merged.id })
        #expect(try await dependencies.merchantRepository.merchants() == [merged])
    }

    @Test("User-Regel schlägt System-Katalog")
    func userRuleWinsOverSystemCatalog() async throws {
        let dependencies = try AppDependencies.inMemory()
        let defaults = makeDefaults()
        let account = try await makeAccount(dependencies)

        let restaurantsID = Category.restaurants.id
        try await dependencies.ruleRepository.upsert([
            CategoryRule(
                priority: 1,
                condition: .merchantContains("REWE"),
                categoryID: restaurantsID,
                origin: .user
            )
        ])
        let rewe = try await insertTransaction(dependencies, accountID: account.id, merchant: "REWE MARKT 1234")

        await SystemCatalogSeeder(dependencies: dependencies, defaults: defaults).seedIfNeeded()

        let stored = try #require(await dependencies.transactionRepository.transaction(id: rewe.id))
        #expect(stored.categoryID == restaurantsID)
    }

    @Test("Deaktivierte System-Regel bleibt deaktiviert")
    func disabledSystemRuleStaysDisabled() async throws {
        let dependencies = try AppDependencies.inMemory()
        let defaults = makeDefaults()
        let account = try await makeAccount(dependencies)

        // Deaktivierung VOR dem ersten Seed, der Seeder übernimmt den
        // `enabled`-Zustand beim Idempotenz-Upsert.
        let reweRule = try #require(
            CategoryRule.defaultCatalog().first { $0.condition == .merchantContains("REWE") }
        )
        var disabled = reweRule
        disabled.enabled = false
        try await dependencies.ruleRepository.upsert([disabled])

        let rewe = try await insertTransaction(dependencies, accountID: account.id, merchant: "REWE MARKT 1234")

        await SystemCatalogSeeder(dependencies: dependencies, defaults: defaults).seedIfNeeded()

        let storedRule = try #require(await dependencies.ruleRepository.rules().first { $0.id == reweRule.id })
        #expect(storedRule.enabled == false)

        let storedTxn = try #require(await dependencies.transactionRepository.transaction(id: rewe.id))
        #expect(storedTxn.categoryID == nil, "Deaktivierte Regel kategorisiert nicht")

        // Versions-Bump simulieren → Re-Seed überschreibt `enabled` NICHT.
        defaults.set(0, forKey: SystemCatalogSeeder.defaultsKey)
        await SystemCatalogSeeder(dependencies: dependencies, defaults: defaults).seedIfNeeded()

        let reSeededRule = try #require(await dependencies.ruleRepository.rules().first { $0.id == reweRule.id })
        #expect(reSeededRule.enabled == false)
        let reSeededTxn = try #require(await dependencies.transactionRepository.transaction(id: rewe.id))
        #expect(reSeededTxn.categoryID == nil)
    }

    @Test("Nach Reset (leere Regeln) wird der Katalog neu geseedet")
    func reseedAfterWipe() async throws {
        let dependencies = try AppDependencies.inMemory()
        let defaults = makeDefaults()

        await SystemCatalogSeeder(dependencies: dependencies, defaults: defaults).seedIfNeeded()
        try await LocalDataResetService(dependencies: dependencies).wipe()
        #expect(try await dependencies.ruleRepository.rules().isEmpty)

        await SystemCatalogSeeder(dependencies: dependencies, defaults: defaults).seedIfNeeded()
        #expect(try await dependencies.ruleRepository.rules().count >= CategoryRule.defaultCatalog().count)
        #expect(try await dependencies.categoryRepository.categories().count >= Category.defaultCatalog().count)
    }

    @Test("Aktuelle Version repariert fehlende stabile Regeln und signalisiert die Änderung")
    func repairsMissingStableRuleAtCurrentVersion() async throws {
        let dependencies = try AppDependencies.inMemory()
        let defaults = makeDefaults()
        let seeder = SystemCatalogSeeder(dependencies: dependencies, defaults: defaults)
        await seeder.seedIfNeeded()
        let missingRule = try #require(await dependencies.ruleRepository.rules().first { $0.origin == .system })
        try await dependencies.ruleRepository.delete(id: missingRule.id)
        defaults.set(SystemCatalogSeeder.catalogVersion, forKey: SystemCatalogSeeder.defaultsKey)
        let revisionBefore = dependencies.changeTracker.revision

        await seeder.seedIfNeeded()

        #expect(try await dependencies.ruleRepository.rule(id: missingRule.id) != nil)
        #expect(dependencies.changeTracker.revision == revisionBefore + 1)
    }
}

/// Stabilität der System-Regel-IDs: Voraussetzung für idempotente Upsserts.
@Suite("SystemCatalogStableIDs")
struct SystemCatalogStableIDsTests {
    @Test("IDs sind über Aufrufe stabil und kollisionsfrei")
    func idsAreStableAndUnique() {
        let first = CategoryRule.defaultCatalog()
        let second = CategoryRule.defaultCatalog()
        #expect(first.map(\.id) == second.map(\.id))
        #expect(Set(first.map(\.id)).count == first.count)
    }

    private func deleteDefaultCategory(_ dependencies: AppDependencies) async throws -> FinanceTracker.Category.ID {
        let id = Category.restaurants.id
        try await dependencies.categoryRepository.delete(id: id, reassignTo: nil)
        return id
    }

    private func hasCategory(_ id: UUID, _ dependencies: AppDependencies) async throws -> (category: Bool, rules: Bool) {
        (
            try await dependencies.categoryRepository.categories().contains { $0.id == id },
            try await dependencies.ruleRepository.rules().contains { $0.categoryID == id }
        )
    }

    @Test("Gelöschte Standardkategorie bleibt gelöscht, auch nach einem Katalog-Update", arguments: [true, false])
    func deletedDefaultCategoryStaysDeleted(updatedFromOlderApp: Bool) async throws {
        let dependencies = try AppDependencies.inMemory()
        let defaults = dependencies.userDefaults
        let seeder = SystemCatalogSeeder(dependencies: dependencies)
        await seeder.seedIfNeeded()
        let id = try await deleteDefaultCategory(dependencies)
        // Bis 0.9.2 stand nur die Katalog-Version in den Einstellungen.
        if updatedFromOlderApp { defaults.removeObject(forKey: SystemCatalogSeeder.offeredCategoriesKey) }

        await seeder.seedIfNeeded()
        #expect(try await hasCategory(id, dependencies) == (false, false))

        defaults.set(SystemCatalogSeeder.catalogVersion - 1, forKey: SystemCatalogSeeder.defaultsKey)
        await seeder.seedIfNeeded()
        #expect(try await hasCategory(id, dependencies) == (false, false))
    }

    @Test("Eine neue Standardkategorie kommt mit dem Katalog-Update dazu")
    func newDefaultCategoryIsAdded() async throws {
        let dependencies = try AppDependencies.inMemory()
        let defaults = dependencies.userDefaults
        let seeder = SystemCatalogSeeder(dependencies: dependencies)
        await seeder.seedIfNeeded()
        let id = try await deleteDefaultCategory(dependencies)
        // So sieht ein Bestand aus, der diese Kategorie noch nie hatte.
        let offered = try #require(defaults.stringArray(forKey: SystemCatalogSeeder.offeredCategoriesKey))
        defaults.set(offered.filter { $0 != id.uuidString }, forKey: SystemCatalogSeeder.offeredCategoriesKey)

        await seeder.seedIfNeeded()
        #expect(try await hasCategory(id, dependencies) == (true, true))
    }

    @Test("Backup merkt sich gelöschte Standardkategorien; ohne diese Angabe gelten fehlende als neu")
    func restoredBackupKeepsDeletion() async throws {
        let dependencies = try AppDependencies.inMemory()
        let seeder = SystemCatalogSeeder(dependencies: dependencies)
        await seeder.seedIfNeeded()
        let id = try await deleteDefaultCategory(dependencies)
        let data = try BackupService.encode(await BackupService.makeBackup(dependencies: dependencies))
        let backup = try BackupService.decode(data)
        #expect(backup.deletedDefaultCategoryIDs == [id])

        dependencies.userDefaults.removeObject(forKey: SystemCatalogSeeder.offeredCategoriesKey)
        seeder.adoptCatalog(of: backup)
        await seeder.seedIfNeeded()
        #expect(try await hasCategory(id, dependencies) == (false, false))

        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["deletedDefaultCategoryIDs"] = nil
        seeder.adoptCatalog(of: try BackupService.decode(JSONSerialization.data(withJSONObject: json)))
        await seeder.seedIfNeeded()
        #expect(try await hasCategory(id, dependencies) == (true, true))
    }
}
