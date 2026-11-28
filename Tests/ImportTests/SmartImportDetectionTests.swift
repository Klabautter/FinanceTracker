import Foundation
import Testing

@testable import FinanceTracker

@Suite("SmartImportDetection")
struct SmartImportDetectionTests {
    @Test("Inhaltsbasierte Erkennung liest Tabellen mit unbekannten Spaltennamen automatisch")
    func infersColumnsFromContentWithoutStandardHeaders() async throws {
        let csv = """
        Wann;Was;Wieviel;Einheit;RefCode
        05.08.2026;Kaffee Bar;-4,80;EUR;tx-abc12345
        06.08.2026;Supermarkt;-33,10;EUR;tx-def67890
        07.08.2026;Erstattung;12,00;EUR;tx-ghi13579
        """
        let file = ImportFile(fileName: "export.csv", data: Data(csv.utf8))
        let provider = GenericCSVProvider(fallbackCurrency: .eur)

        #expect(try await provider.canHandle(file))
        let parsed = try await provider.parse(file)
        #expect(parsed.issues.isEmpty)
        #expect(parsed.transactions.count == 3)
        #expect(parsed.transactions.map(\.amount) == [
            Money(amount: Decimal(string: "-4.80")!, currency: .eur),
            Money(amount: Decimal(string: "-33.10")!, currency: .eur),
            Money(amount: Decimal(string: "12.00")!, currency: .eur)
        ])
        #expect(parsed.transactions.map(\.rawDescription) == ["Kaffee Bar", "Supermarkt", "Erstattung"])
        #expect(parsed.transactions.map(\.externalID) == ["tx-abc12345", "tx-def67890", "tx-ghi13579"])
    }

    @Test("Inhaltsbasierte Erkennung unterscheidet vorzeichenbehafteten Betrag von positivem Lauf-Saldo")
    func distinguishesSignedAmountFromPositiveRunningBalance() async throws {
        let csv = """
        ColA;ColB;ColC;ColD
        2026-10-01;Bäckerei;-5.40;1200.00
        2026-10-02;Gehalt;2500.00;3700.00
        2026-10-03;Miete;-950.00;2750.00
        """
        let file = ImportFile(fileName: "bank.csv", data: Data(csv.utf8))
        let provider = GenericCSVProvider(fallbackCurrency: .eur)

        #expect(try await provider.canHandle(file))
        let parsed = try await provider.parse(file)
        #expect(parsed.transactions.map(\.amount.amount) == [
            Decimal(string: "-5.40")!,
            Decimal(string: "2500.00")!,
            Decimal(string: "-950.00")!
        ])
    }

    @Test("Mehrdeutige unbenannte Geldspalten werden strikt abgelehnt statt geraten")
    func rejectsAmbiguousUnlabeledMoneyColumns() async throws {
        let csv = """
        ColA;ColB;ColC;ColD
        2026-10-01;Händler A;-10.00;-11.20
        2026-10-02;Händler B;-20.00;-22.40
        """
        let file = ImportFile(fileName: "ambiguous.csv", data: Data(csv.utf8))
        let provider = GenericCSVProvider(fallbackCurrency: .eur)

        #expect(try await provider.canHandle(file) == false)
    }

    @Test("Nicht erkannte Dateien zeigen in ImportModel eine klare Ablehnung statt Spalten-Dialog")
    @MainActor
    func rejectsUnsupportedFileWithClearMessage() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .csvImport)
        try await dependencies.accountRepository.upsert([account])

        let model = ImportModel(dependencies: dependencies)
        await model.loadAccounts()

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("not-a-statement-\(UUID().uuidString).csv")
        try Data("SpalteA;SpalteB\nHallo;Welt\n".utf8).write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        await model.prepareFile(at: tempURL)
        if case .failed(let message) = model.phase {
            #expect(message.contains("Kontoauszug"))
        } else {
            Issue.record("Erwartete klare Ablehnung (.failed), erhalten: \(model.phase)")
        }
    }

    @Test("ImportAccountMatcher erkennt das Zielkonto eindeutig über Name oder Karten-Endziffern")
    func matchesTargetAccountByFilenameOrLast4() {
        let etherfi = Account(name: "ether.fi Karte", type: .cryptoCard, currency: .eur, maskedIdentifier: "•••• 0716", source: .csvImport)
        let dkb = Account(name: "DKB Giro", type: .checking, currency: .eur, ibanLast4: "4821", source: .csvImport)
        let revolutEUR = Account(name: "Revolut EUR", type: .checking, currency: .eur, source: .csvImport)
        let revolutUSD = Account(name: "Revolut USD", type: .checking, currency: .usd, source: .csvImport)
        let accounts = [etherfi, dkb, revolutEUR, revolutUSD]

        let byName = ImportFile(fileName: "etherfi-card-statement_2026-10-01.pdf", data: Data("plain".utf8))
        #expect(ImportAccountMatcher.matchAccountID(for: byName, accounts: accounts) == etherfi.id)

        let byLast4 = ImportFile(fileName: "umsaetze_4821_oktober.csv", data: Data("plain".utf8))
        #expect(ImportAccountMatcher.matchAccountID(for: byLast4, accounts: accounts) == dkb.id)

        // Zwei Revolut-Konten ohne Währungshinweis: nicht raten.
        let ambiguous = ImportFile(fileName: "revolut-export-2026.csv", data: Data("plain".utf8))
        #expect(ImportAccountMatcher.matchAccountID(for: ambiguous, accounts: accounts) == nil)
    }

    @Test("ImportResult enthält den frühesten und spätesten Buchungstag des Imports")
    func importResultIncludesBookedDateRange() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let account = Account(name: "Karte", type: .creditCard, currency: .eur, source: .csvImport)
        try await dependencies.accountRepository.upsert([account])

        let csv = """
        Date,Description,Amount
        2026-10-01,Spar,-11.12
        2026-10-22,Alza,-32.77
        """
        let pipeline = ImportPipeline(
            providers: dependencies.importProviders,
            transactionRepository: dependencies.transactionRepository,
            importBatchRepository: dependencies.importBatchRepository,
            accountRepository: dependencies.accountRepository,
            fallbackCurrency: .eur
        )
        let result = try await pipeline.run(ImportFile(fileName: "oct.csv", data: Data(csv.utf8)), into: account.id)
        #expect(result.importedCount == 2)
        let earliest = try #require(result.earliestTransactionDate)
        let latest = try #require(result.latestTransactionDate)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        #expect(calendar.component(.month, from: earliest) == 10)
        #expect(calendar.component(.day, from: earliest) == 1)
        #expect(calendar.component(.month, from: latest) == 10)
        #expect(calendar.component(.day, from: latest) == 22)
    }
}
