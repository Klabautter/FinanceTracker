import Foundation
import Testing

@testable import FinanceTracker

/// Prio 4 (Mutationsnachweis): Der Leaf-/Kinder-Schutz von `DeleteCategory`
/// muss im Use Case selbst greifen. Die Persistenz wirft denselben Fehler und
/// hat ihn bisher verdeckt; hier läuft der Use Case gegen ein Repository OHNE
/// eigenen Schutz.
@Suite("Prio4 Evidence: Domain")
struct Prio4EvidenceDomainTests {
    /// Kategorie-Repository ohne fachliche Prüfung: löscht alles, was es
    /// bekommt, und merkt sich jeden Löschaufruf.
    private actor UnguardedCategoryRepository: CategoryRepository {
        private var stored: [FinanceTracker.Category]
        private(set) var deleteCalls: [(id: UUID, reassignTo: UUID?)] = []

        init(_ categories: [FinanceTracker.Category]) {
            stored = categories
        }

        func categories() async throws -> [FinanceTracker.Category] { stored }
        func category(id: UUID) async throws -> FinanceTracker.Category? { stored.first { $0.id == id } }
        func upsert(_ categories: [FinanceTracker.Category]) async throws { stored += categories }
        func deleteAll() async throws { stored = [] }
        func usageCounts() async throws -> [UUID: Int] { [:] }

        func delete(id: UUID, reassignTo newCategoryID: UUID?) async throws {
            deleteCalls.append((id, newCategoryID))
            stored.removeAll { $0.id == id }
        }

        var deleteCallCount: Int { deleteCalls.count }
    }

    private struct EmptyBudgetRepository: BudgetRepository {
        func budgets() async throws -> [Budget] { [] }
        func budget(id: UUID) async throws -> Budget? { nil }
        func upsert(_ budgets: [Budget]) async throws {}
        func delete(id: UUID) async throws {}
        func deleteAll() async throws {}
        func amountHistory(budgetID: UUID?) async throws -> [BudgetAmountHistory] { [] }
        func upsertAmountHistory(_ entry: BudgetAmountHistory) async throws {}
    }

    private let parent = FinanceTracker.Category(name: "Parent", systemIconName: "folder")
    private let otherLeaf = FinanceTracker.Category(name: "Other", systemIconName: "tag")

    private var child: FinanceTracker.Category {
        FinanceTracker.Category(name: "Child", systemIconName: "tag", parentID: parent.id)
    }

    @Test("S2: Eine Kategorie mit Unterkategorien lehnt der Use Case selbst ab")
    func useCaseRejectsParentWithoutPersistenceGuard() async throws {
        let repository = UnguardedCategoryRepository([parent, child, otherLeaf])
        let delete = DeleteCategory(categoryRepository: repository, budgetRepository: EmptyBudgetRepository())

        await #expect(throws: DeleteCategoryError.hasChildren) {
            try await delete(parent.id, reassignTo: nil)
        }
        await #expect(throws: DeleteCategoryError.hasChildren) {
            try await delete(parent.id, reassignTo: otherLeaf.id)
        }
        #expect(await repository.deleteCallCount == 0)
        #expect(try await repository.categories().count == 3)
    }

    @Test("S2: Ziel einer Umhängung muss eine Leaf-Kategorie sein, geprüft im Use Case")
    func useCaseRejectsNonLeafTargetWithoutPersistenceGuard() async throws {
        let childCategory = child
        let repository = UnguardedCategoryRepository([parent, childCategory, otherLeaf])
        let delete = DeleteCategory(categoryRepository: repository, budgetRepository: EmptyBudgetRepository())

        // Ziel mit Kindern, das Ziel selbst und ein unbekanntes Ziel.
        for target in [parent.id, otherLeaf.id, UUID()] {
            await #expect(throws: DeleteCategoryError.invalidReassignmentTarget) {
                try await delete(otherLeaf.id, reassignTo: target)
            }
        }
        #expect(await repository.deleteCallCount == 0)

        // Gegenprobe: Ein gültiges Leaf-Ziel erreicht das Repository.
        try await delete(childCategory.id, reassignTo: otherLeaf.id)
        #expect(await repository.deleteCallCount == 1)
    }
}
