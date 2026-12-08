import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

// Relay und Geräte-Transport sind bewusst Kopien der privaten Helfer aus
// `CloudSyncPipelineTests.swift`, damit diese Datei unabhängig bleibt.

/// Private CloudKit-Datenbank im Speicher; sieht nur verschlüsselte Datensätze.
private actor ConvergenceRelay {
    private var records: [SyncRecordID: EncryptedSyncRecord] = [:]
    private var tombstones: [SyncRecordID: Date] = [:]

    var recordIDs: Set<SyncRecordID> { Set(records.keys) }

    func fetch(excluding alreadySeen: inout [SyncRecordID: Date]) -> CloudSyncFetchResult {
        var saves: [EncryptedSyncRecord] = []
        var deletions: [SyncRecordID] = []
        for (id, record) in records where alreadySeen[id] != record.modifiedAt {
            saves.append(record)
            alreadySeen[id] = record.modifiedAt
        }
        for (id, deletedAt) in tombstones where alreadySeen[id] != deletedAt {
            deletions.append(id)
            alreadySeen[id] = deletedAt
        }
        return CloudSyncFetchResult(savedRecords: saves, deletedRecordIDs: deletions)
    }

    func push(
        saves: [EncryptedSyncRecord],
        deletions: [SyncRecordID],
        alreadySeen: inout [SyncRecordID: Date]
    ) -> CloudSyncPushResult {
        var savedIDs: [SyncRecordID] = []
        var deletedIDs: [SyncRecordID] = []
        var conflicts: [EncryptedSyncRecord] = []
        for record in saves {
            if let existing = records[record.recordID],
               let seen = alreadySeen[record.recordID],
               existing.modifiedAt != seen {
                conflicts.append(existing)
                alreadySeen[record.recordID] = existing.modifiedAt
                continue
            }
            records[record.recordID] = record
            tombstones.removeValue(forKey: record.recordID)
            alreadySeen[record.recordID] = record.modifiedAt
            savedIDs.append(record.recordID)
        }
        let now = Date()
        for id in deletions {
            records.removeValue(forKey: id)
            tombstones[id] = now
            alreadySeen[id] = now
            deletedIDs.append(id)
        }
        return CloudSyncPushResult(savedRecordIDs: savedIDs, deletedRecordIDs: deletedIDs, serverConflicts: conflicts)
    }
}

private actor ConvergenceDeviceTransport: CloudSyncTransporting {
    private let relay: ConvergenceRelay
    private var seenByDevice: [SyncRecordID: Date] = [:]

    init(relay: ConvergenceRelay) {
        self.relay = relay
    }

    func checkAvailability() async -> CloudSyncAvailability { .available }

    func fetchChanges() async throws -> CloudSyncFetchResult {
        var seen = seenByDevice
        let result = await relay.fetch(excluding: &seen)
        seenByDevice = seen
        return result
    }

    func push(saves: [EncryptedSyncRecord], deletions: [SyncRecordID]) async throws -> CloudSyncPushResult {
        var seen = seenByDevice
        let result = await relay.push(saves: saves, deletions: deletions, alreadySeen: &seen)
        seenByDevice = seen
        return result
    }

    func stop() async {}
}

private struct ConvergenceDevice {
    let store: SwiftDataStore
    let dependencies: AppDependencies
    let engine: CloudSyncEngine
    let attachmentsDir: URL
}

@MainActor
@Suite("Prio5SyncConvergence")
struct Prio5SyncConvergenceTests {
    private let calendar = Calendar(identifier: .gregorian)

