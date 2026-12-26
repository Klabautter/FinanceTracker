import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("CommandPalette")
struct CommandPaletteTests {
    @Test("Konten/Kategorien/Tags filtern nach Query")
    func staticFiltering() async throws {
        let dependencies = try AppDependencies.inMemory()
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
        let dependencies = try AppDependencies.inMemory()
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

        let results = try await model.transactionEntries(query: "rewe")
        #expect(results.count == 1)
        #expect(results.first?.title == "REWE")

        let empty = try await model.transactionEntries(query: "")
        #expect(empty.isEmpty)
    }

    @Test("Transaktions-Subtitle maskiert Betrag bei Privacy ON")
    func transactionSubtitlePrivacy() async throws {
        let dependencies = try AppDependencies.inMemory()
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

        let results = try await model.transactionEntries(query: "billa")
        #expect(results.count == 1)
        let subtitle = try #require(results.first?.subtitle)
        #expect(subtitle.contains("•••"))
        #expect(!subtitle.contains("12,34"))
        #expect(!subtitle.contains("12.34"))
    }

    @Test("Bereiche werden auch mit Leerzeichen am Ende gefunden")
    func navigationIgnoresSurroundingSpaces() throws {
        let model = CommandPaletteModel(dependencies: try AppDependencies.inMemory(), privacyState: PrivacyPresentationState())
        let title = AppSection.budgets.title
        #expect(model.navigationEntries(query: "\(title) ", reviewCount: nil).contains { $0.kind == .section(.budgets) })
    }

    @Test("„Keine Treffer“ nur nach vollständiger Suche, nie nach einem Fehler")
    func failuresAreNotReportedAsNoMatches() async throws {
        let base = try AppDependencies.inMemory()
        let accounts = SwitchableAccountRepository(base: base.accountRepository, failsReads: true)
        let model = CommandPaletteModel(
            dependencies: base.replacing(accounts: accounts), privacyState: PrivacyPresentationState()
        )
        await model.loadStaticEntries()
        await model.search("qqq")
        #expect(model.loadState.failureMessage != nil)
        #expect(!model.hasNoMatches(query: "qqq", reviewCount: nil))

        accounts.failsReads = false
        await model.loadStaticEntries()
        #expect(model.hasNoMatches(query: "qqq", reviewCount: nil))
        model.resetSearch()
        #expect(!model.hasNoMatches(query: "qqq", reviewCount: nil))

        let failingSearch = CommandPaletteModel(
            dependencies: base.replacing(transactions: PageFailingTransactionRepository(base: base.transactionRepository)),
            privacyState: PrivacyPresentationState()
        )
        await failingSearch.loadStaticEntries()
        await failingSearch.search("qqq")
        #expect(failingSearch.searchState.failureMessage != nil)
        #expect(!failingSearch.hasNoMatches(query: "qqq", reviewCount: nil))
    }
}
