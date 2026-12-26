import Foundation
import SwiftData

@Model
final class SDBudgetAmountHistoryEntity {
    @Attribute(.unique) var id: UUID
    var budgetID: UUID
    var periodStart: Date
    var amountValue: String
    var currencyRaw: String
    var createdAt: Date

    init(id: UUID, budgetID: UUID, periodStart: Date, amountValue: String, currencyRaw: String, createdAt: Date) {
        self.id = id
        self.budgetID = budgetID
        self.periodStart = periodStart
        self.amountValue = amountValue
        self.currencyRaw = currencyRaw
        self.createdAt = createdAt
    }
}

extension SDBudgetAmountHistoryEntity {
    convenience init(from history: BudgetAmountHistory) {
        self.init(
            id: history.id,
            budgetID: history.budgetID,
            periodStart: history.periodStart,
            amountValue: NSDecimalNumber(decimal: history.amount).stringValue,
            currencyRaw: history.currency.rawValue,
            createdAt: Date()
        )
    }

    func toDomain() throws -> BudgetAmountHistory {
        guard let amount = Decimal.strictPersistence(amountValue) else {
            throw PersistenceDecodingError.invalidAmount(field: "historyAmount", raw: amountValue)
        }
        return BudgetAmountHistory(
            id: id,
            budgetID: budgetID,
            periodStart: periodStart,
            amount: amount,
            currency: try Self.validatedCurrency(currencyRaw)
        )
    }

    /// ISO-4217-Form (drei Buchstaben A–Z). Alles andere ist korrupt und
    /// wird nie still durch eine Standardwährung ersetzt (Regeln 17/23).
    static func validatedCurrency(_ raw: String) throws -> CurrencyCode {
        let isValid = raw.count == 3 && raw.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) }
        guard isValid else {
            throw PersistenceDecodingError.unknownEnum(field: "BudgetAmountHistory.currency", raw: raw)
        }
        return CurrencyCode(raw)
    }
}
