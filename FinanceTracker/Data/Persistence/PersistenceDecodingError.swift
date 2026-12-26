import Foundation

enum PersistenceDecodingError: LocalizedError, Equatable, Sendable {
    case unknownEnum(field: String, raw: String)
    case invalidAmount(field: String, raw: String)
    case unknownStatus(raw: String)
    case unknownSource(raw: String)
    case unknownConditionType(raw: String)
    case invalidJSON(field: String)
    case unknownCollectionOverrideDecision(raw: String)
    case invalidTransactionCollection
    case invalidSharedExpenseShare(field: String, raw: String)

    /// Nennt nur das Feld: Der Text landet auch in Logs, der gespeicherte
    /// Wert (Betrag, Name) gehört dort nicht hin.
    var errorDescription: String? {
        switch self {
        case .invalidAmount(let field, _):
            String(localized: "In der Datenbank ist ein Betrag nicht lesbar (\(field)).")
        case .unknownEnum(let field, _), .invalidJSON(let field), .invalidSharedExpenseShare(let field, _):
            Self.unreadable(field)
        case .unknownStatus: Self.unreadable("Transaction.status")
        case .unknownSource: Self.unreadable("Transaction.source")
        case .unknownConditionType: Self.unreadable("CategoryRule.condition")
        case .unknownCollectionOverrideDecision: Self.unreadable("TransactionCollectionOverride.decision")
        case .invalidTransactionCollection: Self.unreadable("TransactionCollection")
        }
    }

    private static func unreadable(_ field: String) -> String {
        String(localized: "In der Datenbank ist ein Wert nicht lesbar (\(field)).")
    }
}
