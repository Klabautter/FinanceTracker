import Foundation
import Testing

@testable import FinanceTracker

@Suite("GroupExpense")
struct GroupExpenseTests {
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
