import Foundation
import Testing

@testable import FinanceTracker

/// Die aus Sheets herausgezogenen Models (Roadmap 7.2): Speichern, Laden
/// und Fehler ohne View testbar.
@MainActor
@Suite("SheetModels")
struct SheetModelTests {
    /// Store mit einer Ausgabenkategorie (der In-Memory-Store startet leer).
    private func makeDependenciesWithCategory() async throws -> (AppDependencies, FinanceTracker.Category) {
        let dependencies = try AppDependencies.inMemory()
        let category = FinanceTracker.Category(name: "Haushalt", systemIconName: "house")
        try await dependencies.categoryRepository.upsert([category])
        return (dependencies, category)
    }

    private func transaction(merchant: String = "Stadtwerke", amount: Decimal = -60, daysAgo: Int = 3) -> Transaction {
        Transaction(
            accountID: UUID(),
            source: .manual,
            status: .booked,
            kind: .purchase,
            amount: Money(amount: amount, currency: .eur),
            bookedAt: Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date())!,
            rawDescription: merchant,
            merchantDisplayName: merchant
        )
    }

    @Test("Regel-Editor: Vorschau zählt Treffer, neue Regel kommt hinter bestehende Nutzerregeln")
    func ruleBuilderPreviewAndSave() async throws {
        let (dependencies, _) = try await makeDependenciesWithCategory()
        try await dependencies.transactionRepository.upsert([
            transaction(merchant: "Stadtwerke Köln"),
            transaction(merchant: "Stadtwerke Bonn"),
            transaction(merchant: "Bäckerei")
        ])
        let model = RuleBuilderModel(dependencies: dependencies)
        await model.loadCategories()
        #expect(model.loadState == .loaded)
        #expect(model.selectedCategoryID != nil)

        model.conditionValue = "stadtwerke"
        await model.loadPreview()
        #expect(model.preview?.totalCount == 2)

        let before = try await dependencies.ruleRepository.rules().filter { $0.origin == .user }.map(\.priority).max() ?? 100
        #expect(await model.save())
        let saved = try #require(try await dependencies.ruleRepository.rules().first { $0.condition == .merchantContains("stadtwerke") })
        #expect(saved.priority > before)
        #expect(saved.origin == .user)
    }

    @Test("Regel-Editor: Vorschau trifft, was die Regel trifft, und gehört immer zur Eingabe")
    func ruleBuilderPreviewFollowsEngineAndInput() async throws {
        let (dependencies, _) = try await makeDependenciesWithCategory()
        try await dependencies.transactionRepository.upsert([
            transaction(merchant: "H & M"), transaction(merchant: "COCA-COLA"), transaction(merchant: "Kiosk")
        ])
        let model = RuleBuilderModel(dependencies: dependencies)
        for value in ["H&M", "Coca Cola"] {
            model.conditionValue = value
            await model.loadPreview()
            #expect(model.preview?.totalCount == 1)
        }

        // Während der Prüfung geändert: kein Ergebnis der alten Eingabe.
        let load = Task { await model.loadPreview() }
        while !model.isPreviewLoading { await Task.yield() }
        model.conditionValue = "Kiosk"
        #expect(model.isPreviewLoading == false)
        await load.value
        #expect(model.preview == nil)

        await model.loadPreview()
        #expect(model.preview?.totalCount == 1)
        model.conditionType = .merchantEquals
        #expect(model.preview == nil)
    }

    @Test("Regel-Editor: Speichern meldet die Änderung an andere Ansichten")
    func ruleBuilderSaveAnnouncesChange() async throws {
        let (dependencies, _) = try await makeDependenciesWithCategory()
        let model = RuleBuilderModel(dependencies: dependencies)
        await model.loadCategories()
        model.conditionValue = "Kiosk"
        let before = dependencies.changeTracker.revision
        #expect(await model.save())
        #expect(dependencies.changeTracker.revision == before + 1)
    }

    @Test("Regel-Editor: ohne Wert kein Speichern")
    func ruleBuilderRejectsEmptyValue() async throws {
        let (dependencies, _) = try await makeDependenciesWithCategory()
        let model = RuleBuilderModel(dependencies: dependencies)
        await model.loadCategories()
        #expect(model.selectedCategoryID != nil)
        model.conditionValue = "   "
        #expect(model.canSave == false)
        #expect(await model.save() == false)
    }

    @Test("Budget-Formular: ungültiger Betrag ist ein Eingabefehler, kein Ladefehler")
    func addBudgetValidation() async throws {
        let (dependencies, _) = try await makeDependenciesWithCategory()
        let model = AddBudgetModel(dependencies: dependencies, editing: nil)
        await model.load()
        #expect(model.loadState == .loaded)
        let category = try #require(model.leafCategories.first)

        model.name = "Lebensmittel"
        model.toggleCategory(category.id)
        model.amount = 0
        #expect(await model.save() == false)
        #expect(model.loadState == .loaded)

        model.amount = 400
        #expect(await model.save())
        let budget = try #require(try await dependencies.budgetRepository.budgets().first)
        #expect(budget.amount == 400)
        #expect(budget.categoryIDs == [category.id])
    }

    @Test("Budget-Formular: Gehaltszyklus ohne Einkommen wird nicht still zum Kalendermonat")
    func addBudgetSalaryCycleNeedsIncome() async throws {
        let (dependencies, _) = try await makeDependenciesWithCategory()
        let model = AddBudgetModel(dependencies: dependencies, editing: nil)
        await model.load()
        model.name = "Alltag"
        model.toggleCategory(try #require(model.leafCategories.first).id)
        model.amount = 300
        model.useSalaryCycle = true
        #expect(model.canSave == false)
        #expect(await model.save() == false)
        #expect(try await dependencies.budgetRepository.budgets().isEmpty)
    }

    @Test("Zahlungsplan: Detail zeigt denselben nächsten Termin wie die Liste")
    func fixkostenDetailUsesListNextDueDate() throws {
        let dependencies = try AppDependencies.inMemory()
        let planned = Date(timeIntervalSince1970: 1_790_000_000)
        let listed = Date(timeIntervalSince1970: 1_792_600_000)
        var commitment = RecurringCommitment(
            name: "Miete", merchantKey: "VERMIETER", direction: .expense, cadence: .monthly,
            amountPolicy: .fixed, expectedAmount: 985, currency: .eur
        )
        commitment.nextExpectedDate = planned
        #expect(FixkostenDetailModel(commitment: commitment, nextDueDate: listed, dependencies: dependencies).nextExpectedDate == listed)
        #expect(FixkostenDetailModel(commitment: commitment, dependencies: dependencies).nextExpectedDate == planned)

        commitment.nextExpectedDate = nil
        let unplanned = FixkostenDetailModel(commitment: commitment, nextDueDate: listed, dependencies: dependencies)
        #expect(!unplanned.hasNextExpectedDate)
    }

    @Test("Zahlungsplan: Zuordnen lädt Zahlungen neu, ohne ungespeicherte Eingaben zu überschreiben")
    func fixkostenAssignKeepsEdits() async throws {
        let dependencies = try AppDependencies.inMemory()
        let commitment = RecurringCommitment(
            name: "Strom", merchantKey: "STROMANBIETER", direction: .expense, cadence: .monthly,
            amountPolicy: .fixed, expectedAmount: 60, currency: .eur
        )
        try await dependencies.recurringCommitmentRepository.upsert([commitment])
        let txn = transaction(merchant: "Irgendwas", amount: -61)
        try await dependencies.transactionRepository.upsert([txn])

        let model = FixkostenDetailModel(commitment: commitment, dependencies: dependencies)
        await model.load()
        #expect(model.loadState == .loaded)
        #expect(model.unassignedTransactions.contains { $0.id == txn.id })

        model.name = "Strom (neu)"
        await model.assign(txn)
        #expect(model.actionError == nil)
        #expect(model.paidTransactions.contains { $0.id == txn.id })
        #expect(model.explicitlyAssignedIDs.contains(txn.id))
        #expect(model.name == "Strom (neu)")

        await model.unassign(transactionID: txn.id)
        #expect(!model.explicitlyAssignedIDs.contains(txn.id))
        #expect(try await dependencies.recurringCommitmentRepository.occurrences(commitmentID: commitment.id).isEmpty)
    }

    @Test("Zahlungsplan: Detail und Liste erkennen dieselben Zahlungen, auch ausgeschlossene und ältere")
    func fixkostenDetailMatchesList() async throws {
        let dependencies = try AppDependencies.inMemory()
        let commitment = RecurringCommitment(
            name: "Wasser", merchantKey: "STADTWERKE", direction: .expense, cadence: .quarterly,
            amountPolicy: .fixed, expectedAmount: 60, currency: .eur
        )
        try await dependencies.recurringCommitmentRepository.upsert([commitment])
        let payment = transaction(daysAgo: 80)
        try await dependencies.transactionRepository.upsert([payment])

        let list = FixkostenModel(dependencies: dependencies)
        let detail = FixkostenDetailModel(commitment: commitment, dependencies: dependencies)
        await list.load()
        await detail.load()
        #expect(list.latestOccurrenceDates[commitment.id] == payment.displayDate)
        #expect(detail.paidTransactions.map(\.id) == [payment.id])

        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: payment.id, excludedFromAnalytics: true)
        ])
        await list.load()
        await detail.load()
        #expect(list.latestOccurrenceDates[commitment.id] == nil)
        #expect(detail.paidTransactions.isEmpty)
    }

    @Test("Zahlungsplan: gespeicherte Zuordnung mit Fehler beim Nachladen ist ein Ladefehler")
    func fixkostenAssignSeparatesReloadFailure() async throws {
        let base = try AppDependencies.inMemory()
        let repository = FailableRecurringCommitmentRepository(base: base.recurringCommitmentRepository)
        let dependencies = base.replacing(commitments: repository)
        let commitment = RecurringCommitment(
            name: "Strom", merchantKey: "STROMANBIETER", direction: .expense, cadence: .monthly,
            amountPolicy: .fixed, expectedAmount: 60, currency: .eur
        )
        try await repository.upsert([commitment])
        let txn = transaction(merchant: "Irgendwas", amount: -61)
        try await dependencies.transactionRepository.upsert([txn])
        let model = FixkostenDetailModel(commitment: commitment, dependencies: dependencies)
        await model.load()

        await repository.setFailing([.addOccurrence])
        await model.assign(txn)
        #expect(model.actionError != nil)
        #expect(model.loadState == .loaded)

        await repository.setFailing([.occurrences])
        await model.assign(txn)
        #expect(model.actionError == nil)
        #expect(model.loadState.failureMessage != nil)

        // Erneut angetippt: keine zweite Zuordnung, Entfernen räumt ganz auf.
        await repository.setFailing([])
        await model.assign(txn)
        #expect(model.loadState == .loaded)
        #expect(try await repository.occurrences(commitmentID: commitment.id).count == 1)
        await repository.setFailing([.occurrences])
        await model.unassign(transactionID: txn.id)
        #expect(model.actionError == nil)
        #expect(model.loadState.failureMessage != nil)
        #expect(try await base.recurringCommitmentRepository.occurrences(commitmentID: commitment.id).isEmpty)
    }

    @Test("Belege: ablegen, auflisten, löschen; Datei liegt im Belegordner")
    func attachmentsRoundTrip() async throws {
        let dependencies = try AppDependencies.inMemory()
        let txn = transaction()
        try await dependencies.transactionRepository.upsert([txn])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AttachmentModel-\(UUID().uuidString)")
        let base = root.appendingPathComponent("Attachments")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Rechnung.pdf")
        try Data("%PDF-1.4 test".utf8).write(to: source)

        let model = TransactionAttachmentModel(transactionID: txn.id, dependencies: dependencies, baseDirectory: base)
        await model.load()
        #expect(model.loadState == .loaded)
        #expect(model.attachments.isEmpty)

        await model.importFile(source)
        #expect(model.actionError == nil)
        let attachment = try #require(model.attachments.first)
        #expect(attachment.fileName == "Rechnung.pdf")
        #expect(attachment.mimeType == "application/pdf")
        let stored = try #require(model.existingFileURL(for: attachment))
        #expect(stored.path.hasPrefix(base.path))

        await model.delete(attachment)
        #expect(model.attachments.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: stored.path))

        // Rückgängig legt Datei und Eintrag wieder ab, mit demselben Inhalt.
        #expect(model.lastRemoved?.attachment.id == attachment.id)
        await model.undoDelete()
        #expect(model.actionError == nil)
        #expect(model.lastRemoved == nil)
        let restored = try #require(model.attachments.first)
        #expect(restored.id == attachment.id)
        #expect(restored.fileName == "Rechnung.pdf")
        let restoredURL = try #require(model.existingFileURL(for: restored))
        #expect(try Data(contentsOf: restoredURL) == Data("%PDF-1.4 test".utf8))
    }

    @Test("Belege: nur PDF und Bilder werden beim Ziehen angenommen")
    func attachmentDropFilter() {
        #expect(TransactionAttachmentModel.isSupportedFile(URL(fileURLWithPath: "/tmp/a.PDF")))
        #expect(TransactionAttachmentModel.isSupportedFile(URL(fileURLWithPath: "/tmp/a.heic")))
        #expect(!TransactionAttachmentModel.isSupportedFile(URL(fileURLWithPath: "/tmp/a.zip")))
        #expect(!TransactionAttachmentModel.isSupportedFile(URL(string: "https://example.com/a.pdf")!))
    }
}
