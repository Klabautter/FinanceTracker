import Foundation

protocol BankProviderResolving: Sendable {
    func makeBankDataProvider() -> any BankDataProvider
    /// Muss eine Anforderung sein (nicht nur eine Erweiterung): Sonst ruft
    /// ein Aufruf über `any BankProviderResolving` immer den Default auf,
    /// und das Routing nach `Connection.provider` greift nicht.
    func makeBankDataProvider(for connection: Connection) -> any BankDataProvider
}

extension BankProviderResolving {
    func makeBankDataProvider(for connection: Connection) -> any BankDataProvider {
        makeBankDataProvider()
    }
}
