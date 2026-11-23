import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("BankProviderRouting")
struct BankProviderRoutingTests {
    private func makeConnection(provider: ConnectionProvider) -> Connection {
        Connection(
            id: UUID(),
            userID: UUID(),
            provider: provider,
            providerConnectionID: "session-1",
            institutionID: "DE|VR Bank Beispiel",
            status: .active,
            consentExpiresAt: nil,
            lastSuccessfulSyncAt: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
    }

    @Test("Enable-Banking-Connection erhält den Enable-Banking-Provider")
    func enableBankingConnectionResolvesEnableBankingProvider() {
        let factory: any BankProviderResolving = EnableBankingProviderFactory(
            redirectURL: EnableBankingProviderFactory.defaultRedirectURL,
            credentialStore: InMemoryEnableBankingCredentialStore(
                applicationID: "app-id",
                privateKeyPEM: "key"
            )
        )

        let provider = factory.makeBankDataProvider(for: makeConnection(provider: .enablebanking))
        #expect(provider.identifier == ConnectionProvider.enablebanking.rawValue)
        #expect(factory.makeBankDataProvider().identifier == ConnectionProvider.enablebanking.rawValue)
    }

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
