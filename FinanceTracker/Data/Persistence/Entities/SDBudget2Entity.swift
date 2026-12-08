import Foundation
import SwiftData

/// Budget 2.0 Persistenz (Roadmap #96–99, Milestone F).
/// Bewusst eine NEUE Klasse (statt SDBudgetEntity zu modifizieren):
/// Nur der Budget-Teil wechselt beim Store-Upgrade den Hash: alle anderen
/// Entities bleiben hash-stabil, damit bestehende Stores sauber migrieren.
@Model
final class SDBudget2Entity {
    @Attribute(.unique) var id: UUID
    var name: String
    var systemIconName: String
    var amountValue: String
    var currencyRaw: String
    var periodPolicyRaw: String          // "calendarMonth" | "salaryCycle"
    var startDay: Int                    // calendarMonth(startDay:)
    var salaryIncomeID: UUID?            // salaryCycle(...)
    var categoryIDsJSON: Data            // [UUID]
    var tagIDsJSON: Data?                // [UUID]
    var accountIDsJSON: Data?            // [UUID]
    var rolloverRaw: String              // BudgetRolloverPolicy
    var includeInForecast: Bool
    var enabled: Bool
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID,
        name: String,
        systemIconName: String,
        amountValue: String,
        currencyRaw: String,
        periodPolicyRaw: String,
        startDay: Int,
        salaryIncomeID: UUID?,
        categoryIDsJSON: Data,
        tagIDsJSON: Data?,
        accountIDsJSON: Data?,
        rolloverRaw: String,
        includeInForecast: Bool,
        enabled: Bool,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.name = name
        self.systemIconName = systemIconName
        self.amountValue = amountValue
        self.currencyRaw = currencyRaw
        self.periodPolicyRaw = periodPolicyRaw
        self.startDay = startDay
        self.salaryIncomeID = salaryIncomeID
        self.categoryIDsJSON = categoryIDsJSON
        self.tagIDsJSON = tagIDsJSON
        self.accountIDsJSON = accountIDsJSON
        self.rolloverRaw = rolloverRaw
        self.includeInForecast = includeInForecast
        self.enabled = enabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

extension SDBudget2Entity {
    convenience init(from budget: Budget) {
        self.init(
            id: budget.id,
            name: budget.name,
            systemIconName: budget.systemIconName,
            amountValue: NSDecimalNumber(decimal: budget.amount).stringValue,
            currencyRaw: budget.currency.rawValue,
            periodPolicyRaw: budget.periodPolicy.storageKey,
            startDay: budget.periodPolicy.startDay ?? 1,
            salaryIncomeID: budget.periodPolicy.salaryIncomeID,
            categoryIDsJSON: JSONCoding.encodeUUIDs(budget.categoryIDs),
            tagIDsJSON: budget.tagIDs.isEmpty ? nil : JSONCoding.encodeUUIDs(budget.tagIDs),
            accountIDsJSON: budget.accountIDs.isEmpty ? nil : JSONCoding.encodeUUIDs(budget.accountIDs),
            rolloverRaw: budget.rolloverPolicy.rawValue,
            includeInForecast: budget.includeInForecast,
            enabled: budget.enabled,
            createdAt: budget.createdAt ?? Date(),
            updatedAt: budget.updatedAt
        )
    }

    func update(from budget: Budget) {
        name = budget.name
        systemIconName = budget.systemIconName
        amountValue = NSDecimalNumber(decimal: budget.amount).stringValue
        currencyRaw = budget.currency.rawValue
        periodPolicyRaw = budget.periodPolicy.storageKey
        startDay = budget.periodPolicy.startDay ?? 1
        salaryIncomeID = budget.periodPolicy.salaryIncomeID
        categoryIDsJSON = JSONCoding.encodeUUIDs(budget.categoryIDs)
        tagIDsJSON = budget.tagIDs.isEmpty ? nil : JSONCoding.encodeUUIDs(budget.tagIDs)
        accountIDsJSON = budget.accountIDs.isEmpty ? nil : JSONCoding.encodeUUIDs(budget.accountIDs)
        rolloverRaw = budget.rolloverPolicy.rawValue
        includeInForecast = budget.includeInForecast
        enabled = budget.enabled
        updatedAt = budget.updatedAt
    }

    /// Leere Felder sind leere Mengen; unlesbares JSON ist ein Fehler (§23).
    private static func uuids(_ json: Data?, field: String) throws -> Set<UUID> {
        guard let json, !json.isEmpty else { return [] }
        guard let decoded = JSONCoding.decodeUUIDs(json) else {
            throw PersistenceDecodingError.invalidJSON(field: field)
        }
        return Set(decoded)
    }

    private static func rollover(_ raw: String) throws -> BudgetRolloverPolicy {
        guard let policy = BudgetRolloverPolicy(rawValue: raw) else {
            throw PersistenceDecodingError.unknownEnum(field: "Budget.rollover", raw: raw)
        }
        return policy
    }

    func toDomain() throws -> Budget {
        guard let amount = Decimal.strictPersistence(amountValue) else {
            throw PersistenceDecodingError.invalidAmount(field: "budgetAmount", raw: amountValue)
        }
        // Unbekannte Perioden oder ein Gehaltszyklus ohne Einnahme sind
        // korrupt: kein stiller Rückfall auf den Kalendermonat (§23).
        let period: BudgetPeriodPolicy
        switch periodPolicyRaw {
        case "calendarMonth":
            period = .calendarMonth(startDay: max(1, min(28, startDay)))
        case "salaryCycle":
            guard let salaryIncomeID else {
                throw PersistenceDecodingError.unknownEnum(field: "Budget.salaryIncomeID", raw: "nil")
            }
            period = .salaryCycle(recurringIncomeID: salaryIncomeID)
        default:
            throw PersistenceDecodingError.unknownEnum(field: "Budget.periodPolicy", raw: periodPolicyRaw)
        }

        return Budget(
            id: id,
            name: name,
            systemIconName: systemIconName,
            amount: amount,
            currency: CurrencyCode(currencyRaw),
            periodPolicy: period,
            categoryIDs: try Self.uuids(categoryIDsJSON, field: "Budget.categoryIDs"),
            tagIDs: try Self.uuids(tagIDsJSON, field: "Budget.tagIDs"),
            accountIDs: try Self.uuids(accountIDsJSON, field: "Budget.accountIDs"),
            rolloverPolicy: try Self.rollover(rolloverRaw),
            includeInForecast: includeInForecast,
            enabled: enabled,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }
}

enum JSONCoding {
    static func encodeUUIDs(_ ids: Set<UUID>) -> Data {
        (try? JSONEncoder().encode(Array(ids))) ?? Data("[]".utf8)
    }

    static func encodeUUIDs(_ ids: [UUID]) -> Data {
        (try? JSONEncoder().encode(ids)) ?? Data("[]".utf8)
    }

    static func decodeUUIDs(_ data: Data?) -> [UUID]? {
        guard let data, !data.isEmpty else { return nil }
        return try? JSONDecoder().decode([UUID].self, from: data)
    }
}

extension BudgetPeriodPolicy {
    var storageKey: String {
        switch self {
        case .calendarMonth: "calendarMonth"
        case .salaryCycle: "salaryCycle"
        }
    }

    var startDay: Int? {
        if case .calendarMonth(let startDay) = self { return startDay }
        return nil
    }

    var salaryIncomeID: UUID? {
        if case .salaryCycle(let id) = self { return id }
        return nil
    }
}
