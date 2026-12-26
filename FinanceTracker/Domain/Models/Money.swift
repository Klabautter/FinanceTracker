import Foundation

struct Money: Hashable, Codable, Sendable {
    let amount: Decimal
    let currency: CurrencyCode

    var isNegative: Bool { amount < 0 }
    var isPositive: Bool { amount > 0 }
}

extension Money {
    static func +(lhs: Money, rhs: Money) -> Money {
        precondition(lhs.currency == rhs.currency, "Cannot add \(lhs.currency) and \(rhs.currency)")
        return Money(amount: lhs.amount + rhs.amount, currency: lhs.currency)
    }
}