    private func makeDevice(relay: ConvergenceRelay, keyStore: InMemorySyncKeyStore) throws -> ConvergenceDevice {
        let store = try SwiftDataStore(inMemory: true)
        let attachmentsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ft-prio5-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
        let transport = ConvergenceDeviceTransport(relay: relay)
        let stateStore = SyncStateStore.inMemory()
        let coordinator = CloudSyncCoordinator(stateStore: stateStore, keyStore: keyStore, transport: transport)
        let dependencies = AppDependencies.make(
            container: store.container,
            baseCurrency: .eur,
            preferences: InMemoryAppPreferences(),
            cloudSyncCoordinator: coordinator
        )
        let engine = CloudSyncEngine(
            dependencies: dependencies,
            stateStore: stateStore,
            keyStore: keyStore,
            transport: transport,
            attachmentsDirectoryURL: attachmentsDir
        )
        return ConvergenceDevice(store: store, dependencies: dependencies, engine: engine, attachmentsDir: attachmentsDir)
    }

    private func cleanUp(_ devices: ConvergenceDevice...) {
        for device in devices {
            try? FileManager.default.removeItem(at: device.attachmentsDir)
        }
    }

    /// Synchronisiert abwechselnd, bis eine komplette Runde auf beiden
    /// Geräten nichts mehr bewegt; schlägt fehl, wenn das nicht konvergiert.
    private func syncUntilQuiet(_ a: ConvergenceDevice, _ b: ConvergenceDevice, maxRounds: Int = 4) async throws {
        for _ in 0..<maxRounds {
            let first = try await a.engine.synchronize()
            let second = try await b.engine.synchronize()
            if first == SyncSummary(), second == SyncSummary() { return }
        }
        Issue.record("Sync konvergiert nicht innerhalb von \(maxRounds) Runden")
    }

    private func expectQuietRound(_ a: ConvergenceDevice, _ b: ConvergenceDevice) async throws {
        let first = try await a.engine.synchronize()
        let second = try await b.engine.synchronize()
        #expect(first == SyncSummary())
        #expect(second == SyncSummary())
    }

    private func referenced(_ merchantID: UUID, on device: ConvergenceDevice) async throws -> Bool {
        let transactions = try await device.dependencies.transactionRepository.transactions(matching: TransactionQuery())
        return transactions.contains { $0.merchantID == merchantID }
    }

    /// Keine Transaktion auf dem Gerät verweist auf einen Händler, den es nicht gibt.
    private func expectNoDanglingMerchantReference(on device: ConvergenceDevice, _ label: String) async throws {
        let merchantIDs = Set(try await device.dependencies.merchantRepository.merchants().map(\.id))
        let transactions = try await device.dependencies.transactionRepository.transactions(matching: TransactionQuery())
        for transaction in transactions {
            if let merchantID = transaction.merchantID {
                #expect(merchantIDs.contains(merchantID), "\(label): Transaktion verweist auf fehlenden Händler")
            }
        }
        for rule in try await device.dependencies.ruleRepository.rules() {
            if case .merchantIDEquals(let merchantID) = rule.condition {
                #expect(merchantIDs.contains(merchantID), "\(label): Regel verweist auf fehlenden Händler")
            }
        }
    }

    // MARK: - Befund 1: Händler-Löschung

    @Test("Auf A gelöschter Händler ohne Verweise verschwindet auf B und bleibt auf beiden Geräten weg")
    func unreferencedMerchantDeletionPropagates() async throws {
        let relay = ConvergenceRelay()
        let keyStore = InMemorySyncKeyStore()
        let a = try makeDevice(relay: relay, keyStore: keyStore)
        let b = try makeDevice(relay: relay, keyStore: keyStore)
        defer { cleanUp(a, b) }

        let merchant = Merchant(displayName: "Bäckerei Konvergenz")
        try await a.dependencies.merchantRepository.upsert([merchant])
        try await syncUntilQuiet(a, b)
        #expect(try await b.dependencies.merchantRepository.merchant(id: merchant.id) != nil)

        // "Alle Daten löschen" auf A entfernt den Händler.
        try await a.dependencies.merchantRepository.deleteAll()
        let aPush = try await a.engine.synchronize()
        #expect(aPush.deletedRemotely >= 1)

        let bPull = try await b.engine.synchronize()
        #expect(bPull.deletedLocally >= 1)
        #expect(bPull.uploaded == 0, "B darf den gelöschten Händler nicht erneut hochladen")
        #expect(try await b.dependencies.merchantRepository.merchant(id: merchant.id) == nil)

        try await syncUntilQuiet(a, b)
        #expect(try await a.dependencies.merchantRepository.merchant(id: merchant.id) == nil)
        #expect(try await b.dependencies.merchantRepository.merchant(id: merchant.id) == nil)
        let merchantRecord = SyncRecordID(entityKind: .merchant, entityKey: merchant.id.uuidString.lowercased())
        #expect(await !relay.recordIDs.contains(merchantRecord))
        try await expectQuietRound(a, b)
    }

