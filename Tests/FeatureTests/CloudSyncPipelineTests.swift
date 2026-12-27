import CloudKit
import Foundation
import Testing

@testable import FinanceTracker

/// Simuliert eine private CloudKit-Datenbank im Speicher. Der Server sieht
/// ausschließlich `EncryptedSyncRecord`s – niemals Klartext.
actor InMemoryCloudRelay {
    private var records: [SyncRecordID: EncryptedSyncRecord] = [:]
    private var tombstones: Set<SyncRecordID> = []
    /// Wie das Change-Tag von CloudKit: jede Änderung zählt, auch mit altem Zeitstempel.
    private var versions: [SyncRecordID: Int] = [:]
    private var lastVersion = 0

    private func touch(_ id: SyncRecordID) -> Int {
        lastVersion += 1
        versions[id] = lastVersion
        return lastVersion
    }

    var recordIDs: Set<SyncRecordID> { Set(records.keys) }

    func record(_ id: SyncRecordID) -> EncryptedSyncRecord? { records[id] }

    func store(_ record: EncryptedSyncRecord) {
        records[record.recordID] = record
        _ = touch(record.recordID)
    }

    func removeAll() {
        records = [:]
        tombstones = []
        versions = [:]
    }

    func allEncryptedBlobs() -> [Data] {
        records.values.flatMap { record -> [Data] in
            var blobs = [record.encryptedPayload]
            if let asset = record.encryptedAttachmentData {
                blobs.append(asset)
            }
            return blobs
        }
    }

    /// Liefert alles, was dieses Gerät noch nicht abgeholt hat, wie CloudKit
    /// auch die eigenen Uploads und Löschungen.
    /// - Parameters:
    ///   - delivered: Stand des Abholens (Server-Change-Token).
    ///   - alreadySeen: bekannte Change-Tags für die Konflikterkennung beim
    ///     Hochladen; der eigene Upload setzt nur diese.
    func fetch(
        excluding delivered: inout [SyncRecordID: Int],
        alreadySeen: inout [SyncRecordID: Int]
    ) -> CloudSyncFetchResult {
        var saves: [EncryptedSyncRecord] = []
        var deletions: [SyncRecordID] = []

        for (id, record) in records {
            if delivered[id] != versions[id] {
                saves.append(record)
                delivered[id] = versions[id]
                alreadySeen[id] = versions[id]
            }
        }
        for id in tombstones {
            if delivered[id] != versions[id] {
                deletions.append(id)
                delivered[id] = versions[id]
                alreadySeen[id] = versions[id]
            }
        }
        return CloudSyncFetchResult(savedRecords: saves, deletedRecordIDs: deletions)
    }

    func push(
        saves: [EncryptedSyncRecord],
        deletions: [SyncRecordID],
        alreadySeen: inout [SyncRecordID: Int]
    ) -> CloudSyncPushResult {
        var savedIDs: [SyncRecordID] = []
        var deletedIDs: [SyncRecordID] = []
        var conflicts: [EncryptedSyncRecord] = []

        for record in saves {
            if let existing = records[record.recordID],
               let seen = alreadySeen[record.recordID],
               versions[record.recordID] != seen {
                conflicts.append(existing)
                alreadySeen[record.recordID] = versions[record.recordID]
                continue
            }
            records[record.recordID] = record
            tombstones.remove(record.recordID)
            alreadySeen[record.recordID] = touch(record.recordID)
            savedIDs.append(record.recordID)
        }

        for id in deletions {
            records.removeValue(forKey: id)
            tombstones.insert(id)
            alreadySeen[id] = touch(id)
            deletedIDs.append(id)
        }

        return CloudSyncPushResult(
            savedRecordIDs: savedIDs,
            deletedRecordIDs: deletedIDs,
            serverConflicts: conflicts
        )
    }
}

actor RelayDeviceTransport: CloudSyncTransporting {
    private let relay: InMemoryCloudRelay
    private let stateStore: SyncStateStore?
    private var availability: CloudSyncAvailability
    private var seenByDevice: [SyncRecordID: Int] = [:]
    private var delivered: [SyncRecordID: Int] = [:]
    private var beforeFetch: (seen: [SyncRecordID: Int], delivered: [SyncRecordID: Int]) = ([:], [:])
    private var resetsOnPush = 0
    private(set) var confirmed = 0
    private(set) var discarded = 0

    func confirmFetchedChanges(complete: Bool) {
        if complete { confirmed += 1 } else { (seenByDevice, delivered) = beforeFetch }
    }

    func discardFetchedChanges() {
        discarded += 1
        (seenByDevice, delivered) = beforeFetch
    }

    /// Der nächste Push findet den entfernten Bestand gelöscht vor.
    func loseRemoteStoreOnNextPush() { resetsOnPush = 1 }

    init(relay: InMemoryCloudRelay, availability: CloudSyncAvailability = .available, stateStore: SyncStateStore? = nil) {
        self.relay = relay
        self.stateStore = stateStore
        self.availability = availability
    }

    func checkAvailability() async -> CloudSyncAvailability {
        availability
    }

    func fetchChanges() async throws -> CloudSyncFetchResult {
        beforeFetch = (seenByDevice, delivered)
        var (seen, fetched) = beforeFetch
        let result = await relay.fetch(excluding: &fetched, alreadySeen: &seen)
        (seenByDevice, delivered) = (seen, fetched)
        return result
    }

    func push(saves: [EncryptedSyncRecord], deletions: [SyncRecordID]) async throws -> CloudSyncPushResult {
        if resetsOnPush > 0 {
            resetsOnPush -= 1
            await relay.removeAll()
            try await stateStore?.reset()
            beforeFetch = ([:], [:])
            throw CloudSyncRemoteStoreReset()
        }
        var seen = seenByDevice
        let result = await relay.push(saves: saves, deletions: deletions, alreadySeen: &seen)
        seenByDevice = seen
        return result
    }

    func stop() async {}
}

@MainActor
@Suite("CloudSyncPipeline")
struct CloudSyncPipelineTests {
    private func makeDevice(
        relay: InMemoryCloudRelay,
        keyStore: InMemorySyncKeyStore,
        availability: CloudSyncAvailability = .available,
        stateStore: SyncStateStore = .inMemory(),
        preferences: any AppPreferences = InMemoryAppPreferences()
    ) throws -> (
        dependencies: AppDependencies,
        engine: CloudSyncEngine,
        attachmentsDir: URL,
        transport: RelayDeviceTransport
    ) {
        let store = try SwiftDataStore(inMemory: true)
        let attachmentsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ft-sync-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)

