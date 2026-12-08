import Foundation
import SwiftUI
import Testing

@testable import FinanceTracker

/// Priorität 3 des Konsistenz-Audits: Löschweg für Oberkategorien,
/// einheitliche Fehlerbenennung, gemeinsame Chip-Flächen und Beträge im
/// Kurzbefehl wie in der App.
@MainActor
@Suite("Prio3DesignHygiene")
struct Prio3DesignHygieneTests {
    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    // MARK: - Oberkategorie mit Unterkategorien

    @Test("Oberkategorie mit Unterkategorien: keine Lösch-Rückfrage, sondern ein Hinweis")
    func parentWithChildrenIsBlockedBeforeTheDialog() async throws {
        let dependencies = try makeDependencies()
        let parent = FinanceTracker.Category(name: "Essen", systemIconName: "fork.knife")
        let child = FinanceTracker.Category(name: "Restaurant", systemIconName: "cup.and.saucer", parentID: parent.id)
        let lonelyParent = FinanceTracker.Category(name: "Reisen", systemIconName: "airplane")
        try await dependencies.categoryRepository.upsert([parent, child, lonelyParent])
        let model = CategoriesModel(dependencies: dependencies)
        await model.load()

        #expect(model.subcategories(of: parent).map(\.id) == [child.id])
        #expect(model.requestDeletion(of: parent) == false)
        let block = try #require(model.deletionBlock)
        #expect(block.reason == .hasSubcategories)
        #expect(block.message.contains("Restaurant"))
        #expect(model.actionError == nil)

        model.dismissDeletionBlocked()
        // Unterkategorie und Oberkategorie ohne Kinder: die Rückfrage darf erscheinen.
        #expect(model.requestDeletion(of: child))
        #expect(model.requestDeletion(of: lonelyParent))
        #expect(model.deletionBlock == nil)
    }

    @Test("Auch der Verschiebe-Weg löscht keine Oberkategorie mit Unterkategorien")
    func reassignPathKeepsParentWithChildren() async throws {
        let dependencies = try makeDependencies()
        let parent = FinanceTracker.Category(name: "Essen", systemIconName: "fork.knife")
        let childA = FinanceTracker.Category(name: "Restaurant", systemIconName: "cup.and.saucer", parentID: parent.id)
        let childB = FinanceTracker.Category(name: "Lebensmittel", systemIconName: "cart", parentID: parent.id)
        let target = FinanceTracker.Category(name: "Freizeit", systemIconName: "figure.walk")
        try await dependencies.categoryRepository.upsert([parent, childA, childB, target])
        let model = CategoriesModel(dependencies: dependencies)
        await model.load()

        await model.delete(parent, reassignTo: target.id)

        #expect(model.deletionBlock?.reason == .hasSubcategories)
        #expect(model.actionError == nil)
        #expect(try await dependencies.categoryRepository.category(id: parent.id) != nil)
        #expect(try await dependencies.categoryRepository.category(id: childA.id)?.parentID == parent.id)
    }

    // MARK: - Fehlerbenennung (AGENTS #37)

    @Test("Konto-Editor: Eingabefehler stehen in actionError")
    func accountEditorUsesActionError() async throws {
        let dependencies = try makeDependencies()
        var draft = AccountEditorDraft(editing: nil, transactionCount: 0, baseCurrency: .eur)
        draft.name = "   "
        let model = AccountEditorModel(dependencies: dependencies, draft: draft)
        #expect(await model.save() == false)
        #expect(model.actionError != nil)

        model.draft.name = "Geldbeutel"
        #expect(await model.save())
        #expect(model.actionError == nil)
    }

    // MARK: - Chip-Flächen

    @Test("Chip-Flächen: neutral leiser als Spur, getönt am kräftigsten")
    func chipFillTokens() {
        #expect(AppFill.subtleOpacity < AppFill.trackOpacity)
        #expect(AppFill.trackOpacity < AppFill.tintedOpacity)
        #expect(AppFill.tintedOpacity <= 0.2)
        #expect(AppFill.subtle == Color.primary.opacity(AppFill.subtleOpacity))
        #expect(AppFill.track == Color.primary.opacity(AppFill.trackOpacity))
        #expect(AppFill.tinted(Color.red) == Color.red.opacity(AppFill.tintedOpacity))
    }

    // MARK: - Kurzbefehl

    @Test("Kurzbefehl formatiert Beträge wie die App (typografisches Minus)")
    func intentUsesMoneyFormatter() {
        let summary = MonthSummary(spending: 0, available: nil, currency: .eur)
        let locale = Locale(identifier: "de_DE")
        let negative = summary.formatted(Decimal(string: "-12.5")!, locale: locale)
        #expect(negative == MoneyFormatter.decimalString(Decimal(string: "-12.5")!, currency: .eur, locale: locale))
        #expect(negative.contains(MoneyFormatter.minusSign))
        #expect(!negative.contains("-"))
    }
}
