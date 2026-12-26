import CryptoKit
import Foundation
import Testing

@testable import FinanceTracker

@Suite("TransactionFingerprinter")
struct TransactionFingerprinterTests {
    private let accountID = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    private let bookingDate = Date(timeIntervalSince1970: 1_750_000_000)

    /// Fingerprints sind gespeichert und dienen der Deduplizierung:
    /// Das Format darf sich nicht ändern.
    @Test("Fingerprint-Format bleibt stabil")
    func stableFormat() {
        #expect(TransactionFingerprinter.fingerprint(
            source: .demo,
            accountID: accountID,
            bookingDate: bookingDate,
            amount: Money(amount: Decimal(string: "-43.27")!, currency: .eur),
            merchantOrDescription: "REWE SAGT DANKE"
        ) == "7d0ee49bdbdbc6108058e78539757db6b2355241143ed1bbce3ab91a2509072e")
    }

    @Test("Text ist case- und whitespace-insensitiv")
    func textNormalization() {
        let a = TransactionFingerprinter.fingerprint(
            source: .demo,
            accountID: accountID,
            bookingDate: bookingDate,
            amount: Money(amount: -10, currency: .eur),
            merchantOrDescription: "rewe  sagt   danke!!!"
        )
        let b = TransactionFingerprinter.fingerprint(
            source: .demo,
            accountID: accountID,
            bookingDate: bookingDate,
            amount: Money(amount: -10, currency: .eur),
            merchantOrDescription: "REWE SAGT DANKE"
        )

        #expect(a == b)
    }

    @Test("Unterschiedliche Quelle erzeugt anderen Fingerprint")
    func differentSource() {
        let a = TransactionFingerprinter.fingerprint(
            source: .genericCSV,
            accountID: accountID,
            bookingDate: bookingDate,
            amount: Money(amount: -10, currency: .eur),
            merchantOrDescription: "X"
        )
        let b = TransactionFingerprinter.fingerprint(
            source: .openBanking,
            accountID: accountID,
            bookingDate: bookingDate,
            amount: Money(amount: -10, currency: .eur),
            merchantOrDescription: "X"
        )

        #expect(a != b)
    }

    @Test("Gleicher Betrag in unterschiedlicher Währung erzeugt anderen Fingerprint")
    func differentCurrency() {
        let a = TransactionFingerprinter.fingerprint(
            source: .demo,
            accountID: accountID,
            bookingDate: bookingDate,
            amount: Money(amount: -10, currency: .eur),
            merchantOrDescription: "X"
        )
        let b = TransactionFingerprinter.fingerprint(
            source: .demo,
            accountID: accountID,
            bookingDate: bookingDate,
            amount: Money(amount: -10, currency: .usd),
            merchantOrDescription: "X"
        )

        #expect(a != b)
    }

    @Test("Beträge werden kanonisch serialisiert ohne Identitätsrundung")
    func canonicalAmounts() {
        func fp(_ amount: Decimal) -> String {
            TransactionFingerprinter.fingerprint(
                source: .genericCSV,
                accountID: accountID,
                bookingDate: bookingDate,
                amount: Money(amount: amount, currency: .eur),
                merchantOrDescription: "X"
            )
        }

        #expect(fp(10) == fp(Decimal(string: "10.00")!))
        #expect(fp(10) != fp(Decimal(string: "10.004")!))
        #expect(fp(-43.270) == fp(Decimal(string: "-43.27")!))
        #expect(TransactionFingerprinter.canonicalAmount(Money(amount: Decimal(string: "-5.00")!, currency: .eur)) == "-5")
        #expect(TransactionFingerprinter.canonicalAmount(Money(amount: Decimal(string: "0.00")!, currency: .eur)) == "0")
    }

    /// Fingerprints sind gespeichert: Die Schreibweise darf sich nie ändern.
    @Test("Hex-Text der Prüfsumme bleibt wie mit String(format:)")
    func hexStringMatchesFormat() {
        let inputs = (0..<64).map { Data("Zeile \($0)".utf8) }
        for data in inputs {
            #expect(SHA256.hexString(of: data) == SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
    }
}