        let transport = RelayDeviceTransport(relay: relay, availability: availability, stateStore: stateStore)
        let coordinator = CloudSyncCoordinator(
            stateStore: stateStore,
            keyStore: keyStore,
            transport: transport
        )
        let dependencies = AppDependencies.make(
            container: store.container,
            baseCurrency: .eur,
            preferences: preferences,
            cloudSyncCoordinator: coordinator,
            enableBankingCredentialStore: InMemoryEnableBankingCredentialStore(applicationID: nil, privateKeyPEM: nil)
        )
        let engine = CloudSyncEngine(
            dependencies: dependencies,
            stateStore: stateStore,
            keyStore: keyStore,
            transport: transport,
            attachmentsDirectoryURL: attachmentsDir
        )
        return (dependencies, engine, attachmentsDir, transport)
    }

    @Test("Zwei Geräte (Mac ↔ iPhone) synchronisieren verschlüsselt inkl. Belegdateien, neuer Buchungen und Löschungen")
    func twoWayEncryptedSyncBetweenDevices() async throws {
        let relay = InMemoryCloudRelay()
        let sharedKeyStore = InMemorySyncKeyStore()

        let mac = try makeDevice(relay: relay, keyStore: sharedKeyStore)
        let iphone = try makeDevice(relay: relay, keyStore: sharedKeyStore)
        defer {
            try? FileManager.default.removeItem(at: mac.attachmentsDir)
            try? FileManager.default.removeItem(at: iphone.attachmentsDir)
        }

        // 1. Mac legt Konto (inkl. gemeldetem Stand), Kategorie, Buchung, Notiz, Split und Beleg an.
        let category = Category(name: "Lebensmittel", systemIconName: "cart")
        let account = Account(name: "Kreditkarte", type: .creditCard, currency: .eur, source: .csvImport)
        let balance = ReportedBalance(
            amount: Money(amount: Decimal(string: "1234.56")!, currency: .eur),
            asOf: Date(timeIntervalSince1970: 1_780_000_000),
            source: .file
        )
        let txn = Transaction(
            accountID: account.id,
            source: .manual,
            status: .booked,
            kind: .purchase,
            amount: Money(amount: Decimal(string: "-43.27")!, currency: .eur),
            bookedAt: Date(timeIntervalSince1970: 1_780_000_000),
            rawDescription: "REWE MARKT BERLIN",
            rawMerchantName: "REWE",
            merchantDisplayName: "REWE",
            categoryID: category.id,
            updatedAt: Date(timeIntervalSince1970: 1_780_000_100)
        )
        let annotation = TransactionAnnotation(
            transactionID: txn.id,
            note: "Geheimer Wocheneinkauf",
            updatedAt: Date(timeIntervalSince1970: 1_780_000_200)
        )
        let splitA = TransactionSplitLine(parentTransactionID: txn.id, amount: 30, categoryID: category.id, note: "Essen")
        let splitB = TransactionSplitLine(parentTransactionID: txn.id, amount: Decimal(string: "13.27")!, categoryID: category.id, note: "Haushalt")

        let macAttachments = AttachmentService(attachmentsBaseDirectory: mac.attachmentsDir)
        let receiptBytes = Data("GEHEIMER-PDF-BELEG-INHALT".utf8)
        let storedReceipt = try macAttachments.store(
            data: receiptBytes,
            fileName: "beleg.pdf",
            mimeType: "application/pdf",
            transactionID: txn.id
        )
        let attachment = TransactionAttachment(
            id: storedReceipt.attachmentID,
            transactionID: txn.id,
            fileName: "beleg.pdf",
            mimeType: "application/pdf",
            localRelativePath: storedReceipt.relativePath
        )

        try await mac.dependencies.categoryRepository.upsert([category])
        try await mac.dependencies.accountRepository.upsert([account])
        try await mac.dependencies.accountRepository.saveReportedBalance(balance, accountID: account.id)
        try await mac.dependencies.transactionRepository.upsert([txn])
        try await mac.dependencies.transactionAnnotationRepository.upsert([annotation])
        try await mac.dependencies.transactionSplitRepository.replaceAll([splitA, splitB])
        try await mac.dependencies.transactionAttachmentRepository.add(attachment)

        // Mac synct hoch
        let macPush = try await mac.engine.synchronize()
        #expect(macPush.uploaded == 6) // Konto, Kategorie, Buchung, Notiz, Split-Gruppe, Beleg

        // Sicherheitsprüfung: Auf dem Relay darf KEIN Klartext liegen!
        let blobs = await relay.allEncryptedBlobs()
        #expect(!blobs.isEmpty)
        for secret in ["REWE", "-43.27", "Geheimer Wocheneinkauf", "Kreditkarte", "GEHEIMER-PDF-BELEG-INHALT"] {
            let needle = Data(secret.utf8)
            #expect(blobs.allSatisfy { $0.range(of: needle) == nil }, "Klartext '\(secret)' darf niemals unverschlüsselt im Cloud-Relay landen")
        }

        // 2. iPhone synct herunter -> alle Daten + Belegdatei sind da!
        let iphonePull = try await iphone.engine.synchronize()
        #expect(iphonePull.downloaded == 6)
        #expect(iphonePull.uploaded == 0)

        let iphoneAccounts = try await iphone.dependencies.accountRepository.accounts()
        #expect(iphoneAccounts.first?.id == account.id)
        #expect(iphoneAccounts.first?.reportedBalance?.amount.amount == Decimal(string: "1234.56")!)

        let iphoneTxns = try await iphone.dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(iphoneTxns.count == 1)
        #expect(iphoneTxns.first?.merchantDisplayName == "REWE")

        let iphoneNote = try await iphone.dependencies.transactionAnnotationRepository.annotation(transactionID: txn.id)
        #expect(iphoneNote?.note == "Geheimer Wocheneinkauf")

        let iphoneSplits = try await iphone.dependencies.transactionSplitRepository.splitLines(parentTransactionID: txn.id)
        #expect(iphoneSplits.count == 2)

        let iphoneAttachmentService = AttachmentService(attachmentsBaseDirectory: iphone.attachmentsDir)
        let decryptedReceipt = try iphoneAttachmentService.data(forRelativePath: storedReceipt.relativePath)
        #expect(decryptedReceipt == receiptBytes)

        // 3. iPhone importiert eine neue Karten-Buchung und löscht die alte.
        let cardTxn = Transaction(
            accountID: account.id,
            source: .genericCSV,
            status: .booked,
            kind: .purchase,
            amount: Money(amount: Decimal(string: "-9.90")!, currency: .eur),
            bookedAt: Date(timeIntervalSince1970: 1_780_100_000),
            rawDescription: "CAFE AM ECK",
            merchantDisplayName: "Café am Eck",
            categoryID: category.id,
            updatedAt: Date(timeIntervalSince1970: 1_780_100_100)
        )
        try await iphone.dependencies.transactionRepository.upsert([cardTxn])
        try await iphone.dependencies.transactionRepository.deleteTransactions(ids: [txn.id])

        let iphonePush = try await iphone.engine.synchronize()
        #expect(iphonePush.uploaded == 1)
        #expect(iphonePush.deletedRemotely >= 1)

        // 4. Mac synct erneut -> bekommt neue iPhone-Buchung und übernimmt Löschung!
        let macPull = try await mac.engine.synchronize()
        #expect(macPull.downloaded == 1)
        #expect(macPull.deletedLocally >= 1)

        let macTxns = try await mac.dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(macTxns.map(\.id) == [cardTxn.id])
    }

    @Test("Planbetrag: setzen, ändern und entfernen kommt verschlüsselt auf dem anderen Gerät an")
    func plannedSpendingSyncs() async throws {
        let relay = InMemoryCloudRelay()
        let keyStore = InMemorySyncKeyStore()
        let mac = try makeDevice(relay: relay, keyStore: keyStore)
        let iphone = try makeDevice(relay: relay, keyStore: keyStore)
        defer {
            try? FileManager.default.removeItem(at: mac.attachmentsDir)
            try? FileManager.default.removeItem(at: iphone.attachmentsDir)
        }
        let macPreferences = mac.dependencies.preferences
        let iphonePreferences = iphone.dependencies.preferences
        let first = Money(amount: Decimal(string: "1500.55")!, currency: .eur)
        let second = Money(amount: 1200, currency: .eur)

        macPreferences.setPlannedSpending(first)
        #expect(try await mac.engine.synchronize().uploaded == 1)
        #expect(await relay.allEncryptedBlobs().allSatisfy { $0.range(of: Data("1500.55".utf8)) == nil })

        // Ein Gerät ohne eigenen Betrag übernimmt ihn und löscht nichts.
        let pull = try await iphone.engine.synchronize()
        #expect(pull.downloaded == 1)
        #expect(pull.uploaded == 0 && pull.deletedRemotely == 0)
        #expect(iphonePreferences.plannedSpending == first)

        iphonePreferences.setPlannedSpending(second)
        _ = try await iphone.engine.synchronize()
        _ = try await mac.engine.synchronize()
        #expect(macPreferences.plannedSpending == second)

        macPreferences.setPlannedSpending(nil)
        _ = try await mac.engine.synchronize()
        _ = try await iphone.engine.synchronize()
        #expect(iphonePreferences.plannedSpendingChange != nil)
        #expect(iphonePreferences.plannedSpending == nil)

        // Danach bewegt sich nichts mehr.
        #expect(try await mac.engine.synchronize() == SyncSummary())
        #expect(try await iphone.engine.synchronize() == SyncSummary())
    }

    @Test("Planbetrag auf beiden Geräten festgelegt: der spätere gilt, egal wer zuerst abgleicht", arguments: [true, false])
    func plannedSpendingConflict(newerSyncsFirst: Bool) async throws {
        let relay = InMemoryCloudRelay()
        let keyStore = InMemorySyncKeyStore()
        let older = try makeDevice(relay: relay, keyStore: keyStore)
        let newer = try makeDevice(relay: relay, keyStore: keyStore)
        defer {
            try? FileManager.default.removeItem(at: older.attachmentsDir)
            try? FileManager.default.removeItem(at: newer.attachmentsDir)
        }
        let expected = Money(amount: 900, currency: .eur)
        older.dependencies.preferences.setPlannedSpendingChange(PlannedSpendingChange(
            amount: Money(amount: 2000, currency: .eur), changedAt: Date(timeIntervalSince1970: 1_780_000_000)
        ))
        newer.dependencies.preferences.setPlannedSpendingChange(PlannedSpendingChange(
            amount: expected, changedAt: Date(timeIntervalSince1970: 1_780_000_100)
        ))
        let order = newerSyncsFirst ? [newer, older] : [older, newer]
        for device in order + order { _ = try await device.engine.synchronize() }
        #expect(older.dependencies.preferences.plannedSpending == expected)
        #expect(newer.dependencies.preferences.plannedSpending == expected)
    }

    @Test("Planbetrag: Verliert ein Gerät seine Einstellung, behält das andere den Betrag und gibt ihn zurück")
    func plannedSpendingSurvivesLostPreference() async throws {
        let suite = "CloudSyncPipelineTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let relay = InMemoryCloudRelay()
        let keyStore = InMemorySyncKeyStore()
        let mac = try makeDevice(relay: relay, keyStore: keyStore, preferences: UserDefaultsAppPreferences(defaults: defaults))
        let iphone = try makeDevice(relay: relay, keyStore: keyStore)
        defer {
            try? FileManager.default.removeItem(at: mac.attachmentsDir)
            try? FileManager.default.removeItem(at: iphone.attachmentsDir)
        }
        let amount = Money(amount: 1500, currency: .eur)
        mac.dependencies.preferences.setPlannedSpending(amount)
        _ = try await mac.engine.synchronize()
        _ = try await iphone.engine.synchronize()

        defaults.removeObject(forKey: UserDefaultsAppPreferences.plannedSpendingKey)
        _ = try await mac.engine.synchronize()
        _ = try await iphone.engine.synchronize()
        #expect(iphone.dependencies.preferences.plannedSpending == amount)
        _ = try await mac.engine.synchronize()
        #expect(mac.dependencies.preferences.plannedSpending == amount)
    }

    @Test("Konflikt bei paralleler Bearbeitung: der neuere Zeitstempel gewinnt deterministisch")
    func conflictResolutionUsesLatestTimestamp() async throws {
        let relay = InMemoryCloudRelay()
        let sharedKeyStore = InMemorySyncKeyStore()

        let mac = try makeDevice(relay: relay, keyStore: sharedKeyStore)
        let iphone = try makeDevice(relay: relay, keyStore: sharedKeyStore)
        defer {
            try? FileManager.default.removeItem(at: mac.attachmentsDir)
            try? FileManager.default.removeItem(at: iphone.attachmentsDir)
        }

        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        let txn = Transaction(
            accountID: account.id,
            source: .manual,
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -15, currency: .eur),
            bookedAt: Date(timeIntervalSince1970: 1_780_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_780_000_000)
        )
        let initial = TransactionAnnotation(
            transactionID: txn.id,
            note: "Initial",
            updatedAt: Date(timeIntervalSince1970: 1_780_000_000)
        )
        try await mac.dependencies.accountRepository.upsert([account])
        try await mac.dependencies.transactionRepository.upsert([txn])
        try await mac.dependencies.transactionAnnotationRepository.upsert([initial])

        _ = try await mac.engine.synchronize()
        _ = try await iphone.engine.synchronize()

        // Beide Geräte bearbeiten offline dieselbe Notiz – iPhone ist neuer.
        var macEdit = initial
        macEdit.note = "Mac-Änderung (älter)"
        macEdit.updatedAt = Date(timeIntervalSince1970: 1_780_000_500)
        try await mac.dependencies.transactionAnnotationRepository.upsert([macEdit])

        var iphoneEdit = initial
        iphoneEdit.note = "iPhone-Änderung (neuer)"
        iphoneEdit.updatedAt = Date(timeIntervalSince1970: 1_780_000_900)
        try await iphone.dependencies.transactionAnnotationRepository.upsert([iphoneEdit])

        _ = try await mac.engine.synchronize()
        _ = try await iphone.engine.synchronize()
        _ = try await mac.engine.synchronize()

        let macFinal = try await mac.dependencies.transactionAnnotationRepository.annotation(transactionID: txn.id)
        let iphoneFinal = try await iphone.dependencies.transactionAnnotationRepository.annotation(transactionID: txn.id)
        #expect(macFinal?.note == "iPhone-Änderung (neuer)")
        #expect(iphoneFinal?.note == "iPhone-Änderung (neuer)")
    }

    @Test("Gesperrter Schlüsselbund erzeugt niemals einen neuen Sync-Schlüssel")
    func lockedKeychainDoesNotOverwriteMasterKey() async throws {
        let relay = InMemoryCloudRelay()
        let keyStore = InMemorySyncKeyStore(masterKey: SyncEncryption.generateMasterKey())
        keyStore.forcedReadError = .keychainUnavailable(-25308)

        let device = try makeDevice(relay: relay, keyStore: keyStore)
        defer { try? FileManager.default.removeItem(at: device.attachmentsDir) }

        await #expect(throws: SyncKeyStoreError.keychainUnavailable(-25308)) {
            _ = try await device.engine.synchronize()
        }
    }

    @Test("CloudSyncCoordinator respektiert Opt-in und meldet fehlende iCloud-Verfügbarkeit sauber")
    func coordinatorRespectsOptInAndReportsUnavailable() async throws {
        let relay = InMemoryCloudRelay()
        let keyStore = InMemorySyncKeyStore()
        let device = try makeDevice(
            relay: relay,
            keyStore: keyStore,
            availability: .unavailable("Kein iCloud-Konto")
        )
        defer { try? FileManager.default.removeItem(at: device.attachmentsDir) }

        let coordinator = device.dependencies.cloudSyncCoordinator
        await coordinator.configure(with: device.dependencies)
        #expect(!coordinator.isEnabled)
        #expect(coordinator.status == .disabled)

        await coordinator.setEnabled(true, dependencies: device.dependencies)
        #expect(coordinator.isEnabled)
        #expect(coordinator.status == .unavailable("Kein iCloud-Konto"))

        // Die Einstellungen lesen beim Öffnen neu ein: Der Status bleibt.
        await coordinator.configure(with: device.dependencies)
        #expect(coordinator.status == .unavailable("Kein iCloud-Konto"))

        await coordinator.setEnabled(false, dependencies: device.dependencies)
        #expect(!coordinator.isEnabled)
        #expect(coordinator.status == .disabled)
    }

    @Test("Wiederholter Sync ohne Änderungen ist fehlerfrei idempotent und überschreibt engineStateData nicht")
    func repeatedResyncPreservesEngineStateAndIsNoOp() async throws {
        let relay = InMemoryCloudRelay()
        let sharedKey = SyncEncryption.generateMasterKey()
        let keyStore = InMemorySyncKeyStore(masterKey: sharedKey)
        let stateStore = SyncStateStore.inMemory()

        let device = try makeDevice(relay: relay, keyStore: keyStore, stateStore: stateStore)
        defer { try? FileManager.default.removeItem(at: device.attachmentsDir) }

        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await device.dependencies.accountRepository.upsert([account])

        let first = try await device.engine.synchronize()
        #expect(first.uploaded >= 1)

        // Simuliere, dass CKSyncEngine State & Systemfelder im StateStore ablegt.
        let fakeEngineState = Data("engine-token-v1".utf8)
        let fakeSystemFields = Data("ck-system-fields-v1".utf8)
        let recordName = SyncRecordID(entityKind: .account, entityKey: account.id.uuidString.lowercased()).recordName
        try await stateStore.updateEngineState(fakeEngineState)
        try await stateStore.updateRecordSystemFields(saved: [recordName: fakeSystemFields], deleted: [])

        let second = try await device.engine.synchronize()
        #expect(second.uploaded == 0)
        #expect(second.downloaded == 0)
        #expect(second.deletedLocally == 0)
        #expect(second.deletedRemotely == 0)

        let persisted = await stateStore.load()
        #expect(persisted.engineStateData == fakeEngineState)
        #expect(persisted.recordSystemFields[recordName] == fakeSystemFields)
    }

    @Test("Identischer Server-Konflikt (fehlender Change-Tag) lädt nicht redundant neu hoch")
    func identicalContentServerConflictResolvesWithoutReupload() async throws {
        let sharedKey = SyncEncryption.generateMasterKey()
        let keyStore = InMemorySyncKeyStore(masterKey: sharedKey)
        let stateStore = SyncStateStore.inMemory()
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(
            container: store.container,
            baseCurrency: .eur,
            preferences: InMemoryAppPreferences()
        )
        let account = Account(name: "Plasma", type: .checking, currency: .usd, source: .csvImport)
        try await dependencies.accountRepository.upsert([account])

        // Transport meldet beim ersten Push alle Records als identischen Server-Konflikt
        // (simuliert fehlendes recordSystemFields / serverRecordChanged nach App-Update).
        let transport = ConflictOnFirstPushTransport()
        let engine = CloudSyncEngine(
            dependencies: dependencies,
            stateStore: stateStore,
            keyStore: keyStore,
            transport: transport
        )

        let summary = try await engine.synchronize()
        #expect(summary.uploaded == 0)
        #expect(summary.downloaded == 0)
        #expect(await transport.pushCalls == 1)

        // Folge-Sync ist jetzt vollständig idempotent (Manifest wurde gespeichert).
        let second = try await engine.synchronize()
        #expect(second.uploaded == 0)
        #expect(await transport.pushCalls == 1)
    }

    @Test("CKError.partialFailure wird für Token-Reset und Fehlermeldung sauber entpackt")
    func partialFailureUnwrapsUnderlyingCloudKitError() {
        let zoneID = CKRecordZone.ID(zoneName: CloudKitSyncTransport.zoneName, ownerName: CKCurrentUserDefaultName)
        let expired = NSError(domain: CKErrorDomain, code: CKError.Code.changeTokenExpired.rawValue)
        let partialExpired = CKError(
            .partialFailure,
            userInfo: [CKPartialErrorsByItemIDKey: [zoneID: expired]]
        )
        #expect(CloudKitSyncTransport.requiresTokenReset(partialExpired))

        let offline = NSError(domain: CKErrorDomain, code: CKError.Code.networkUnavailable.rawValue)
        let partialOffline = CKError(
            .partialFailure,
            userInfo: [CKPartialErrorsByItemIDKey: [zoneID: offline]]
        )
        let message = CloudKitSyncTransport.userFacingErrorMessage(for: partialOffline)
        #expect(!message.contains("Code 2"))
    }

    @Test("Pull-to-Refresh und Bank-Aktualisierung bleiben ohne aktiviertes iCloud-Sync fehlerfrei und still")
    func syncNowAndSyncWithBanksAreSilentNoOpWhenDisabled() async throws {
        let relay = InMemoryCloudRelay()
        let keyStore = InMemorySyncKeyStore()
        let device = try makeDevice(
            relay: relay,
            keyStore: keyStore,
            availability: .unavailable("Kein iCloud-Konto")
        )
        defer { try? FileManager.default.removeItem(at: device.attachmentsDir) }

        let coordinator = device.dependencies.cloudSyncCoordinator
        await coordinator.configure(with: device.dependencies)
        #expect(!coordinator.isEnabled)
        #expect(coordinator.status == .disabled)

        await coordinator.syncNow(dependencies: device.dependencies)
        #expect(coordinator.status == .disabled)

        await coordinator.syncWithBanks(trigger: .manual, dependencies: device.dependencies)
        #expect(coordinator.status == .disabled)
    }

    @Test("Hauptkategorie samt Unterkategorie gelöscht: Das andere Gerät zieht nach", arguments: [true, false])
    func deletedParentAndChildCategory(parentSortsLast: Bool) async throws {
        let relay = InMemoryCloudRelay()
        let keyStore = InMemorySyncKeyStore()
        let mac = try makeDevice(relay: relay, keyStore: keyStore)
        let iphone = try makeDevice(relay: relay, keyStore: keyStore)
        defer { [mac, iphone].forEach { try? FileManager.default.removeItem(at: $0.attachmentsDir) } }
        // Die Reihenfolge der Löschungen folgt der Kennung, nicht der Hierarchie.
        let low = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let high = UUID(uuidString: "F0000000-0000-4000-8000-000000000001")!
        let parent = Category(id: parentSortsLast ? high : low, name: "Freizeit", systemIconName: "tag")
        let child = Category(id: parentSortsLast ? low : high, name: "Kino", systemIconName: "tag", parentID: parent.id)
        try await mac.dependencies.categoryRepository.upsert([parent, child])
        _ = try await mac.engine.synchronize()
        _ = try await iphone.engine.synchronize()

        try await mac.dependencies.categoryRepository.delete(id: child.id, reassignTo: nil)
        try await mac.dependencies.categoryRepository.delete(id: parent.id, reassignTo: nil)
        _ = try await mac.engine.synchronize()
        _ = try await iphone.engine.synchronize()

        #expect(try await iphone.dependencies.categoryRepository.categories().isEmpty)
    }

    @Test("Der eigene Upload holt eine gelöschte Notiz nicht zurück")
    func echoedUploadDoesNotReviveDeletedNote() async throws {
        let mac = try makeDevice(relay: InMemoryCloudRelay(), keyStore: InMemorySyncKeyStore())
        defer { try? FileManager.default.removeItem(at: mac.attachmentsDir) }
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        let booking = Transaction(accountID: account.id, source: .manual, status: .booked, kind: .purchase,
            amount: Money(amount: -5, currency: .eur), bookedAt: Date(), rawDescription: "Kaffee")
        try await mac.dependencies.accountRepository.upsert([account])
        try await mac.dependencies.transactionRepository.upsert([booking])
        try await mac.dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: booking.id, note: "weg damit")
        ])
        _ = try await mac.engine.synchronize()

        try await mac.dependencies.transactionAnnotationRepository.delete(transactionID: booking.id)
        _ = try await mac.engine.synchronize()

        #expect(try await mac.dependencies.transactionAnnotationRepository.annotation(transactionID: booking.id) == nil)
    }

    @Test("Neues Gerät ohne Schlüssel legt keinen zweiten an, solange in iCloud Daten liegen")
    func newDeviceWaitsForKey() async throws {
        let relay = InMemoryCloudRelay()
        let macKey = InMemorySyncKeyStore()
        let phoneKey = InMemorySyncKeyStore()
        let mac = try makeDevice(relay: relay, keyStore: macKey)
        let iphone = try makeDevice(relay: relay, keyStore: phoneKey)
        defer { [mac, iphone].forEach { try? FileManager.default.removeItem(at: $0.attachmentsDir) } }
        try await mac.dependencies.accountRepository.upsert([Account(name: "Giro", type: .checking, currency: .eur, source: .manual)])
        try await iphone.dependencies.accountRepository.upsert([Account(name: "Bar", type: .cash, currency: .eur, source: .manual)])
        _ = try await mac.engine.synchronize()
        let before = await relay.recordIDs

        await #expect(throws: SyncKeyStoreError.notYetReceived) { try await iphone.engine.synchronize() }
        #expect(try phoneKey.readMasterKey() == nil)
        #expect(await relay.recordIDs == before)
    }

    @Test("Unlesbare iCloud-Datensätze blockieren den Abgleich nicht und werden gemeldet")
    func unreadableRemoteRecordsAreReportedWithoutBlockingSync() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let attachmentsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ft-sync-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: attachmentsDir) }
        let stateStore = SyncStateStore.inMemory()
        let keyStore = InMemorySyncKeyStore()
        // Der Schlüssel ist da; ohne ihn legt das Gerät keinen neuen an.
        _ = try keyStore.loadOrCreateMasterKey()
        let transport = UnreadableRecordsTransport()
        let coordinator = CloudSyncCoordinator(stateStore: stateStore, keyStore: keyStore, transport: transport)
        let dependencies = AppDependencies.make(
            container: store.container,
            baseCurrency: .eur,
            preferences: InMemoryAppPreferences(),
            cloudSyncCoordinator: coordinator,
            enableBankingCredentialStore: InMemoryEnableBankingCredentialStore(applicationID: nil, privateKeyPEM: nil)
        )
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let engine = CloudSyncEngine(
            dependencies: dependencies,
            stateStore: stateStore,
            keyStore: keyStore,
            transport: transport,
            attachmentsDirectoryURL: attachmentsDir
        )

        // Der Lauf wirft nicht: lokale Änderungen werden trotzdem hochgeladen.
        let summary = try await engine.synchronize()
        #expect(summary.unreadableRemoteRecords == 2)
        #expect(summary.uploaded > 0)

        // Die Oberfläche weist den Lauf nicht als Erfolg aus.
        await coordinator.setEnabled(true, dependencies: dependencies)
        let expected = CloudKitSyncTransport.userFacingErrorMessage(
            for: CloudKitSyncTransportError.unreadableRecords(count: 2)
        )
        #expect(coordinator.status == .failed(expected))
    }

    @Test("Geholte Änderungen gelten erst nach dem Einspielen als erledigt")
    func failedMergeDiscardsFetchedChanges() async throws {
        let relay = InMemoryCloudRelay()
        let mac = try makeDevice(relay: relay, keyStore: InMemorySyncKeyStore())
        defer { try? FileManager.default.removeItem(at: mac.attachmentsDir) }
        try await mac.dependencies.accountRepository.upsert([Account(name: "Giro", type: .checking, currency: .eur, source: .manual)])
        _ = try await mac.engine.synchronize()
        #expect(await mac.transport.confirmed == 1)

        // Anderer Schlüssel: Die geholten Datensätze lassen sich nicht öffnen.
        let other = try makeDevice(relay: relay, keyStore: InMemorySyncKeyStore())
        defer { try? FileManager.default.removeItem(at: other.attachmentsDir) }
        await #expect(throws: (any Error).self) { try await other.engine.synchronize() }
        #expect(await other.transport.confirmed == 0)
        #expect(await other.transport.discarded == 1)
    }

    /// Datensatz einer neueren App-Version: richtig verschlüsselt, Format 2.
    private func futureRecord(_ id: SyncRecordID, keyStore: InMemorySyncKeyStore, modifiedAt: Date) throws -> EncryptedSyncRecord {
        let envelope = SyncRecordEnvelope(
            formatVersion: 2, entityKind: id.entityKind, entityKey: id.entityKey, modifiedAt: modifiedAt, payload: Data("{}".utf8)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return EncryptedSyncRecord(
            recordID: id, formatVersion: 2, modifiedAt: modifiedAt,
            encryptedPayload: try SyncEncryption.seal(
                encoder.encode(envelope), key: keyStore.loadOrCreateMasterKey(), recordName: id.recordName
            ),
            encryptedAttachmentData: nil
        )
    }

    @Test("Ein unlesbarer Datensatz blockiert den Abgleich nicht, bleibt in iCloud und wird erneut geholt")
    func unreadableRecordIsSkippedAndKept() async throws {
        let relay = InMemoryCloudRelay()
        let keyStore = InMemorySyncKeyStore()
        let mac = try makeDevice(relay: relay, keyStore: keyStore)
        let iphone = try makeDevice(relay: relay, keyStore: keyStore)
        defer {
            try? FileManager.default.removeItem(at: mac.attachmentsDir)
            try? FileManager.default.removeItem(at: iphone.attachmentsDir)
        }
        let shared = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        let kept = Account(name: "Depot", type: .savings, currency: .eur, source: .manual)
        try await mac.dependencies.accountRepository.upsert([shared, kept])
        _ = try await mac.engine.synchronize()
        _ = try await iphone.engine.synchronize()

        // Neuere Version ändert „Giro“; das iPhone hat eigene Änderungen und
        // löscht ausgerechnet dieses Konto.
        let sharedID = SyncRecordID(entityKind: .account, entityKey: shared.id.uuidString.lowercased())
        let future = try futureRecord(sharedID, keyStore: keyStore, modifiedAt: Date().addingTimeInterval(60))
        await relay.store(future)
        try await iphone.dependencies.accountRepository.deleteAccountWithTransactions(id: shared.id)
        let own = Account(name: "Bargeld", type: .cash, currency: .eur, source: .manual)
        try await iphone.dependencies.accountRepository.upsert([own])

        for _ in 0..<2 {
            let summary = try await iphone.engine.synchronize()
            #expect(summary.unreadableRemoteRecords == 1)
            #expect(summary.deletedRemotely == 0)
            #expect(await relay.record(sharedID) == future)
        }
        #expect(await relay.recordIDs.contains(SyncRecordID(entityKind: .account, entityKey: own.id.uuidString.lowercased())))
        #expect(await iphone.transport.confirmed == 1)
    }

    @Test("Hier Gelöschtes kommt nicht zurück, wenn derselbe Stand erneut geholt wird")
    func refetchedRecordDoesNotUndoLocalDeletion() async throws {
        let relay = InMemoryCloudRelay()
        let keyStore = InMemorySyncKeyStore()
        let mac = try makeDevice(relay: relay, keyStore: keyStore)
        let iphone = try makeDevice(relay: relay, keyStore: keyStore)
        defer {
            try? FileManager.default.removeItem(at: mac.attachmentsDir)
            try? FileManager.default.removeItem(at: iphone.attachmentsDir)
        }
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await mac.dependencies.accountRepository.upsert([account])
        _ = try await mac.engine.synchronize()

        // Der unlesbare Datensatz hält den Abrufstand fest: „Giro“ kommt erneut.
        await relay.store(try futureRecord(
            SyncRecordID(entityKind: .tag, entityKey: UUID().uuidString.lowercased()), keyStore: keyStore, modifiedAt: Date()
        ))
        _ = try await iphone.engine.synchronize()
        try #require(try await iphone.dependencies.accountRepository.accounts().count == 1)
        try await iphone.dependencies.accountRepository.deleteAccountWithTransactions(id: account.id)

        let summary = try await iphone.engine.synchronize()
        #expect(summary.deletedRemotely == 1)
        #expect(try await iphone.dependencies.accountRepository.accounts().isEmpty)
        #expect(await relay.recordIDs.contains { $0.entityKind == .account } == false)
    }

    @Test("Löscht das andere Gerät eine Buchung, verschwindet auch hier die Belegdatei")
    func syncedDeletionRemovesReceiptFile() async throws {
        let relay = InMemoryCloudRelay()
        let keyStore = InMemorySyncKeyStore()
        let mac = try makeDevice(relay: relay, keyStore: keyStore)
        let iphone = try makeDevice(relay: relay, keyStore: keyStore)
        defer {
            try? FileManager.default.removeItem(at: mac.attachmentsDir)
            try? FileManager.default.removeItem(at: iphone.attachmentsDir)
        }
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        let booking = Transaction(
            accountID: account.id, source: .manual, kind: .purchase,
            amount: Money(amount: -5, currency: .eur), bookedAt: Date(timeIntervalSince1970: 1_780_000_000)
        )
        try await mac.dependencies.accountRepository.upsert([account])
        try await mac.dependencies.transactionRepository.upsert([booking])
        let stored = try AttachmentService(attachmentsBaseDirectory: mac.attachmentsDir)
            .store(data: Data("beleg".utf8), fileName: "b.pdf", mimeType: "application/pdf", transactionID: booking.id)
        try await mac.dependencies.transactionAttachmentRepository.add(TransactionAttachment(
            id: stored.attachmentID, transactionID: booking.id, fileName: "b.pdf",
            mimeType: "application/pdf", localRelativePath: stored.relativePath
        ))
        _ = try await mac.engine.synchronize()
        _ = try await iphone.engine.synchronize()
        let files = AttachmentService(attachmentsBaseDirectory: iphone.attachmentsDir)
        try #require(try files.data(forRelativePath: stored.relativePath) == Data("beleg".utf8))

        try await mac.dependencies.transactionRepository.deleteTransactions(ids: [booking.id])
        _ = try await mac.engine.synchronize()
        _ = try await iphone.engine.synchronize()

        #expect(try await iphone.dependencies.transactionRepository.count() == 0)
        #expect(throws: (any Error).self) { try files.data(forRelativePath: stored.relativePath) }
    }

    @Test("Zeigt eine Zuordnung nach dem Zusammenführen Doppelter auf die behaltene Buchung, dann auch auf dem anderen Gerät")
    func movedOccurrenceSyncs() async throws {
        let relay = InMemoryCloudRelay()
        let keyStore = InMemorySyncKeyStore()
        let mac = try makeDevice(relay: relay, keyStore: keyStore)
        let iphone = try makeDevice(relay: relay, keyStore: keyStore)
        defer {
            try? FileManager.default.removeItem(at: mac.attachmentsDir)
            try? FileManager.default.removeItem(at: iphone.attachmentsDir)
        }
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        let bookings = (0..<2).map { _ in
            Transaction(
                accountID: account.id, source: .manual, kind: .purchase,
                amount: Money(amount: -5, currency: .eur), bookedAt: Date(timeIntervalSince1970: 1_780_000_000)
            )
        }
        let plan = RecurringCommitment(name: "Zeitung", expectedAmount: 5)
        let link = RecurringOccurrence(commitmentID: plan.id, transactionID: bookings[0].id)
        try await mac.dependencies.accountRepository.upsert([account])
        try await mac.dependencies.transactionRepository.upsert(bookings)
        try await mac.dependencies.recurringCommitmentRepository.upsert([plan])
        try await mac.dependencies.recurringCommitmentRepository.addOccurrence(link)
        _ = try await mac.engine.synchronize()
        _ = try await iphone.engine.synchronize()
        try #require(try await iphone.dependencies.recurringCommitmentRepository.allOccurrences().map(\.transactionID) == [bookings[0].id])

        let moved = RecurringOccurrence(
            id: link.id, commitmentID: plan.id, transactionID: bookings[1].id, createdAt: link.createdAt
        )
        try await mac.dependencies.recurringCommitmentRepository.addOccurrence(moved)
        try await mac.dependencies.transactionRepository.deleteTransactions(ids: [bookings[0].id])
        _ = try await mac.engine.synchronize()
        _ = try await iphone.engine.synchronize()
        _ = try await mac.engine.synchronize()

        for device in [mac.dependencies, iphone.dependencies] {
            #expect(try await device.recurringCommitmentRepository.allOccurrences().map(\.transactionID) == [bookings[1].id])
        }
    }

    @Test("Eingespielte Daten gelten nicht als eigene Änderung")
    @MainActor
    func remoteChangesDoNotCountAsLocal() async throws {
        let relay = InMemoryCloudRelay()
        let keyStore = InMemorySyncKeyStore()
        let mac = try makeDevice(relay: relay, keyStore: keyStore)
        let iphone = try makeDevice(relay: relay, keyStore: keyStore)
        defer {
            try? FileManager.default.removeItem(at: mac.attachmentsDir)
            try? FileManager.default.removeItem(at: iphone.attachmentsDir)
        }
        try await mac.dependencies.accountRepository.upsert([Account(name: "Giro", type: .checking, currency: .eur, source: .manual)])
        _ = try await mac.engine.synchronize()

        let tracker = iphone.dependencies.changeTracker
        await iphone.dependencies.cloudSyncCoordinator.setEnabled(true, dependencies: iphone.dependencies)
        try #require(try await iphone.dependencies.accountRepository.accounts().count == 1)
        #expect(tracker.revision > 0)
        #expect(tracker.localRevision == 0)
    }

    @Test("Sind die iCloud-Daten beim Hochladen weg, wird der ganze Bestand neu hochgeladen")
    func lostRemoteStoreIsRebuilt() async throws {
        let relay = InMemoryCloudRelay()
        let mac = try makeDevice(relay: relay, keyStore: InMemorySyncKeyStore())
        defer { try? FileManager.default.removeItem(at: mac.attachmentsDir) }
        let first = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await mac.dependencies.accountRepository.upsert([first])
        _ = try await mac.engine.synchronize()

        let second = Account(name: "Depot", type: .savings, currency: .eur, source: .manual)
        try await mac.dependencies.accountRepository.upsert([second])
        await mac.transport.loseRemoteStoreOnNextPush()
        _ = try await mac.engine.synchronize()

        let accountKeys = await relay.recordIDs.filter { $0.entityKind == .account }.map(\.entityKey)
        #expect(Set(accountKeys) == Set([first, second].map { $0.id.uuidString.lowercased() }))
        #expect(try await mac.dependencies.accountRepository.accounts().count == 2)
    }

    @Test("Alle Daten löschen trennt zuerst den Sync: das andere Gerät behält alles")
    func disconnectBeforeResetKeepsOtherDevice() async throws {
        let relay = InMemoryCloudRelay()
        let keyStore = InMemorySyncKeyStore()
        let mac = try makeDevice(relay: relay, keyStore: keyStore)
        let iphone = try makeDevice(relay: relay, keyStore: keyStore)
        defer {
            try? FileManager.default.removeItem(at: mac.attachmentsDir)
            try? FileManager.default.removeItem(at: iphone.attachmentsDir)
        }
        try await mac.dependencies.accountRepository.upsert([Account(name: "Giro", type: .checking, currency: .eur, source: .manual)])
        let coordinator = mac.dependencies.cloudSyncCoordinator
        await coordinator.setEnabled(true, dependencies: mac.dependencies)

        try await coordinator.disconnectBeforeReset(dependencies: mac.dependencies)
        try await LocalDataResetService(dependencies: mac.dependencies).wipe()
        await coordinator.syncNow(dependencies: mac.dependencies)
        #expect(coordinator.status == .disabled)

        _ = try await iphone.engine.synchronize()
        #expect(try await iphone.dependencies.accountRepository.accounts().map(\.name) == ["Giro"])
    }

    @Test("Anforderungen während eines Abgleichs führen zu genau einem weiteren Lauf")
    func requestsDuringSyncLeadToOneFollowingRun() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let transport = GatedFetchTransport()
        let coordinator = CloudSyncCoordinator(stateStore: .inMemory(), keyStore: InMemorySyncKeyStore(), transport: transport)
        let dependencies = AppDependencies.make(
            container: store.container,
            baseCurrency: .eur,
            preferences: InMemoryAppPreferences(),
            cloudSyncCoordinator: coordinator,
            enableBankingCredentialStore: InMemoryEnableBankingCredentialStore(applicationID: nil, privateKeyPEM: nil)
        )
        let first = Task { await coordinator.setEnabled(true, dependencies: dependencies) }
        await transport.waitForFirstFetch()

        await coordinator.configure(with: dependencies)
        #expect(coordinator.status == .syncing)

        let requests = (0..<3).map { _ in Task { await coordinator.syncNow(dependencies: dependencies) } }
        for _ in 0..<10 { await Task.yield() }
        await transport.openGate()
        await first.value
        for request in requests { await request.value }

        #expect(await transport.fetches == 2)
        guard case .idle = coordinator.status else {
            Issue.record("Erwartet: abgeglichen, war \(coordinator.status)")
            return
        }
    }

    @Test("Geteiltes Paket ist auch mit einer Speicherung und einer Löschung kleiner")
    func batchHalvesAlwaysShrink() {
        let save = EncryptedSyncRecord(
            recordID: SyncRecordID(entityKind: .account, entityKey: "a"),
            formatVersion: 1,
            modifiedAt: Date(timeIntervalSince1970: 0),
            encryptedPayload: Data(),
            encryptedAttachmentData: nil
        )
        let deletion = SyncRecordID(entityKind: .account, entityKey: "b")
        for (saves, deletions) in [(1, 1), (2, 0), (0, 2), (1, 2), (3, 1)] {
            let halves = CloudKitSyncTransport.halves(
                saves: Array(repeating: save, count: saves), deletions: Array(repeating: deletion, count: deletions)
            )
            let left = halves.left.saves.count + halves.left.deletions.count
            let right = halves.right.saves.count + halves.right.deletions.count
            #expect(left > 0 && right > 0)
            #expect(halves.left.saves.count + halves.right.saves.count == saves)
            #expect(halves.left.deletions.count + halves.right.deletions.count == deletions)
        }
    }

    @Test("syncNow holt bei aktiviertem iCloud-Sync neue Daten vom anderen Gerät ab")
    func syncNowPullsRemoteChangesWhenEnabled() async throws {
        let relay = InMemoryCloudRelay()
        let sharedKeyStore = InMemorySyncKeyStore()
        let mac = try makeDevice(relay: relay, keyStore: sharedKeyStore)
        let iphone = try makeDevice(relay: relay, keyStore: sharedKeyStore)
        defer {
            try? FileManager.default.removeItem(at: mac.attachmentsDir)
            try? FileManager.default.removeItem(at: iphone.attachmentsDir)
        }

        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await mac.dependencies.accountRepository.upsert([account])
        _ = try await mac.engine.synchronize()

        let iphoneCoordinator = iphone.dependencies.cloudSyncCoordinator
        await iphoneCoordinator.setEnabled(true, dependencies: iphone.dependencies)
        let syncedBefore = try await iphone.dependencies.accountRepository.accounts()
        #expect(syncedBefore.count == 1)

        // Mac legt weitere Buchung an; iPhone zieht sie über syncNow (Pull-to-Refresh) nach.
        let txn = Transaction(
            accountID: account.id,
            source: .manual,
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -12, currency: .eur),
            bookedAt: Date(timeIntervalSince1970: 1_780_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_780_000_100)
        )
        try await mac.dependencies.transactionRepository.upsert([txn])
        _ = try await mac.engine.synchronize()

        await iphoneCoordinator.syncNow(dependencies: iphone.dependencies)
        let iphoneTxns = try await iphone.dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(iphoneTxns.map(\.id) == [txn.id])
    }
}

