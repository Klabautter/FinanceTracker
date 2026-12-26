import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

@Suite("Prio2 Daten-Integrität")
struct Prio2DataIntegrityTests {
    private struct InjectedFailure: Error {}

    private func transaction(
        accountID: UUID = UUID(),
        amount: Decimal,
        kind: TransactionKind = .purchase,
        categoryID: UUID? = nil
    ) -> Transaction {
        Transaction(
            accountID: accountID,
            source: .openBanking,
            kind: kind,
            amount: Money(amount: amount, currency: .eur),
            bookedAt: Date(timeIntervalSince1970: 1_790_000_000),
            rawDescription: "Umbuchung",
            rawMerchantName: "Umbuchung",
            categoryID: categoryID
        )
    }

    // MARK: - Strikte Beträge

    @Test("Betrag „12abc“ wird nicht still zu 12")
    func partiallyNumericAmountThrows() async throws {
        let (store, dependencies) = try AppDependencies.inMemoryWithStore()
        try await dependencies.transactionRepository.upsert([transaction(amount: -12)])
        let context = ModelContext(store.container)
        let rows = try context.fetch(FetchDescriptor<SDTransactionEntity>())
        rows[0].amountValue = "12abc"
        try context.save()

        await #expect(throws: PersistenceDecodingError.self) {
            _ = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        }
        await #expect(throws: PersistenceDecodingError.self) {
            _ = try await dependencies.transactionRepository.reviewCandidateTransactions()
        }
    }

    @Test("Budgetbetrag „50x“ wirft statt 50")
    func corruptBudgetAmountThrows() throws {
        let entity = SDBudget2Entity(from: Budget(name: "Essen", amount: 50))
        entity.amountValue = "50x"
        #expect(throws: PersistenceDecodingError.invalidAmount(field: "budgetAmount", raw: "50x")) {
            try entity.toDomain()
        }
    }

    // MARK: - Strikte Enums

    @Test("Unbekannte Buchungsart wirft, leere bleibt „unbekannt“")
    func unknownKindThrows() throws {
        let entity = SDTransactionEntity(from: transaction(amount: -5))
        entity.kindRaw = "teleport"
        #expect(throws: PersistenceDecodingError.unknownEnum(field: "Transaction.kind", raw: "teleport")) {
            try entity.toDomain()
        }
        entity.kindRaw = ""
        #expect(try entity.toDomain().kind == .unknown)
        entity.kindRaw = nil
        #expect(try entity.toDomain().kind == .unknown)
    }

    @Test("Unbekannte Regel-Herkunft stuft Nutzerregeln nicht zu System herab")
    func unknownRuleOriginThrows() async throws {
        let (store, dependencies) = try AppDependencies.inMemoryWithStore()
        let rule = CategoryRule(priority: 1, condition: .merchantContains("REWE"), categoryID: UUID(), origin: .user)
        try await dependencies.ruleRepository.upsert([rule])
        #expect(try await dependencies.ruleRepository.rules().first?.origin == .user)

        let context = ModelContext(store.container)
        let rows = try context.fetch(FetchDescriptor<SDRuleEntity>())
        rows[0].originRaw = "admin"
        try context.save()
        await #expect(throws: PersistenceDecodingError.unknownEnum(field: "CategoryRule.origin", raw: "admin")) {
            _ = try await dependencies.ruleRepository.rules()
        }

        // Legacy-Zeilen ohne Herkunft stammen aus der Zeit nur mit System-Regeln.
        let entity = SDRuleEntity(from: rule)
        entity.originRaw = nil
        #expect(try entity.toDomain().origin == .system)
    }

    @Test("Unbekannte Budgetperiode und Gehaltszyklus ohne Einnahme werfen")
    func budgetPeriodIsStrict() throws {
        let entity = SDBudget2Entity(from: Budget(name: "Essen", amount: 50))
        #expect(try entity.toDomain().periodPolicy == .calendarMonth(startDay: 1))

        entity.periodPolicyRaw = "fortnight"
        #expect(throws: PersistenceDecodingError.unknownEnum(field: "Budget.periodPolicy", raw: "fortnight")) {
            try entity.toDomain()
        }

        entity.periodPolicyRaw = "salaryCycle"
        entity.salaryIncomeID = nil
        #expect(throws: PersistenceDecodingError.self) { try entity.toDomain() }

        let incomeID = UUID()
        entity.salaryIncomeID = incomeID
        #expect(try entity.toDomain().periodPolicy == .salaryCycle(recurringIncomeID: incomeID))
    }

    // MARK: - Keine verschluckten Fehler

    @Test("Tag löschen entfernt die ID aus Annotationen und Join-Rows")
    func deletingTagCleansAnnotations() async throws {
        let (store, dependencies) = try AppDependencies.inMemoryWithStore()
        let kept = Tag(name: "Urlaub")
        let removed = Tag(name: "Alt")
        try await dependencies.tagRepository.upsert([kept, removed])
        let txn = transaction(amount: -20)
        try await dependencies.transactionRepository.upsert([txn])
        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: txn.id, tagIDs: [kept.id, removed.id])
        ])

        try await dependencies.tagRepository.delete(id: removed.id)

        let annotation = try #require(await dependencies.transactionAnnotationRepository.annotation(transactionID: txn.id))
        #expect(annotation.tagIDs == [kept.id])
        #expect(try await dependencies.tagRepository.tags().map(\.id) == [kept.id])
        let context = ModelContext(store.container)
        #expect(try context.fetch(FetchDescriptor<SDTransactionTagEntity>()).allSatisfy { $0.tagID != removed.id })
    }

    @Test("Tag löschen mit unlesbarer Annotation wirft und lässt den Tag bestehen")
    func deletingTagWithCorruptAnnotationThrows() async throws {
        let (store, dependencies) = try AppDependencies.inMemoryWithStore()
        let tag = Tag(name: "Urlaub")
        try await dependencies.tagRepository.upsert([tag])
        let txn = transaction(amount: -20)
        try await dependencies.transactionRepository.upsert([txn])
        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: txn.id, tagIDs: [tag.id])
        ])
        let context = ModelContext(store.container)
        let rows = try context.fetch(FetchDescriptor<SDTransactionAnnotationEntity>())
        rows[0].tagIDsJSON = Data("kein json".utf8)
        try context.save()

        await #expect(throws: PersistenceDecodingError.invalidJSON(field: "tagIDsJSON")) {
            try await dependencies.tagRepository.delete(id: tag.id)
        }
        // Ganz oder gar nicht: Der Tag bleibt, statt halb gelöscht zu sein.
        #expect(try await dependencies.tagRepository.tags().map(\.id) == [tag.id])
    }

    // MARK: - LinkOwnTransfers

    @Test("Umbuchungs-Automatik verknüpft ohne Nutzerentscheidung")
    func linksOwnTransferPair() async throws {
        let dependencies = try AppDependencies.inMemory()
        let debit = transaction(amount: -100, categoryID: Category.transfers.id)
        let credit = transaction(amount: 100, kind: .income)
        try await dependencies.transactionRepository.upsert([debit, credit])

        let linked = try await LinkOwnTransfers(transactionRepository: dependencies.transactionRepository).run(around: [debit.displayDate])

        #expect(linked == 1)
        let stored = try await dependencies.transactionRepository.transactions(ids: [debit.id, credit.id])
        #expect(stored.allSatisfy { $0.kind == .transfer })
    }

    @Test("Umbuchungs-Automatik respektiert eine manuelle Art-Korrektur")
    func respectsManualKindOverride() async throws {
        let dependencies = try AppDependencies.inMemory()
        let debit = transaction(amount: -100, categoryID: Category.transfers.id)
        let credit = transaction(amount: 100, kind: .income)
        try await dependencies.transactionRepository.upsert([debit, credit])
        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: credit.id, manualKindOverride: .income)
        ])

        let linked = try await LinkOwnTransfers(transactionRepository: dependencies.transactionRepository).run(around: [debit.displayDate])

        #expect(linked == 0)
        let stored = try await dependencies.transactionRepository.transactions(ids: [debit.id, credit.id])
        #expect(stored.allSatisfy { $0.kind != .transfer })
    }

    @Test("Umbuchungs-Automatik respektiert einen Ausschluss aus Auswertungen")
    func respectsExcludedFromAnalytics() async throws {
        let dependencies = try AppDependencies.inMemory()
        let debit = transaction(amount: -100, categoryID: Category.transfers.id)
        let credit = transaction(amount: 100, kind: .income)
        try await dependencies.transactionRepository.upsert([debit, credit])
        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: debit.id, excludedFromAnalytics: true)
        ])

        #expect(try await LinkOwnTransfers(transactionRepository: dependencies.transactionRepository).run(around: [debit.displayDate]) == 0)
    }

    // MARK: - Atomares Trennen

    private func connection() -> Connection {
        Connection(
            id: UUID(),
            userID: UUID(),
            provider: .enablebanking,
            providerConnectionID: "connection-\(UUID().uuidString)",
            institutionID: "institution-id",
            status: .active,
            consentExpiresAt: nil,
            lastSuccessfulSyncAt: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
    }

    @Test("Trennen löst alle Konten und löscht die Verbindung in einem Schritt")
    func disconnectIsAtomic() async throws {
        let (store, dependencies) = try AppDependencies.inMemoryWithStore()
        let target = connection()
        let other = connection()
        try await dependencies.connectionRepository.upsert([target, other])
        let first = Account(connectionID: target.id, name: "Giro", type: .checking, currency: .eur, source: .openBanking)
        let second = Account(connectionID: target.id, name: "Spar", type: .savings, currency: .eur, source: .openBanking)
        let untouched = Account(connectionID: other.id, name: "Andere", type: .checking, currency: .eur, source: .openBanking)
        try await dependencies.accountRepository.upsert([first, second, untouched])
        try await dependencies.transactionRepository.upsert([transaction(accountID: first.id, amount: -10)])

        try await dependencies.connectionRepository.disconnect(id: target.id)

        let accounts = Dictionary(uniqueKeysWithValues: try await dependencies.accountRepository.accounts().map { ($0.id, $0) })
        for id in [first.id, second.id] {
            #expect(accounts[id]?.isActive == false)
            #expect(accounts[id]?.connectionID == nil)
        }
        #expect(accounts[untouched.id]?.isActive == true)
        #expect(accounts[untouched.id]?.connectionID == other.id)
        #expect(try await dependencies.connectionRepository.connections().map(\.id) == [other.id])
        // Buchungen bleiben erhalten.
        #expect(try await dependencies.transactionRepository.count() == 1)

        // Ein frischer Kontext sieht denselben, vollständig gespeicherten Stand.
        let context = ModelContext(store.container)
        #expect(try context.fetch(FetchDescriptor<SDConnectionEntity>()).count == 1)
        #expect(try context.fetch(FetchDescriptor<SDAccountEntity>()).filter { $0.connectionID == target.id }.isEmpty)
    }

    @Test("Scheitert das Trennen nach dem Lösen der Konten, bleibt alles unverändert")
    func disconnectFailureInSecondStepRollsBack() async throws {
        let (store, dependencies) = try AppDependencies.inMemoryWithStore()
        let target = connection()
        try await dependencies.connectionRepository.upsert([target])
        let first = Account(connectionID: target.id, name: "Giro", type: .checking, currency: .eur, source: .openBanking)
        let second = Account(connectionID: target.id, name: "Spar", type: .savings, currency: .eur, source: .openBanking)
        try await dependencies.accountRepository.upsert([first, second])

        let persistence = PersistenceModelActor(modelContainer: store.container)
        await #expect(throws: InjectedFailure.self) {
            try await persistence.disconnectConnection(id: target.id, beforeDeletingConnection: {
                throw InjectedFailure()
            })
        }

        // Derselbe Kontext (verworfene, ungespeicherte Änderungen) …
        for account in try await persistence.loadAccounts() {
            #expect(account.isActive)
            #expect(account.connectionID == target.id)
        }
        #expect(try await persistence.loadConnections().map(\.id) == [target.id])
        // … und ein frischer Kontext (nichts halb gespeichert).
        let context = ModelContext(store.container)
        let rows = try context.fetch(FetchDescriptor<SDAccountEntity>())
        #expect(rows.count == 2)
        #expect(rows.allSatisfy { $0.isActive && $0.connectionID == target.id })
        #expect(try context.fetch(FetchDescriptor<SDConnectionEntity>()).map(\.id) == [target.id])

        // Gegenprobe: Ohne Fehler trennt derselbe Actor vollständig.
        try await persistence.disconnectConnection(id: target.id)
        let after = try await dependencies.accountRepository.accounts()
        #expect(after.allSatisfy { !$0.isActive && $0.connectionID == nil })
        #expect(try await dependencies.connectionRepository.connections().isEmpty)
    }

    @Test("Trennen einer unbekannten Verbindung ändert nichts")
    func disconnectUnknownIsNoOp() async throws {
        let dependencies = try AppDependencies.inMemory()
        let existing = connection()
        try await dependencies.connectionRepository.upsert([existing])
        let account = Account(connectionID: existing.id, name: "Giro", type: .checking, currency: .eur, source: .openBanking)
        try await dependencies.accountRepository.upsert([account])

        try await dependencies.connectionRepository.disconnect(id: UUID())

        #expect(try await dependencies.connectionRepository.connections().map(\.id) == [existing.id])
        #expect(try await dependencies.accountRepository.accounts().first?.connectionID == existing.id)
    }

    // MARK: - Versionierter CSV-Export

    @Test("CSV-Export trägt die Formatversion in jeder Zeile")
    func csvExportIsVersioned() async throws {
        let dependencies = try AppDependencies.inMemory()
        try await dependencies.transactionRepository.upsert([transaction(amount: -12), transaction(amount: 30, kind: .income)])

        let csv = try await CSVExportService.makeDocument(dependencies: dependencies)
        let lines = csv.split(separator: "\r\n").map(String.init)

        #expect(TransactionsCSVExporter.header.last == "FormatVersion")
        #expect(lines.first == TransactionsCSVExporter.header.joined(separator: ","))
        #expect(lines.count == 3)
        #expect(lines.dropFirst().allSatisfy { $0.hasSuffix(",\(TransactionsCSVExporter.formatVersion)") })
    }

    @Test("CSV-Export enthält, was der Nutzer an der Buchung geändert hat")
    func csvExportAppliesAnnotations() async throws {
        let dependencies = try AppDependencies.inMemory()
        let txn = transaction(amount: -12)
        try await dependencies.transactionRepository.upsert([txn])
        try await dependencies.transactionAnnotationRepository.upsert([TransactionAnnotation(
            transactionID: txn.id, note: "Geschenk", reviewed: true, excludedFromAnalytics: true, manualKindOverride: .transfer
        )])

        let csv = try await CSVExportService.makeDocument(dependencies: dependencies)
        var expected = txn
        expected.note = "Geschenk"
        expected.reviewed = true
        expected.excludedFromAnalytics = true
        expected.kind = .transfer
        let row = TransactionsCSVExporter(input: .init(accounts: [], categories: [], tags: []))
            .csvRow(for: expected, isoFormatter: TransactionsCSVExporter.dayFormatter())
        #expect(csv.contains(row.trimmingCharacters(in: .newlines)))
    }

    @Test("Ohne Händlername bleibt die Spalte im Export leer")
    func unknownMerchantIsEmptyInCSV() {
        let booking = Transaction(accountID: UUID(), source: .openBanking, amount: Money(amount: -1, currency: .eur), bookedAt: Date())
        let row = TransactionsCSVExporter(input: .init(accounts: [], categories: [], tags: []))
            .csvRow(for: booking, isoFormatter: TransactionsCSVExporter.dayFormatter())
        #expect(!row.contains(String(localized: "Unbekannt")))
    }
}