    @Test("Auf A gelöschter, auf B noch referenzierter Händler bleibt deterministisch auf beiden Geräten")
    func referencedMerchantSurvivesOnBothDevices() async throws {
        let relay = ConvergenceRelay()
        let keyStore = InMemorySyncKeyStore()
        let a = try makeDevice(relay: relay, keyStore: keyStore)
        let b = try makeDevice(relay: relay, keyStore: keyStore)
        defer { cleanUp(a, b) }

        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        let merchant = Merchant(displayName: "Café Referenz")
        try await a.dependencies.accountRepository.upsert([account])
        try await a.dependencies.merchantRepository.upsert([merchant])
        try await syncUntilQuiet(a, b)

        // B erfasst offline eine Transaktion mit diesem Händler, A löscht ihn.
        let txn = Transaction(
            accountID: account.id,
            source: .manual,
            status: .booked,
            kind: .purchase,
            amount: Money(amount: Decimal(string: "-4.20")!, currency: .eur),
            bookedAt: Date(timeIntervalSince1970: 1_780_000_000),
            rawDescription: "CAFE REFERENZ",
            merchantID: merchant.id,
            merchantDisplayName: merchant.displayName,
            updatedAt: Date(timeIntervalSince1970: 1_780_000_000)
        )
        try await b.dependencies.transactionRepository.upsert([txn])
        try await a.dependencies.merchantRepository.deleteAll()

        _ = try await a.engine.synchronize()
        try await expectNoDanglingMerchantReference(on: a, "A nach Löschung")

        _ = try await b.engine.synchronize()
        #expect(try await b.dependencies.merchantRepository.merchant(id: merchant.id) != nil, "B behält den referenzierten Händler")
        try await expectNoDanglingMerchantReference(on: b, "B nach Empfang der Löschung")

        _ = try await a.engine.synchronize()
        #expect(try await a.dependencies.merchantRepository.merchant(id: merchant.id) != nil, "A erhält den Händler zurück")
        #expect(try await referenced(merchant.id, on: a))
        try await expectNoDanglingMerchantReference(on: a, "A nach Rückkehr")

        try await syncUntilQuiet(a, b)
        let aMerchant = try await a.dependencies.merchantRepository.merchant(id: merchant.id)
        let bMerchant = try await b.dependencies.merchantRepository.merchant(id: merchant.id)
        #expect(aMerchant == merchant)
        #expect(bMerchant == merchant)
        try await expectNoDanglingMerchantReference(on: a, "A am Ende")
        try await expectNoDanglingMerchantReference(on: b, "B am Ende")
        try await expectQuietRound(a, b)
    }

