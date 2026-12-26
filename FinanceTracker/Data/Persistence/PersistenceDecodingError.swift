import Foundation

enum PersistenceDecodingError: Error, Equatable, Sendable {
    case unknownEnum(field: String, raw: String)
    case invalidAmount(field: String, raw: String)
    case unknownStatus(raw: String)
    case unknownSource(raw: String)
    case unknownConditionType(raw: String)
    case invalidJSON(field: String)
    case unknownCollectionOverrideDecision(raw: String)
    case invalidTransactionCollection
    case invalidSharedExpenseShare(field: String, raw: String)
}
