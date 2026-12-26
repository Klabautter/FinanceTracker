import Foundation

/// Eine Split-Position einer Transaktion (Roadmap #68).
/// Währung = immer die Währung der Parent-Transaktion.
struct TransactionSplitLine: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    let parentTransactionID: UUID
    /// Positiver Betrag in Parent-Währung (Roadmap #69).
    var amount: Decimal
    var categoryID: UUID?
    var note: String?

    init(
        id: UUID = UUID(),
        parentTransactionID: UUID,
        amount: Decimal,
        categoryID: UUID? = nil,
        note: String? = nil
    ) {
        self.id = id
        self.parentTransactionID = parentTransactionID
        self.amount = amount
        self.categoryID = categoryID
        self.note = note
    }
}

enum TransactionSplitValidator {
    /// Roadmap #69: Summe der Split-Beträge muss exakt dem Betrags-Betrag
    /// der Parent-Transaktion entsprechen (Decimal-Arithmetik).
    static func isValid(lines: [TransactionSplitLine], parent: Transaction) -> Bool {
        lines.allSatisfy { $0.amount > 0 }
            && lines.reduce(Decimal(0)) { $0 + $1.amount } == abs(parent.amount.amount)
    }
}

/// Category selection follows split attribution; a split replaces its parent's category.
enum TransactionCategoryScope {
    static func projectingAmounts(
        transactions: [Transaction],
        splitLines: [TransactionSplitLine],
        categoryIDs: Set<UUID>
    ) -> [Transaction] {
        guard !categoryIDs.isEmpty else { return transactions }
        let byParent = Dictionary(grouping: splitLines, by: \.parentTransactionID)
        return transactions.compactMap { transaction in
            guard let lines = byParent[transaction.id], !lines.isEmpty else {
                return transaction.categoryID.map { categoryIDs.contains($0) } == true ? transaction : nil
            }
            let selected = lines.filter { $0.categoryID.map { categoryIDs.contains($0) } == true }
            guard !selected.isEmpty else { return nil }
            var projected = transaction
            let sign: Decimal = transaction.amount.amount < 0 ? -1 : 1
            let selectedAmount = selected.reduce(Decimal.zero) { $0 + $1.amount }
            projected.amount = Money(amount: sign * selectedAmount, currency: transaction.amount.currency)
            // Der Gegenwert in Originalwährung gehört zur ganzen Buchung: Er
            // schrumpft mit dem Anteil, sonst rechnete die Umrechnung für
            // jeden Teil den vollen Gegenwert an.
            let parentMagnitude = abs(transaction.amount.amount)
            if let original = transaction.originalAmount, parentMagnitude != 0 {
                projected.originalAmount = original * selectedAmount / parentMagnitude
            }
            return projected
        }
    }
}