    @Test("Vollständige Löschung auf A (Transaktion, Regel, Wiederkehrend, Händler) kommt sauber auf B an")
    func fullWipePropagatesChildrenBeforeMerchant() async throws {
        let relay = ConvergenceRelay()
        let keyStore = InMemorySyncKeyStore()
        let a = try makeDevice(relay: relay, keyStore: keyStore)
        let b = try makeDevice(relay: relay, keyStore: keyStore)
        defer { cleanUp(a, b) }

        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        let category = Category(name: "Abos", systemIconName: "repeat")
        let merchant = Merchant(displayName: "Streamingdienst")
        let txn = Transaction(
            accountID: account.id,
            source: .manual,
            amount: Money(amount: Decimal(string: "-9.99")!, currency: .eur),
            bookedAt: Date(timeIntervalSince1970: 1_780_000_000),
            merchantID: merchant.id,
            merchantDisplayName: merchant.displayName,
            updatedAt: Date(timeIntervalSince1970: 1_780_000_000)
        )
        let rule = CategoryRule(priority: 1, condition: .merchantIDEquals(merchant.id), categoryID: category.id)
        let commitment = RecurringCommitment(
            name: "Streaming",
            merchantKey: RecurringMerchantIdentity(accountID: account.id, merchantKey: merchant.id.uuidString).persistedKey,
            expectedAmount: Decimal(string: "9.99")!
        )
        try await a.dependencies.accountRepository.upsert([account])
        try await a.dependencies.categoryRepository.upsert([category])
        try await a.dependencies.merchantRepository.upsert([merchant])
        try await a.dependencies.transactionRepository.upsert([txn])
        try await a.dependencies.ruleRepository.upsert([rule])
        try await a.dependencies.recurringCommitmentRepository.upsert([commitment])
        try await syncUntilQuiet(a, b)
        #expect(try await b.dependencies.merchantRepository.merchant(id: merchant.id) != nil)

        try await a.dependencies.recurringCommitmentRepository.delete(id: commitment.id)
        try await a.dependencies.ruleRepository.delete(id: rule.id)
        try await a.dependencies.transactionRepository.deleteTransactions(ids: [txn.id])
        try await a.dependencies.merchantRepository.deleteAll()
        _ = try await a.engine.synchronize()

        let bPull = try await b.engine.synchronize()
        #expect(bPull.uploaded == 0)
        #expect(try await b.dependencies.merchantRepository.merchant(id: merchant.id) == nil)
        #expect(try await b.dependencies.ruleRepository.rule(id: rule.id) == nil)
        #expect(try await b.dependencies.transactionRepository.transactions(matching: TransactionQuery()).isEmpty)
        try await expectNoDanglingMerchantReference(on: b, "B nach Voll-Löschung")
        try await syncUntilQuiet(a, b)
        #expect(try await a.dependencies.merchantRepository.merchant(id: merchant.id) == nil)
        try await expectQuietRound(a, b)
    }

    @Test("Händler wird nur ohne Verweis gelöscht: Transaktion, Händler-Regel und Wiederkehrend halten ihn")
    func merchantDeletionRespectsEveryReference() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let deps = AppDependencies.make(container: store.container, baseCurrency: .eur, preferences: InMemoryAppPreferences())
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        let category = Category(name: "Sonstiges", systemIconName: "tag")
        try await deps.accountRepository.upsert([account])
        try await deps.categoryRepository.upsert([category])

        let byTransaction = Merchant(displayName: "T")
        let byRule = Merchant(displayName: "R")
        let byPlainCommitment = Merchant(displayName: "C1")
        let byScopedCommitment = Merchant(displayName: "C2")
        let free = Merchant(displayName: "Frei")
        try await deps.merchantRepository.upsert([byTransaction, byRule, byPlainCommitment, byScopedCommitment, free])
        try await deps.transactionRepository.upsert([Transaction(
            accountID: account.id,
            source: .manual,
            amount: Money(amount: -1, currency: .eur),
            bookedAt: Date(timeIntervalSince1970: 1_780_000_000),
            merchantID: byTransaction.id
        )])
        try await deps.ruleRepository.upsert([
            CategoryRule(priority: 1, condition: .merchantIDEquals(byRule.id), categoryID: category.id),
        ])
        try await deps.recurringCommitmentRepository.upsert([
            RecurringCommitment(name: "Plain", merchantKey: byPlainCommitment.id.uuidString.lowercased(), expectedAmount: 5),
            RecurringCommitment(
                name: "Scoped",
                merchantKey: RecurringMerchantIdentity(accountID: account.id, merchantKey: byScopedCommitment.id.uuidString).persistedKey,
                expectedAmount: 5
            ),
        ])

