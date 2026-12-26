import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("BankProviderRouting")
struct BankProviderRoutingTests {
    @Test("EnableBankingDateCodec parst Datums- und Zeitstempelformate strikt")
    func dateCodecParsesValidFormats() {
        #expect(EnableBankingDateCodec.parse("2026-08-20") != nil)
        #expect(EnableBankingDateCodec.parse("2026-08-20T12:34:56Z") != nil)
        #expect(EnableBankingDateCodec.parse("2026-08-20T12:34:56.123456Z") != nil)
        #expect(EnableBankingDateCodec.parse("2026-02-30") == nil)
        #expect(EnableBankingDateCodec.parse("") == nil)
        #expect(EnableBankingDateCodec.parse(nil) == nil)
    }

    @Test("URLSessionTransport setzt explizite Timeouts und deaktiviert den Cache")
    func urlSessionTransportConfiguresTimeouts() {
        let config = URLSessionTransport.session.configuration
        #expect(config.urlCache == nil)
        #expect(config.timeoutIntervalForRequest == 30)
        #expect(config.timeoutIntervalForResource == 120)
    }
}
