import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

@Suite("SchemaVersioning")
struct SchemaVersioningTests {
    @Test("Migrationsplan umfasst V13–V17 in korrekter Reihenfolge")
    func planCoversAllVersions() {
        #expect(FinanceTrackerMigrationPlan.schemas.map { $0.versionIdentifier } == (13...17).map { Schema.Version($0, 0, 0) })
        #expect(FinanceTrackerMigrationPlan.stages.count == 4)
        // V15 = Konto-Einstellungen (Sidecar): „Nicht zum Gesamtstand zählen".
        #expect(FinanceTrackerSchemaV15.models.contains { $0 == SDAccountSettingsEntity.self })
        #expect(!FinanceTrackerSchemaV14.models.contains { $0 == SDAccountSettingsEntity.self })
        // V16 = Anzeige-Einstellung je Konto (Sidecar): „In der Kontenliste ausblenden".
        #expect(FinanceTrackerSchemaV16.models.contains { $0 == SDAccountVisibilityEntity.self })
        #expect(!FinanceTrackerSchemaV15.models.contains { $0 == SDAccountVisibilityEntity.self })
    }

    @Test("Migration: V13-Store wird bis zur aktuellen Version migriert und bewahrt alle Finanzdaten")
    func migrationPreservesFinanceData() throws {
        let oldAccountID = UUID()
        let oldCategoryID = UUID()

        // 1. Alten Store im V13-Schema erzeugen und mit Daten füllen
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("schema-migration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let storeURL = directory.appendingPathComponent("migration-test.store")

        defer { try? FileManager.default.removeItem(at: directory) }

        do {
            let configuration = ModelConfiguration(url: storeURL, cloudKitDatabase: .none)
            let oldContainer = try ModelContainer(
                for: Schema(FinanceTrackerSchemaV13.models),
                configurations: [configuration]
            )
            let oldContext = ModelContext(oldContainer)

            oldContext.insert(SDAccountEntity(
                id: oldAccountID, connectionID: nil, institutionID: nil, name: "Girokonto Alt",
                typeRaw: AccountType.checking.rawValue, currencyRaw: "EUR",
                maskedIdentifier: nil, ibanLast4: nil, providerAccountID: nil,
                sourceRaw: AccountSource.demo.rawValue, isActive: true
            ))
            oldContext.insert(SDCategoryEntity(
                id: oldCategoryID, name: "Lebensmittel",
                systemIconName: "cart", colorTokenRaw: nil, parentID: nil
            ))
            try oldContext.save()
        }

        // 2. Store mit vollem Migrationsplan öffnen (V13 → V17)
        let migratedStore = try SwiftDataStore(url: storeURL)
        let context = ModelContext(migratedStore.container)

        let accounts = try context.fetch(FetchDescriptor<SDAccountEntity>())
        #expect(accounts.count == 1)
        #expect(accounts.first?.id == oldAccountID)
        #expect(accounts.first?.name == "Girokonto Alt")

        let categories = try context.fetch(FetchDescriptor<SDCategoryEntity>())
        #expect(categories.count == 1)
        #expect(categories.first?.id == oldCategoryID)

        // 3. Später ergänzte Tabelle (V16) ist nach der Migration schreibbar
        context.insert(SDAccountVisibilityEntity(accountID: oldAccountID, hiddenInList: true))
        try context.save()

        let visibility = try context.fetch(FetchDescriptor<SDAccountVisibilityEntity>())
        #expect(visibility.count == 1)
        #expect(visibility.first?.accountID == oldAccountID)
    }
}