        for kept in [byTransaction, byRule, byPlainCommitment, byScopedCommitment] {
            #expect(try await deps.merchantRepository.deleteIfUnreferenced(id: kept.id) == false, "\(kept.displayName) bleibt")
            #expect(try await deps.merchantRepository.merchant(id: kept.id) != nil)
        }
        #expect(try await deps.merchantRepository.deleteIfUnreferenced(id: free.id))
        #expect(try await deps.merchantRepository.merchant(id: free.id) == nil)
        #expect(try await deps.merchantRepository.deleteIfUnreferenced(id: free.id) == false, "nicht vorhanden = nichts gelöscht")
    }

    // MARK: - Befund 2: Budget-Betragshistorie

    private func historyRows(_ budgetID: UUID, periodStart: Date, on device: ConvergenceDevice) async throws -> [BudgetAmountHistory] {
        try await device.dependencies.budgetRepository.amountHistory(budgetID: budgetID)
            .filter { $0.periodStart == periodStart }
    }

    /// Jede (Budget, Periode) existiert genau einmal und auf beiden Geräten identisch.
    private func expectIdenticalHistory(_ a: ConvergenceDevice, _ b: ConvergenceDevice, budgetID: UUID) async throws {
        let aRows = try await a.dependencies.budgetRepository.amountHistory(budgetID: budgetID)
        let bRows = try await b.dependencies.budgetRepository.amountHistory(budgetID: budgetID)
        #expect(Set(aRows) == Set(bRows))
        #expect(Set(aRows.map(\.periodStart)).count == aRows.count, "pro Periode genau ein Eintrag")
    }

    @Test(
        "Gleiche Budget-Periode auf beiden Geräten mit verschiedenen IDs konvergiert auf eine Zeile mit gleicher ID",
        arguments: [true, false]
    )
    func concurrentAmountHistoryConverges(smallerIDOnA: Bool) async throws {
        let relay = ConvergenceRelay()
        let keyStore = InMemorySyncKeyStore()
        let a = try makeDevice(relay: relay, keyStore: keyStore)
        let b = try makeDevice(relay: relay, keyStore: keyStore)
        defer { cleanUp(a, b) }

        let budget = Budget(name: "Lebensmittel", amount: 400)
        try await a.dependencies.budgetRepository.upsert([budget])
        try await syncUntilQuiet(a, b)
        try await expectIdenticalHistory(a, b, budgetID: budget.id)

        let period = calendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!
        let smallID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let largeID = UUID(uuidString: "FFFFFFFF-0000-4000-8000-000000000001")!
        try await a.dependencies.budgetRepository.upsertAmountHistory(BudgetAmountHistory(
            id: smallerIDOnA ? smallID : largeID, budgetID: budget.id, periodStart: period, amount: 100, currency: .eur
        ))
        try await b.dependencies.budgetRepository.upsertAmountHistory(BudgetAmountHistory(
            id: smallerIDOnA ? largeID : smallID, budgetID: budget.id, periodStart: period, amount: 200, currency: .eur
        ))
        let aBefore = try await historyRows(budget.id, periodStart: period, on: a)
        let bBefore = try await historyRows(budget.id, periodStart: period, on: b)
        #expect(aBefore.first?.id != bBefore.first?.id)

        try await syncUntilQuiet(a, b)

        let aRows = try await historyRows(budget.id, periodStart: period, on: a)
        let bRows = try await historyRows(budget.id, periodStart: period, on: b)
        #expect(aRows.count == 1)
        #expect(bRows.count == 1)
        #expect(aRows.first == bRows.first)
        #expect(aRows.first?.id == smallID, "die kleinste UUID überlebt auf beiden Geräten")
        #expect([Decimal(100), Decimal(200)].contains(aRows.first?.amount ?? -1))
        #expect(aRows.first?.currency == .eur)
        try await expectIdenticalHistory(a, b, budgetID: budget.id)

        // Genau ein Cloud-Datensatz pro logischem Eintrag.
        let historyRecords = await relay.recordIDs.filter { $0.entityKind == .budgetAmountHistory }
        let allRows = try await a.dependencies.budgetRepository.amountHistory(budgetID: nil)
        #expect(historyRecords == Set(allRows.map {
            SyncRecordID(entityKind: .budgetAmountHistory, entityKey: $0.id.uuidString.lowercased())
        }))
        try await expectQuietRound(a, b)
    }

    @Test("Betrags- und Währungsänderung auf einem Gerät kommt auf dem anderen an")
    func amountHistoryCurrencyChangeArrives() async throws {
        let relay = ConvergenceRelay()
        let keyStore = InMemorySyncKeyStore()
        let a = try makeDevice(relay: relay, keyStore: keyStore)
        let b = try makeDevice(relay: relay, keyStore: keyStore)
        defer { cleanUp(a, b) }

        let budget = Budget(name: "Reisen", amount: 300)
        let period = calendar.date(from: DateComponents(year: 2026, month: 5, day: 1))!
        try await a.dependencies.budgetRepository.upsert([budget])
        try await a.dependencies.budgetRepository.upsertAmountHistory(
            BudgetAmountHistory(budgetID: budget.id, periodStart: period, amount: 300, currency: .eur)
        )
        try await syncUntilQuiet(a, b)
        let original = try #require(try await historyRows(budget.id, periodStart: period, on: b).first)

        // A ändert Betrag und Währung derselben Periode (neue Zufalls-ID wie im App-Pfad).
        try await a.dependencies.budgetRepository.upsertAmountHistory(
            BudgetAmountHistory(budgetID: budget.id, periodStart: period, amount: 250, currency: .usd)
        )
        let aRow = try #require(try await historyRows(budget.id, periodStart: period, on: a).first)
        #expect(aRow.id == original.id, "lokale Änderung behält die vorhandene ID")
        #expect(aRow.currency == .usd)

        try await syncUntilQuiet(a, b)
        let bRows = try await historyRows(budget.id, periodStart: period, on: b)
        #expect(bRows.count == 1)
        #expect(bRows.first?.id == original.id)
        #expect(bRows.first?.amount == 250)
        #expect(bRows.first?.currency == .usd)
        try await expectIdenticalHistory(a, b, budgetID: budget.id)
        try await expectQuietRound(a, b)
    }

    @Test("Nicht dekodierbare Währung der Betragshistorie wirft statt eines Fallbacks")
    func invalidHistoryCurrencyThrows() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let deps = AppDependencies.make(container: store.container, baseCurrency: .eur, preferences: InMemoryAppPreferences())
        let budget = Budget(name: "Test", amount: 10)
        let period = calendar.date(from: DateComponents(year: 2026, month: 2, day: 1))!

        // Lokale Änderung mit ungültiger Währung.
        await #expect(throws: PersistenceDecodingError.self) {
            try await deps.budgetRepository.upsertAmountHistory(
                BudgetAmountHistory(budgetID: budget.id, periodStart: period, amount: 1, currency: CurrencyCode("E?"))
            )
        }

        // Empfangener Sync-Eintrag mit ungültiger Währung.
        let merger = try #require(deps.budgetRepository as? any BudgetAmountHistorySyncMerging)
        await #expect(throws: PersistenceDecodingError.self) {
            try await merger.mergeRemoteAmountHistory(
                BudgetAmountHistory(budgetID: budget.id, periodStart: period, amount: 1, currency: CurrencyCode("")),
                remoteContentWins: true
            )
        }
        #expect(try await deps.budgetRepository.amountHistory(budgetID: budget.id).isEmpty)

        // Korrupt gespeicherte Zeile wird beim Laden nicht maskiert.
        let context = ModelContext(store.container)
        context.insert(SDBudgetAmountHistoryEntity(
            id: UUID(),
            budgetID: budget.id,
            periodStart: period,
            amountValue: "5",
            currencyRaw: "EURO",
            createdAt: Date()
        ))
        try context.save()
        await #expect(throws: PersistenceDecodingError.self) {
            _ = try await deps.budgetRepository.amountHistory(budgetID: budget.id)
        }
    }
}
