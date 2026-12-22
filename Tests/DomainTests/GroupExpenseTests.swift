import Foundation
import Testing

@testable import FinanceTracker

@Suite("GroupExpense")
struct GroupExpenseTests {
    private func share(
        paidBy: String = "Alex",
        owedBy: String = "Mara",
        amount: Decimal = 30,
        currency: CurrencyCode = .eur,
        settled: Bool = false
    ) throws -> SharedExpenseShare {
        try SharedExpenseShare(
            transactionID: UUID(),
            paidBy: paidBy,
            owedBy: owedBy,
            shareAmount: amount,
            shareCurrency: currency,
            settled: settled
        )
    }

    @Test("Validierung: leere Teilnehmer und Null-Anteile abgelehnt")
    func validation() {
        #expect(throws: GroupExpenseValidationError.self) {
            _ = try SharedExpenseShare(
                transactionID: UUID(), paidBy: " ", owedBy: "Mara",
                shareAmount: 10, shareCurrency: .eur
            )
        }
        #expect(throws: GroupExpenseValidationError.self) {
            _ = try SharedExpenseShare(
                transactionID: UUID(), paidBy: "Alex", owedBy: "Alex",
                shareAmount: 10, shareCurrency: .eur
            )
        }
        #expect(throws: GroupExpenseValidationError.self) {
            _ = try SharedExpenseShare(
                transactionID: UUID(), paidBy: "Alex", owedBy: "Mara",
                shareAmount: 0, shareCurrency: .eur
            )
        }
    }
}
