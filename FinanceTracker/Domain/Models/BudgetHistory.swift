import Foundation

/// Budget-History (Roadmap #99): Betrag ab einem Tag. Welcher Eintrag in
/// einem Zeitraum gilt, entscheidet `Budget.limit(in:history:)`.
struct BudgetAmountHistory: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    let budgetID: UUID
    /// Tag, an dem der Betrag festgelegt wurde. Einträge bis Version 0.9.2
    /// tragen stattdessen den Ersten des Monats: Fiel in denselben Monat ein
    /// Gehalt, ist nicht mehr bekannt, ob die Änderung davor oder danach kam.
    var periodStart: Date
    var amount: Decimal
    var currency: CurrencyCode

    init(id: UUID = UUID(), budgetID: UUID, periodStart: Date, amount: Decimal, currency: CurrencyCode = .eur) {
        self.id = id
        self.budgetID = budgetID
        self.periodStart = periodStart
        self.amount = amount
        self.currency = currency
    }
}
