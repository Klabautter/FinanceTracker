import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

@MainActor
@Suite("DirectRepositoryLookups")
struct DirectRepositoryLookupsTests {

    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    @Test("account(id:) liefert gezielt und nil bei Unbekannt")
    func directLookups() async throws {
        let dependencies = try makeDependencies()

        try await dependencies.accountRepository.upsert([
            Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        ])
        let account = try #require(await dependencies.accountRepository.accounts().first)

        #expect(try await dependencies.accountRepository.account(id: account.id)?.name == "Giro")

        // Unbekannte IDs → nil (kein Crash, kein Full-Scan-Verhalten sichtbar).
        #expect(try await dependencies.accountRepository.account(id: UUID()) == nil)
    }

    @Test("Category-Usage-Counts zählen Zuordnungen ohne Full-Domain-Load")
    func categoryUsageCounts() async throws {
        let dependencies = try makeDependencies()
        try await dependencies.accountRepository.upsert([
            Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        ])
        let account = try #require(await dependencies.accountRepository.accounts().first)

        let food = Category(name: "Lebensmittel", systemIconName: "cart")
        let rent = Category(name: "Miete", systemIconName: "house")
        try await dependencies.categoryRepository.upsert([food, rent])

        func expense(_ categoryID: UUID?) -> Transaction {
            Transaction(
                id: UUID(),
                accountID: account.id,
                source: .demo,
                externalID: UUID().uuidString,
                status: .booked,
                kind: .purchase,
                amount: Money(amount: -Decimal(10), currency: .eur),
                bookedAt: Date(),
                rawDescription: "Händler",
                rawMerchantName: "Händler",
                merchantDisplayName: "Händler",
                categoryID: categoryID
            )
        }

        try await dependencies.transactionRepository.upsert([
            expense(food.id),
            expense(food.id),
            expense(food.id),
            expense(rent.id),
            expense(nil)
        ])

        let counts = try await dependencies.categoryRepository.usageCounts()
        #expect(counts[food.id] == 3)
        #expect(counts[rent.id] == 1)
        #expect(counts.count == 2) // ohne Kategorie nicht gezählt
    }
}

// Lesehelfer für Tests: Die App lädt immer die ganze Liste.
extension CategoryRepository {
    func category(id: UUID) async throws -> FinanceTracker.Category? { try await categories().first { $0.id == id } }
}

extension MerchantRepository {
    func merchant(id: UUID) async throws -> Merchant? { try await merchants().first { $0.id == id } }
}

extension CategoryRuleRepository {
    func rule(id: UUID) async throws -> CategoryRule? { try await rules().first { $0.id == id } }
}

extension BudgetRepository {
    func budget(id: UUID) async throws -> Budget? { try await budgets().first { $0.id == id } }
}

extension RecurringCommitmentRepository {
    func commitment(id: UUID) async throws -> RecurringCommitment? { try await commitments().first { $0.id == id } }
}

extension TransactionCollectionOverrideRepository {
    func override(collectionID: UUID, transactionID: UUID) async throws -> TransactionCollectionOverride? {
        try await overrides(collectionID: collectionID).first { $0.transactionID == transactionID }
    }
}

extension TransactionSplitRepository {
    /// Ersetzt die Aufteilung jeder genannten Buchung.
    func replaceAll(_ lines: [TransactionSplitLine]) async throws {
        for (parentID, group) in Dictionary(grouping: lines, by: \.parentTransactionID) {
            try await replaceAll(parentTransactionID: parentID, with: group)
        }
    }
}
