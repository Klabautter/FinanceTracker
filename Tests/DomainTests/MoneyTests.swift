import Foundation
import Testing

@testable import FinanceTracker

@Suite("Money")
struct MoneyTests {
    @Test("Addition gleicher Währung summiert Beträge")
    func addition() {
        let a = Money(amount: Decimal(string: "10.50")!, currency: .eur)
        let b = Money(amount: Decimal(string: "4.25")!, currency: .eur)

        let result = a + b

        #expect(result.amount == Decimal(string: "14.75")!)
        #expect(result.currency == .eur)
    }
}

@Suite("CurrencyCode")
struct CurrencyCodeTests {
    @Test("Währungscodes werden normalisiert (Großbuchstaben)")
    func normalization() {
        #expect(CurrencyCode("eur") == .eur)
        #expect(CurrencyCode("Usd").rawValue == "USD")
    }
}
