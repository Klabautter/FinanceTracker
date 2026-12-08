import Foundation
import Testing

@testable import FinanceTracker

/// Prio 2 / Paket A: strikte Zahlenleser und Vorrang der Nutzerentscheidungen
/// beim Verknüpfen eigener Umbuchungen (Regeln 17, 22, 23, 27).
@Suite("Prio2 Domain-Integrität")
struct Prio2DomainIntegrityTests {

    // MARK: - Eingabe-Parser

    @Test("Eingabe-Parser verwirft Buchstaben in oder an der Zahl")
    func inputParserRejectsLetters() {
        #expect(DecimalParser.parse("12abc34") == nil)
        #expect(DecimalParser.parse("12abc") == nil)
        #expect(DecimalParser.parse("abc12") == nil)
        #expect(DecimalParser.parse("1x2,50") == nil)
        #expect(DecimalParser.parse("12-3") == nil)
    }

    @Test("Eingabe-Parser akzeptiert weiter Währungszeichen, Codes und Tausendergruppen")
    func inputParserKeepsCurrencyAffixes() {
        #expect(DecimalParser.parse("500,00 €") == Decimal(string: "500.00"))
        #expect(DecimalParser.parse("€500") == 500)
        #expect(DecimalParser.parse("$12.34") == Decimal(string: "12.34"))
        #expect(DecimalParser.parse("-12,30 €") == Decimal(string: "-12.30"))
        #expect(DecimalParser.parse("\u{2212}12,30 €") == Decimal(string: "-12.30"))
        #expect(DecimalParser.parse("-€12") == -12)
        #expect(DecimalParser.parse("500 EUR") == 500)
        #expect(DecimalParser.parse("1 234,56") == Decimal(string: "1234.56"))
        #expect(DecimalParser.parse("1.234,56") == Decimal(string: "1234.56"))
        #expect(DecimalParser.parse("1.500", decimalSeparator: ",") == 1500)
    }

    // MARK: - Persistenz-Parser

    @Test("Strikter Persistenz-Parser liest nur kanonische Dezimalzahlen")
    func strictPersistenceParser() {
        #expect(Decimal.strictPersistence("-12.30") == Decimal(string: "-12.30"))
        #expect(Decimal.strictPersistence("0") == 0)
        #expect(Decimal.strictPersistence("+3.5") == Decimal(string: "3.5"))
        #expect(Decimal.strictPersistence("850") == 850)
    }

    @Test("Strikter Persistenz-Parser schneidet korrupte Werte nicht ab",
          arguments: ["12abc", "1,5", "", "-", ".5", "12.", "1.2.3", "NaN", "1e5", " 12", "12 ", "--1", "€12"])
    func strictPersistenceRejectsCorruptValues(raw: String) {
        #expect(Decimal.strictPersistence(raw) == nil)
    }

    // MARK: - LinkOwnTransfers

    private func transaction(amount: Decimal, excluded: Bool = false) -> Transaction {
        Transaction(
            accountID: UUID(),
            source: .openBanking,
            kind: amount < 0 ? .purchase : .income,
            amount: Money(amount: amount, currency: .eur),
            bookedAt: Date(timeIntervalSince1970: 1_790_000_000),
            categoryID: Category.transfers.id,
            excludedFromAnalytics: excluded
        )
    }

    @Test("Manuelle Art-Korrektur und Ausschluss nehmen Buchungen aus der Umbuchungs-Automatik")
    func userDecisionsAreExcluded() {
        let free = transaction(amount: -100)
        let overridden = transaction(amount: -50)
        let excludedByAnnotation = transaction(amount: 50)
        let excludedLegacy = transaction(amount: 100, excluded: true)
        let reincluded = transaction(amount: 25, excluded: true)

        let result = LinkOwnTransfers.excludingUserDecisions(
            [free, overridden, excludedByAnnotation, excludedLegacy, reincluded],
            annotations: [
                TransactionAnnotation(transactionID: overridden.id, manualKindOverride: .purchase),
                TransactionAnnotation(transactionID: excludedByAnnotation.id, excludedFromAnalytics: true),
                // Die Annotation ist die effektive Nutzersemantik: wieder einbezogen.
                TransactionAnnotation(transactionID: reincluded.id, excludedFromAnalytics: false)
            ]
        )

        #expect(Set(result.map(\.id)) == [free.id, reincluded.id])
    }

    @Test("Ohne Annotationen bleiben alle einbezogenen Buchungen Kandidaten (Rohwerte unverändert)")
    func withoutAnnotationsNothingChanges() {
        let debit = transaction(amount: -100)
        let credit = transaction(amount: 100)
        let result = LinkOwnTransfers.excludingUserDecisions([debit, credit], annotations: [])
        #expect(result == [debit, credit])
    }
}