/// Transport, der unlesbare Datensätze meldet (z. B. Beleg ohne Datei).
private actor UnreadableRecordsTransport: CloudSyncTransporting {
    func checkAvailability() async -> CloudSyncAvailability { .available }

    func fetchChanges() async throws -> CloudSyncFetchResult {
        CloudSyncFetchResult(savedRecords: [], deletedRecordIDs: [], unreadableRecordCount: 2)
    }

    func push(saves: [EncryptedSyncRecord], deletions: [SyncRecordID]) async throws -> CloudSyncPushResult {
        CloudSyncPushResult(savedRecordIDs: saves.map(\.recordID), deletedRecordIDs: deletions, serverConflicts: [])
    }

    func stop() async {}
}

/// Hält den ersten Abruf an, bis der Test ihn freigibt.
private actor GatedFetchTransport: CloudSyncTransporting {
    private(set) var fetches = 0
    private var gate: CheckedContinuation<Void, Never>?
    private var firstFetchWaiter: CheckedContinuation<Void, Never>?

    func waitForFirstFetch() async {
        if fetches > 0 { return }
        await withCheckedContinuation { firstFetchWaiter = $0 }
    }

    func openGate() {
        gate?.resume()
        gate = nil
    }

    func checkAvailability() async -> CloudSyncAvailability { .available }

    func fetchChanges() async throws -> CloudSyncFetchResult {
        fetches += 1
        if fetches == 1 {
            await withCheckedContinuation {
                gate = $0
                firstFetchWaiter?.resume()
                firstFetchWaiter = nil
            }
        }
        return CloudSyncFetchResult(savedRecords: [], deletedRecordIDs: [])
    }

    func push(saves: [EncryptedSyncRecord], deletions: [SyncRecordID]) async throws -> CloudSyncPushResult {
        CloudSyncPushResult(savedRecordIDs: saves.map(\.recordID), deletedRecordIDs: deletions, serverConflicts: [])
    }

    func stop() async {}
}

private actor ConflictOnFirstPushTransport: CloudSyncTransporting {
    private(set) var pushCalls = 0

    func checkAvailability() async -> CloudSyncAvailability { .available }

    func fetchChanges() async throws -> CloudSyncFetchResult {
        CloudSyncFetchResult(savedRecords: [], deletedRecordIDs: [])
    }

    func push(saves: [EncryptedSyncRecord], deletions: [SyncRecordID]) async throws -> CloudSyncPushResult {
        pushCalls += 1
        return CloudSyncPushResult(savedRecordIDs: [], deletedRecordIDs: [], serverConflicts: saves)
    }

    func stop() async {}
}
