import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("CommandPalette")
struct CommandPaletteTests {
    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    @Test("Konten/Kategorien/Tags filtern nach Query")
    func staticFiltering() async throws {
        let dependencies = try makeDependencies()
        let model = CommandPaletteModel(dependencies: dependencies, privacyState: PrivacyPresentationState())

        try await dependencies.accountRepository.upsert([
            Account(name: "Girokonto", type: .checking, currency: .eur, source: .demo)
        ])
        try await dependencies.categoryRepository.upsert([
            Category(name: "Lebensmittel", systemIconName: "cart")
        ])
        try await dependencies.tagRepository.upsert([
            Tag(name: "Italien 2026", colorToken: .blue)
        ])
        await model.loadStaticEntries()

        #expect(model.accountEntries(query: "giro").count == 1)
        #expect(model.accountEntries(query: "xyz").isEmpty)
        #expect(model.categoryEntries(query: "lebens").count == 1)
        #expect(model.tagEntries(query: "italien").count == 1)
    }

    @Test("Transaktions-Suche läuft über DB-Pushdown")
    func transactionSearch() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let model = CommandPaletteModel(dependencies: dependencies, privacyState: PrivacyPresentationState())

        try await dependencies.accountRepository.upsert([
            Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        ])
        let account = try #require(await dependencies.accountRepository.accounts().first)
        let calendar = Calendar(identifier: .gregorian)
        try await dependencies.transactionRepository.upsert([
            Transaction(
                id: UUID(), accountID: account.id, source: .demo, externalID: "cp-1",
                status: .booked, kind: .purchase,
                amount: Money(amount: -Decimal(string: "12.34")!, currency: .eur),
                bookedAt: calendar.date(byAdding: .day, value: -1, to: Date()),
                rawDescription: "REWE 42",
                rawMerchantName: "REWE", merchantDisplayName: "REWE"
            )
        ])

        let results = await model.transactionEntries(query: "rewe")
        #expect(results.count == 1)
        #expect(results.first?.title == "REWE")

        let empty = await model.transactionEntries(query: "")
        #expect(empty.isEmpty)
    }

    @Test("Transaktions-Subtitle maskiert Betrag bei Privacy ON")
    func transactionSubtitlePrivacy() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let privacy = PrivacyPresentationState()
        privacy.hidesAmounts = true
        let model = CommandPaletteModel(dependencies: dependencies, privacyState: privacy)

        try await dependencies.accountRepository.upsert([
            Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        ])
        let account = try #require(await dependencies.accountRepository.accounts().first)
        let calendar = Calendar(identifier: .gregorian)
        try await dependencies.transactionRepository.upsert([
            Transaction(
                id: UUID(), accountID: account.id, source: .demo, externalID: "cp-privacy-1",
                status: .booked, kind: .purchase,
                amount: Money(amount: -Decimal(string: "12.34")!, currency: .eur),
                bookedAt: calendar.date(byAdding: .day, value: -1, to: Date()),
                rawDescription: "BILLA 7",
                rawMerchantName: "BILLA", merchantDisplayName: "BILLA"
            )
        ])

        let results = await model.transactionEntries(query: "billa")
        #expect(results.count == 1)
        let subtitle = try #require(results.first?.subtitle)
        #expect(subtitle.contains("•••"))
        #expect(!subtitle.contains("12,34"))
        #expect(!subtitle.contains("12.34"))
    }
}
