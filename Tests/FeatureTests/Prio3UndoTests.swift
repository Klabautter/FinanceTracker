import Foundation
import Testing

@testable import FinanceTracker

/// Audit 3 M8/L11: EIN Rückgängig-Verlauf (`UndoService` in
/// `AppDependencies`) für Liste, Detail-Sheet und Prüfliste; die Prüfliste
/// lädt bei fremden Änderungen nach.
@MainActor
@Suite("Prio3Undo")
struct Prio3UndoTests {
    private struct Fixture {
        let dependencies: AppDependencies
        let account: Account
        let food: FinanceTracker.Category
        let drugstore: FinanceTracker.Category
    }

    private func makeFixture() async throws -> Fixture {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let food = Category(name: "Lebensmittel", systemIconName: "cart")
        let drugstore = Category(name: "Drogerie", systemIconName: "cross")
        try await dependencies.categoryRepository.upsert([food, drugstore])
        return Fixture(dependencies: dependencies, account: account, food: food, drugstore: drugstore)
    }

    private func transaction(_ merchant: String, categoryID: UUID?, in fixture: Fixture) -> Transaction {
        Transaction(
            accountID: fixture.account.id,
            source: .manual,
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -12, currency: .eur),
            bookedAt: Date(),
            rawDescription: merchant,
            rawMerchantName: merchant,
            merchantDisplayName: merchant,
            categoryID: categoryID
        )
    }

    /// REWE: drei zugeordnete, zwei offene; dm: zwei zugeordnete, eine offene.
    private func seedSuggestionHistory(in fixture: Fixture) async throws {
        try await fixture.dependencies.transactionRepository.upsert([
            transaction("REWE 111", categoryID: fixture.food.id, in: fixture),
            transaction("REWE 222", categoryID: fixture.food.id, in: fixture),
            transaction("REWE 333", categoryID: fixture.food.id, in: fixture),
            transaction("REWE 444", categoryID: nil, in: fixture),
            transaction("REWE 555", categoryID: nil, in: fixture),
            transaction("dm Drogerie 1", categoryID: fixture.drugstore.id, in: fixture),
            transaction("dm Drogerie 2", categoryID: fixture.drugstore.id, in: fixture),
            transaction("dm Drogerie 3", categoryID: nil, in: fixture),
        ])
    }

    private func uncategorizedCount(_ dependencies: AppDependencies) async throws -> Int {
        try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
            .filter { $0.categoryID == nil }
            .count
    }

    // MARK: - Detail-Sheet

    @Test("Edit im Detail-Sheet: ⌘Z über den gemeinsamen Verlauf, auch nach dem Schließen")
    func detailSheetEditUndoesAfterDismissal() async throws {
        let fixture = try await makeFixture()
        let dependencies = fixture.dependencies
        let original = transaction("Bäcker", categoryID: nil, in: fixture)
        try await dependencies.transactionRepository.upsert([original])

        do {
            // Das Sheet besitzt ein eigenes Model; nach diesem Block ist es weg.
            let sheetModel = TransactionsModel(dependencies: dependencies)
            await sheetModel.load(transactionID: original.id)
            let loaded = try #require(sheetModel.transaction(withID: original.id))
            await sheetModel.changeCategory(loaded, to: fixture.food.id)
        }

        #expect(dependencies.undoService.canUndo)
        #expect(dependencies.undoService.undoActionName == "Kategorie")
        let revisionBefore = dependencies.changeTracker.revision

        await dependencies.undoService.undo()

        let stored = try #require(await dependencies.transactionRepository.transaction(id: original.id))
        #expect(stored.categoryID == nil)
        #expect(dependencies.changeTracker.revision > revisionBefore)
        #expect(dependencies.undoService.redoActionName == "Kategorie")
    }

    @Test("Redo im gemeinsamen Verlauf schreibt die Änderung wieder")
    func redoReappliesDetailEdit() async throws {
        let fixture = try await makeFixture()
        let dependencies = fixture.dependencies
        let original = transaction("Bäcker", categoryID: nil, in: fixture)
        try await dependencies.transactionRepository.upsert([original])
        let sheetModel = TransactionsModel(dependencies: dependencies)
        await sheetModel.load(transactionID: original.id)
        await sheetModel.changeCategory(try #require(sheetModel.transaction(withID: original.id)), to: fixture.food.id)

        await dependencies.undoService.undo()
        let revisionBeforeRedo = dependencies.changeTracker.revision
        await dependencies.undoService.redo()

        let stored = try #require(await dependencies.transactionRepository.transaction(id: original.id))
        #expect(stored.categoryID == fixture.food.id)
        #expect(dependencies.changeTracker.revision > revisionBeforeRedo)
        #expect(dependencies.undoService.canUndo)
        #expect(!dependencies.undoService.canRedo)
    }

    @Test("Kommen während des Rückgängig Daten aus iCloud, gilt der Schritt trotzdem als eigene Änderung")
    func undoCountsAsLocalChangeDuringCloudSync() async {
        let tracker = DataChangeTracker()
        let service = UndoService(changeTracker: tracker)
        service.register(name: "Schritt", revert: { tracker.markChangedByCloudSync() }, apply: {})
        await service.undo()
        #expect(tracker.localRevision == 1)
    }

    @Test("Ein gescheiterter Schritt bleibt stehen, ein endgültiger entfällt")
    func failedStepStaysAndFinalStepLeaves() async {
        struct Failure: Error {}
        final class Switch { var fails = true }
        let service = UndoService(changeTracker: DataChangeTracker())
        let storage = Switch()
        service.register(name: "Schritt", revert: { if storage.fails { throw Failure() } }, apply: { throw UndoStepIsFinal() })

        await service.undo()
        #expect(service.canUndo)
        #expect(!service.canRedo)

        storage.fails = false
        await service.undo()
        #expect(!service.canUndo)
        #expect(service.canRedo)

        await service.redo()
        #expect(!service.canUndo)
        #expect(!service.canRedo)
    }

    // MARK: - Liste

    @Test("Verlauf überlebt eine neue TransactionsModel-Instanz (Bereich ausgehängt)")
    func undoSurvivesNewListModel() async throws {
        let fixture = try await makeFixture()
        let dependencies = fixture.dependencies
        let original = transaction("Kiosk", categoryID: nil, in: fixture)
        try await dependencies.transactionRepository.upsert([original])

        var firstList: TransactionsModel? = TransactionsModel(dependencies: dependencies)
        await firstList?.refresh()
        let row = try #require(firstList?.transaction(withID: original.id))
        await firstList?.toggleReviewed(row, reviewed: true)
        firstList = nil

        let secondList = TransactionsModel(dependencies: dependencies)
        await secondList.refresh()
        #expect(secondList.canUndo)
        #expect(secondList.undoActionName == "Prüfstatus")

        await secondList.undo()

        let annotation = try await dependencies.transactionAnnotationRepository.annotation(transactionID: original.id)
        #expect(annotation?.reviewed != true)
        #expect(secondList.canRedo)
        #expect(secondList.redoActionName == "Prüfstatus")
    }

    // MARK: - Prüfliste

    @Test("Einzelner Vorschlag mit Händler-Scope: Undo nimmt Kategorie und Händler-Regel zurück")
    func reviewSingleAcceptUndo() async throws {
        let fixture = try await makeFixture()
        let dependencies = fixture.dependencies
        try await seedSuggestionHistory(in: fixture)
        let rulesBefore = try await dependencies.ruleRepository.rules()

        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        let rewe = try #require(model.entries(for: .categorize).first { $0.transaction.effectiveMerchantName.hasPrefix("REWE") })
        await model.acceptSuggestion(rewe, scope: .merchant)

        #expect(try await uncategorizedCount(dependencies) == 1)
        #expect(try await dependencies.ruleRepository.rules().count == rulesBefore.count + 1)
        #expect(dependencies.undoService.undoActionName == "Kategorie")

        await dependencies.undoService.undo()

        #expect(try await uncategorizedCount(dependencies) == 3)
        #expect(try await dependencies.ruleRepository.rules().map(\.id).sorted { $0.uuidString < $1.uuidString }
            == rulesBefore.map(\.id).sorted { $0.uuidString < $1.uuidString })
        // Die noch offene Prüfliste lädt über die neue Revision nach.
        await model.reloadIfNeeded()
        #expect(model.entries(for: .categorize).count == 3)
    }

    @Test("„Alle Vorschläge übernehmen“ mit Händler-Scope: ein Schritt, Undo entfernt alle angelegten Regeln, Redo legt sie wieder an")
    func reviewAcceptAllUndoAndRedo() async throws {
        let fixture = try await makeFixture()
        let dependencies = fixture.dependencies
        try await seedSuggestionHistory(in: fixture)
        let rulesBefore = try await dependencies.ruleRepository.rules()

        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        #expect(model.bulkAcceptableEntries.count == 3)
        await model.acceptAllSuggestions(scope: .merchant)

        #expect(try await uncategorizedCount(dependencies) == 0)
        let rulesAfterAccept = try await dependencies.ruleRepository.rules()
        #expect(rulesAfterAccept.count == rulesBefore.count + 2)
        #expect(dependencies.undoService.undoActionName == "Alle Vorschläge übernehmen")

        await dependencies.undoService.undo()

        #expect(try await uncategorizedCount(dependencies) == 3)
        #expect(try await dependencies.ruleRepository.rules().count == rulesBefore.count)
        // Genau EIN Schritt: Danach liegt nichts mehr auf dem Undo-Stack.
        #expect(!dependencies.undoService.canUndo)
        #expect(dependencies.undoService.redoActionName == "Alle Vorschläge übernehmen")

        await dependencies.undoService.redo()

        #expect(try await uncategorizedCount(dependencies) == 0)
        #expect(Set(try await dependencies.ruleRepository.rules().map(\.id)) == Set(rulesAfterAccept.map(\.id)))
    }

    @Test("Sammelaktion ohne Regeln: undoReview nimmt alles in einem Schritt zurück, Redo stellt es wieder her")
    func reviewButtonUndoesBulk() async throws {
        let fixture = try await makeFixture()
        let dependencies = fixture.dependencies
        try await seedSuggestionHistory(in: fixture)
        let rulesBefore = try await dependencies.ruleRepository.rules()
        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        #expect(!model.canUndoReview)

        await model.acceptAllSuggestions()
        #expect(try await uncategorizedCount(dependencies) == 0)
        #expect(Set(try await dependencies.ruleRepository.rules()) == Set(rulesBefore))
        #expect(model.canUndoReview)

        await model.undoReview()
        #expect(try await uncategorizedCount(dependencies) == 3)
        #expect(model.entries(for: .categorize).count == 3)
        #expect(model.bulkAcceptableEntries.count == 3)
        #expect(!model.canUndoReview)
        #expect(!dependencies.undoService.canUndo)

        await dependencies.undoService.redo()
        await model.reloadIfNeeded()
        #expect(try await uncategorizedCount(dependencies) == 0)
        #expect(model.entries(for: .categorize).isEmpty)
        #expect(model.canUndoReview)
    }

    @Test("undoReview nimmt nie fremde Schritte zurück")
    func reviewButtonIgnoresForeignSteps() async throws {
        let fixture = try await makeFixture()
        let dependencies = fixture.dependencies
        try await seedSuggestionHistory(in: fixture)
        var foreignReverts = 0
        dependencies.undoService.register(name: "Fremd davor", revert: { foreignReverts += 1 }, apply: {})
        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        #expect(!model.canUndoReview)

        await model.acceptSuggestion(try #require(model.bulkAcceptableEntries.first))
        #expect(model.canUndoReview)
        // Eine neue Sitzung übernimmt Schritte der alten nicht.
        #expect(!ReviewQueueModel(dependencies: dependencies).canUndoReview)

        dependencies.undoService.register(name: "Fremd danach", revert: { foreignReverts += 1 }, apply: {})
        #expect(!model.canUndoReview)
        await model.undoReview()
        #expect(foreignReverts == 0)
        #expect(try await uncategorizedCount(dependencies) == 2)

        // Nach ⌘Z für den fremden Schritt liegt der eigene wieder oben.
        await dependencies.undoService.undo()
        #expect(foreignReverts == 1)
        #expect(model.canUndoReview)
        await model.undoReview()
        #expect(try await uncategorizedCount(dependencies) == 3)
        #expect(!model.canUndoReview)
        await model.undoReview()
        #expect(foreignReverts == 1)
        #expect(dependencies.undoService.undoActionName == "Fremd davor")
    }

    @Test("Prüfung abschließen: Undo stellt den Prüfstatus wieder her")
    func reviewMarkReviewedUndo() async throws {
        let fixture = try await makeFixture()
        let dependencies = fixture.dependencies
        try await seedSuggestionHistory(in: fixture)

        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        let entry = try #require(model.entries.first)
        await model.markReviewed(entry.transaction)
        #expect(!model.entries.contains { $0.id == entry.id })
        #expect(dependencies.undoService.undoActionName == "Prüfstatus")

        await dependencies.undoService.undo()

        let annotation = try await dependencies.transactionAnnotationRepository.annotation(transactionID: entry.id)
        #expect(annotation?.reviewed != true)
        await model.reloadIfNeeded()
        #expect(model.entries.contains { $0.id == entry.id })
    }

    @Test("Prüfliste lädt bei fremden Änderungen nach, nicht bei eigenen")
    func reviewReloadsOnExternalRevisionOnly() async throws {
        let fixture = try await makeFixture()
        let dependencies = fixture.dependencies
        try await seedSuggestionHistory(in: fixture)

        let model = ReviewQueueModel(dependencies: dependencies)
        await model.reloadIfNeeded()
        #expect(model.entries(for: .categorize).count == 3)

        // Eigene Aktion: im Speicher nachgezogen, Liste gilt als aktuell.
        let entry = try #require(model.entries(for: .categorize).first)
        await model.assignCategory(entry.transaction, categoryID: fixture.food.id)
        #expect(model.loadedRevision == model.dataRevision)

        // Fremde Änderung (z. B. Bankabruf) während die Prüfliste offen ist.
        try await dependencies.transactionRepository.upsert([
            transaction("Neuer Händler", categoryID: nil, in: fixture)
        ])
        dependencies.changeTracker.markChanged()
        #expect(model.loadedRevision != model.dataRevision)

        await model.reloadIfNeeded()
        #expect(model.entries(for: .categorize).contains { $0.transaction.effectiveMerchantName == "Neuer Händler" })
        #expect(model.loadedRevision == model.dataRevision)
    }

    // MARK: - Spätere Änderungen bleiben

    @Test("Kategorie zurücknehmen und wiederholen lässt eine inzwischen gebuchte Vormerkung gebucht", arguments: [false, true])
    func categoryUndoKeepsBankFacts(bulk: Bool) async throws {
        let fixture = try await makeFixture()
        let repository = fixture.dependencies.transactionRepository
        var pending = transaction("Bäcker", categoryID: nil, in: fixture)
        pending.source = .openBanking
        pending.status = .pending
        pending.bookedAt = nil
        pending.authorizedAt = Date()
        try await repository.upsert([pending])
        let list = TransactionsModel(dependencies: fixture.dependencies)
        await list.refresh()
        if bulk {
            await list.bulkChangeCategory(fixture.food.id, for: [pending.id])
        } else {
            await list.changeCategory(pending, to: fixture.food.id)
        }

        // Der Bankabruf bucht die Vormerkung.
        var booked = try #require(await repository.transaction(id: pending.id))
        booked.status = .booked
        booked.bookedAt = Date()
        booked.sourceFingerprint = "gebucht"
        try await repository.upsert([booked])

        await list.undo()
        var stored = try #require(await repository.transaction(id: pending.id))
        #expect(stored.categoryID == nil)
        #expect(stored.status == .booked)
        #expect(stored.bookedAt != nil)
        #expect(stored.sourceFingerprint == "gebucht")

        await list.redo()
        stored = try #require(await repository.transaction(id: pending.id))
        #expect(stored.categoryID == fixture.food.id)
        #expect(stored.status == .booked)
    }

    @Test("Prüfstatus zurücknehmen lässt die später gutgeschriebene Abhebung eine Umbuchung")
    func reviewUndoKeepsLaterKind() async throws {
        let fixture = try await makeFixture()
        let dependencies = fixture.dependencies
        let cash = Account(name: "Geldbeutel", type: .cash, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([cash])
        let withdrawal = transaction("Geldautomat", categoryID: nil, in: fixture)
        try await dependencies.transactionRepository.upsert([withdrawal])

        await ReviewQueueModel(dependencies: dependencies).markReviewed(withdrawal)
        let list = TransactionsModel(dependencies: dependencies)
        await list.refresh()
        await list.mirrorCashWithdrawal(try #require(list.transaction(withID: withdrawal.id)), into: cash)
        await list.undo()

        let annotation = try #require(
            await dependencies.transactionAnnotationRepository.annotation(transactionID: withdrawal.id)
        )
        #expect(annotation.manualKindOverride == .transfer)
        #expect(!annotation.reviewed)
    }

    @Test("Zuordnung zurücknehmen lässt eine inzwischen bearbeitete neue Händler-Regel stehen")
    func undoKeepsEditedRule() async throws {
        let fixture = try await makeFixture()
        let dependencies = fixture.dependencies
        try await seedSuggestionHistory(in: fixture)
        let rulesBefore = Set(try await dependencies.ruleRepository.rules())
        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        await model.acceptSuggestion(try #require(model.bulkAcceptableEntries.first), scope: .merchant)
        var edited = try #require(await dependencies.ruleRepository.rules().first { !rulesBefore.contains($0) })
        edited.enabled = false
        try await dependencies.ruleRepository.upsert([edited])

        await dependencies.undoService.undo()

        #expect(try await dependencies.ruleRepository.rules().contains(edited))
        #expect(try await uncategorizedCount(dependencies) == 3)
    }

    // MARK: - Verlauf

    @Test("Ein Verlauf für alle: Namen folgen der Stack-Spitze über Bereiche hinweg")
    func actionNamesAcrossFeatures() async throws {
        let fixture = try await makeFixture()
        let dependencies = fixture.dependencies
        try await seedSuggestionHistory(in: fixture)
        let list = TransactionsModel(dependencies: dependencies)
        await list.refresh()
        let row = try #require(list.transactions.first)
        await list.toggleExcluded(row, excluded: true)
        #expect(list.undoActionName == "Analyse-Ausschluss")

        let review = ReviewQueueModel(dependencies: dependencies)
        await review.load()
        await review.markReviewed(try #require(review.entries.first).transaction)

        // Die Liste sieht den Schritt der Prüfliste als Spitze.
        #expect(list.undoActionName == "Prüfstatus")
        await list.undo()
        #expect(list.undoActionName == "Analyse-Ausschluss")
        #expect(list.redoActionName == "Prüfstatus")
        await list.undo()
        #expect(!list.canUndo)
        #expect(list.redoActionName == "Analyse-Ausschluss")
    }

    @Test("Neuer Schritt leert Wiederholen; Obergrenze verwirft die ältesten")
    func stackSemantics() async {
        let service = UndoService(changeTracker: DataChangeTracker(), limit: 2)
        var log: [String] = []
        for name in ["A", "B", "C"] {
            service.register(name: name, revert: { log.append("undo \(name)") }, apply: { log.append("redo \(name)") })
        }
        await service.undo()
        #expect(service.redoActionName == "C")
        service.register(name: "D", revert: {}, apply: {})
        #expect(!service.canRedo)
        await service.undo()
        await service.undo()
        // A wurde wegen der Obergrenze verworfen.
        #expect(!service.canUndo)
        #expect(log == ["undo C", "undo B"])
    }

    @Test("Verlauf wird verworfen, wenn Buchungen en bloc verschwinden")
    func removeAllClearsUndoAndRedo() async {
        let service = UndoService(changeTracker: DataChangeTracker())
        var reverted = 0
        service.register(name: "A", revert: { reverted += 1 }, apply: {})
        service.register(name: "B", revert: { reverted += 1 }, apply: {})
        await service.undo()
        #expect(service.canUndo && service.canRedo)

        service.removeAll()
        #expect(!service.canUndo && !service.canRedo)
        await service.undo()
        await service.redo()
        #expect(reverted == 1)
    }

    @Test("Nach dem Löschen einer Vormerkung nimmt Rückgängig keine ältere Aktion zurück")
    func deletingPendingLeavesNothingToUndo() async throws {
        let fixture = try await makeFixture()
        let dependencies = fixture.dependencies
        try await seedSuggestionHistory(in: fixture)
        let id = UUID()
        let pending = Transaction(
            id: id, accountID: fixture.account.id, source: .manual,
            sourceFingerprint: "\(WalletPaymentOrigin.fingerprintPrefix)\(id.uuidString)",
            status: .pending, kind: .purchase,
            amount: Money(amount: -3, currency: .eur), authorizedAt: Date(),
            rawMerchantName: "Bäckerei", categoryID: fixture.food.id
        )
        try await dependencies.transactionRepository.upsert([pending])
        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        await model.acceptSuggestion(try #require(model.bulkAcceptableEntries.first))
        #expect(model.canUndoReview)

        await model.deleteUnconfirmedPending(ReviewQueueEntry(
            transaction: pending, reasons: [.unconfirmedPending], linkedTransactionID: nil
        ))
        #expect(try await dependencies.transactionRepository.transaction(id: id) == nil)
        #expect(!model.canUndoReview)
        await model.undoReview()
        // ⌘Z nutzt den gemeinsamen Verlauf und darf ebenso wenig ausweichen.
        await dependencies.undoService.undo()
        #expect(try await uncategorizedCount(dependencies) == 2)

        // Eine neue Aktion lässt sich danach wieder zurücknehmen.
        await model.acceptSuggestion(try #require(model.bulkAcceptableEntries.first))
        #expect(model.canUndoReview)
        await model.undoReview()
        #expect(try await uncategorizedCount(dependencies) == 2)
    }
}
