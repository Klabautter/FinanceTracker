import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("TransactionSplitEditing")
struct TransactionSplitEditingTests {
    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    private func parent(amount: Decimal = -85) -> Transaction {
        Transaction(
            accountID: UUID(),
            source: .demo,
            externalID: "split-edit-parent",
            status: .booked,
            kind: .purchase,
            amount: Money(amount: amount, currency: .eur),
            bookedAt: Date(),
            rawDescription: "Einkauf",
            rawMerchantName: "Einkauf",
            merchantDisplayName: "Einkauf"
        )
    }

    @Test("Edit-Format ist locale-sicher und enthält kein Währungssymbol")
    func editableAmountRoundtrip() {
        let value = Decimal(string: "1234.50")!
        let german = TransactionSplitEditorModel.editableAmountString(
            value,
            locale: Locale(identifier: "de_DE")
        )
        let english = TransactionSplitEditorModel.editableAmountString(
            value,
            locale: Locale(identifier: "en_US")
        )

        #expect(german == "1234,50")
        #expect(english == "1234.50")
        #expect(!german.contains("€"))
        #expect(TransactionSplitEditorModel.parseAmountText(german) == value)
        #expect(TransactionSplitEditorModel.parseAmountText(english) == value)
        #expect(TransactionSplitEditorModel.parseAmountText("12 €") == nil)
        // Der Tausenderpunkt der Sprache ist kein Dezimaltrenner.
        #expect(TransactionSplitEditorModel.parseAmountText("1.500", locale: Locale(identifier: "de_DE")) == 1500)
        #expect(TransactionSplitEditorModel.parseAmountText("1,500", locale: Locale(identifier: "en_US")) == 1500)
    }

    @Test("Ungültige Texteingabe wird nicht als 0 übernommen und löscht keinen Bestand")
    func invalidInputPreservesStoredLines() async throws {
        let dependencies = try makeDependencies()
        let transaction = parent()
        let existing = [
            TransactionSplitLine(parentTransactionID: transaction.id, amount: 60),
            TransactionSplitLine(parentTransactionID: transaction.id, amount: 25)
        ]
        try await dependencies.transactionRepository.upsert([transaction])
        try await dependencies.transactionSplitRepository.upsert(existing)

        let model = TransactionSplitEditorModel(
            parent: transaction,
            dependencies: dependencies,
            locale: Locale(identifier: "de_DE")
        )
        await model.load()
        let firstID = try #require(model.lines.first?.id)
        let originalAmount = try #require(model.lines.first?.amount)

        model.setAmountText("ungültig", for: firstID)

        #expect(model.lines.first?.amount == originalAmount)
        #expect(!model.canSave)
        #expect(await model.save() == false)
        let stored = try await dependencies.transactionSplitRepository.splitLines(
            parentTransactionID: transaction.id
        )
        #expect(Set(stored.map(\.id)) == Set(existing.map(\.id)))
    }

    @Test("Entfernte Positionen werden erst nach vollständiger Validierung ersetzt")
    func validatedReplacement() async throws {
        let dependencies = try makeDependencies()
        let transaction = parent()
        let existing = [
            TransactionSplitLine(parentTransactionID: transaction.id, amount: 60),
            TransactionSplitLine(parentTransactionID: transaction.id, amount: 25)
        ]
        try await dependencies.transactionRepository.upsert([transaction])
        try await dependencies.transactionSplitRepository.upsert(existing)

        let model = TransactionSplitEditorModel(parent: transaction, dependencies: dependencies)
        await model.load()
        model.removeLines(at: IndexSet(integer: 1))
        let remainingID = try #require(model.lines.first?.id)
        model.setAmountText("85,00", for: remainingID)

        #expect(model.canSave)
        #expect(await model.save())
        let stored = try await dependencies.transactionSplitRepository.splitLines(
            parentTransactionID: transaction.id
        )
        #expect(stored.count == 1)
        #expect(stored.first?.id == remainingID)
        #expect(stored.first?.amount == 85)
    }

    @Test("Im Split angelegte Kategorie steht sofort allen Positionen zur Wahl")
    func createdCategoryIsOffered() async throws {
        let dependencies = try makeDependencies()
        let transaction = parent()
        try await dependencies.transactionRepository.upsert([transaction])
        let model = TransactionSplitEditorModel(parent: transaction, dependencies: dependencies)
        await model.load()

        let created = Category(name: "AWS", systemIconName: "server.rack")
        model.categoryCreated(created)
        model.categoryCreated(created)

        #expect(model.leafCategories.filter { $0.id == created.id }.count == 1)
        #expect(model.leafCategories.map(\.name) == model.leafCategories.map(\.name).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        })
    }

    @Test("replaceAll ersetzt bestehende, entfernte und neue Split-Positionen atomar")
    func atomicReplaceAllUpdatesDeletesAndInserts() async throws {
        let dependencies = try makeDependencies()
        let transaction = parent(amount: -100)
        let kept = TransactionSplitLine(parentTransactionID: transaction.id, amount: 60, note: "Alt")
        let removed = TransactionSplitLine(parentTransactionID: transaction.id, amount: 40, note: "Weg")
        try await dependencies.transactionRepository.upsert([transaction])
        try await dependencies.transactionSplitRepository.upsert([kept, removed])

        let updatedKept = TransactionSplitLine(id: kept.id, parentTransactionID: transaction.id, amount: 70, note: "Neu")
        let added = TransactionSplitLine(parentTransactionID: transaction.id, amount: 30, note: "Dazu")
        try await dependencies.transactionSplitRepository.replaceAll(
            parentTransactionID: transaction.id,
            with: [updatedKept, added]
        )

        let stored = try await dependencies.transactionSplitRepository.splitLines(parentTransactionID: transaction.id)
        #expect(stored.count == 2)
        #expect(stored.first { $0.id == kept.id }?.amount == 70)
        #expect(stored.first { $0.id == kept.id }?.note == "Neu")
        #expect(stored.first { $0.id == added.id }?.amount == 30)
        #expect(!stored.contains { $0.id == removed.id })
    }

    @Test("AppBootstrapper wirft AppBootstrapError.storageUnavailable bei echtem Ladefehler")
    func bootstrapperFailureThrowsStorageUnavailable() async {
        struct Boom: Error {}
        let bootstrapper = AppBootstrapper(factory: { throw Boom() })
        await #expect(throws: AppBootstrapError.storageUnavailable) {
            _ = try await bootstrapper.readyDependencies()
        }
        guard case .failed(let message) = bootstrapper.state else {
            Issue.record("Expected failed state")
            return
        }
        #expect(ErrorStateText(message: message, fallbackTitle: "").detail != nil)
    }
}
