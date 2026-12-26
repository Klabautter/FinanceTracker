import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("TransactionSplit")
struct TransactionSplitTests {
    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    private func parentTxn(amount: Decimal) -> Transaction {
        Transaction(
            id: UUID(),
            accountID: UUID(),
            source: .demo,
            externalID: "split-parent",
            status: .booked,
            kind: .purchase,
            amount: Money(amount: amount, currency: .eur),
            bookedAt: Date(),
            rawDescription: "REWE Großkauf",
            rawMerchantName: "REWE",
            merchantDisplayName: "REWE"
        )
    }

    @Test("Invariant: Summe muss Parent-Betrag exakt ergeben")
    func invariant() {
        let parent = parentTxn(amount: -Decimal(string: "85.00")!)
        let cat1 = UUID()

        let valid = TransactionSplitValidator.isValid(
            lines: [
                TransactionSplitLine(parentTransactionID: parent.id, amount: Decimal(string: "60.00")!, categoryID: cat1),
                TransactionSplitLine(parentTransactionID: parent.id, amount: Decimal(string: "25.00")!)
            ],
            parent: parent
        )
        #expect(valid)

        let invalid = TransactionSplitValidator.isValid(
            lines: [
                TransactionSplitLine(parentTransactionID: parent.id, amount: Decimal(string: "60.00")!),
                TransactionSplitLine(parentTransactionID: parent.id, amount: Decimal(string: "10.00")!)
            ],
            parent: parent
        )
        #expect(!invalid)

        let negative = TransactionSplitValidator.isValid(
            lines: [TransactionSplitLine(parentTransactionID: parent.id, amount: Decimal(-5))],
            parent: parent
        )
        #expect(!negative)
    }

    @Test("Persistenz-Roundtrip: Speichern, laden, ersetzen")
    func persistenceRoundtrip() async throws {
        let dependencies = try makeDependencies()
        let parent = parentTxn(amount: -Decimal(string: "85.00")!)
        try await dependencies.transactionRepository.upsert([parent])

        let lines = [
            TransactionSplitLine(parentTransactionID: parent.id, amount: Decimal(string: "60.00")!),
            TransactionSplitLine(parentTransactionID: parent.id, amount: Decimal(string: "25.00")!, note: "Drogerie")
        ]
        try await dependencies.transactionSplitRepository.replaceAll(lines)

        let loaded = try await dependencies.transactionSplitRepository.splitLines(parentTransactionID: parent.id)
        #expect(loaded.count == 2)
        #expect(loaded.reduce(into: Decimal(0)) { $0 += $1.amount } == Decimal(string: "85.00")!)

        // Ersetzen
        try await dependencies.transactionSplitRepository.deleteAll(parentTransactionID: parent.id)
        let replacement = [TransactionSplitLine(parentTransactionID: parent.id, amount: Decimal(string: "85.00")!)]
        try await dependencies.transactionSplitRepository.replaceAll(replacement)

        let afterReplace = try await dependencies.transactionSplitRepository.splitLines(parentTransactionID: parent.id)
        #expect(afterReplace.count == 1)
        #expect(afterReplace.first?.amount == Decimal(string: "85.00")!)

        // Parent bleibt unverändert
        let parentReloaded = try #require(await dependencies.transactionRepository.transaction(id: parent.id))
        #expect(parentReloaded.amount.amount == Decimal(string: "-85.00")!)
    }

    @Test("Budget-Integration: Split-Lines zählen, Parent nicht (#71)")
    func budgetCountsSplitLines() {
        let calculator = BudgetCalculator()
        let calendar = Calendar(identifier: .gregorian)
        let start = calendar.date(from: calendar.dateComponents([.year, .month], from: Date()))!
        let monthInterval = DateInterval(start: start, end: calendar.date(byAdding: .month, value: 1, to: start)!)

        let catLebensmittel = UUID()
        let catDrogerie = UUID()
        let budgetLebensmittel = Budget(name: "Lebensmittel", amount: 100, categoryIDs: [catLebensmittel])
        let budgetDrogerie = Budget(name: "Drogerie", amount: 50, categoryIDs: [catDrogerie])

        let parent = Transaction(
            id: UUID(),
            accountID: UUID(),
            source: .demo,
            externalID: "split-b",
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -Decimal(string: "85.00")!, currency: .eur),
            bookedAt: Date(),
            rawDescription: "REWE",
            rawMerchantName: "REWE",
            merchantDisplayName: "REWE",
            categoryID: catLebensmittel
        )

        let lines = [
            TransactionSplitLine(parentTransactionID: parent.id, amount: Decimal(string: "60.00")!, categoryID: catLebensmittel),
            TransactionSplitLine(parentTransactionID: parent.id, amount: Decimal(string: "25.00")!, categoryID: catDrogerie)
        ]

        let progresses = calculator.progress(
            budgets: [budgetLebensmittel, budgetDrogerie],
            transactions: [parent],
            monthInterval: monthInterval,
            calendar: calendar,
            splitLines: lines
        )

        let lebensmittel = progresses.first { $0.budget.categoryIDs == [catLebensmittel] }
        let drogerie = progresses.first { $0.budget.categoryIDs == [catDrogerie] }

        #expect(lebensmittel?.spent == Decimal(string: "60.00")!)
        #expect(drogerie?.spent == Decimal(string: "25.00")!)
    }
}
