import Foundation
import Testing

@testable import FinanceTracker

/// Kartenabrechnungen schreiben Käufe positiv, Kontoauszüge negativ.
@Suite("Sicht der Beträge: Konto oder Karte")
struct AmountConventionTests {
    private func parse(_ csv: String, choice: AmountConvention? = nil) async throws -> ProviderParseResult {
        try await GenericCSVProvider().with(amountConvention: choice)
            .parse(ImportFile(fileName: "umsatz.csv", data: Data(csv.utf8)))
    }

    private func amounts(_ result: ProviderParseResult) -> [Decimal] { result.transactions.map(\.amount.amount) }

    @Test("Karte mit Arten: Käufe gehen ab, Zahlung und Erstattung kommen an")
    func cardWithTypes() async throws {
        let result = try await parse("""
        Date,Description,Type,Amount
        2026-05-02,Musterladen,Purchase,24.90
        2026-05-03,Cafe Muster,Purchase,4.20
        2026-05-04,Danke,Payment,-250.00
        2026-05-05,Musterladen,Refund,-10.00
        2026-05-06,Jahresgebuehr,Fee,30.00
        """)
        #expect(amounts(result) == [Decimal(string: "-24.9")!, Decimal(string: "-4.2")!, 250, 10, -30])
        #expect(result.transactions.map(\.kind) == [.purchase, .purchase, .transfer, .refund, .fee])
        #expect(result.ambiguousDirectionExample == nil)
    }

    @Test("Konto mit denselben Arten bleibt, wie es ist")
    func accountWithTypes() async throws {
        let result = try await parse("""
        Date,Description,Type,Amount
        2026-05-02,Musterladen,Purchase,-24.90
        2026-05-04,Vermieter,Payment,-250.00
        2026-05-05,Musterladen,Refund,10.00
        """)
        #expect(amounts(result) == [Decimal(string: "-24.9")!, -250, 10])
        #expect(result.transactions.map(\.kind) == [.purchase, .purchase, .refund])
    }

    @Test("Ohne Arten: überwiegend positive Beträge ergeben eine Frage, die Antwort dreht die Datei")
    func undecidedFileAsks() async throws {
        let csv = """
        Date,Description,Amount
        2026-05-02,Musterladen,24.90
        2026-05-03,Cafe Muster,4.20
        2026-05-04,Danke fuer die Zahlung,-29.10
        """
        let open = try await parse(csv)
        #expect(open.ambiguousDirectionExample == ImportedDirectionExample(
            label: "Musterladen", amount: Money(amount: Decimal(string: "24.9")!, currency: .eur)
        ))

        let card = try await parse(csv, choice: .card)
        #expect(card.ambiguousDirectionExample == nil)
        #expect(card.usedSavedFormat)
        #expect(amounts(card) == [Decimal(string: "-24.9")!, Decimal(string: "-4.2")!, Decimal(string: "29.1")!])

        let account = try await parse(csv, choice: .account)
        #expect(account.ambiguousDirectionExample == nil)
        #expect(amounts(account) == [Decimal(string: "24.9")!, Decimal(string: "4.2")!, Decimal(string: "-29.1")!])
    }

    @Test("Ein üblicher Kontoauszug ohne Arten fragt nicht nach")
    func ordinaryAccountDoesNotAsk() async throws {
        let result = try await parse("""
        Date,Description,Amount
        2026-05-02,Musterladen,-24.90
        2026-05-03,Cafe Muster,-4.20
        2026-05-04,Gehalt Muster GmbH,2000.00
        """)
        #expect(result.ambiguousDirectionExample == nil)
        #expect(amounts(result) == [Decimal(string: "-24.9")!, Decimal(string: "-4.2")!, 2000])
    }

    @Test("Ein ausdrückliches Plus ist ein Geldeingang, auch wenn nichts abgeht")
    func explicitPlusIsIncoming() async throws {
        let result = try await parse("""
        Date,Description,Amount
        2026-05-02,Zinsen April,+4.20
        2026-05-03,Sparrate,+100.00
        """)
        #expect(result.ambiguousDirectionExample == nil)
        #expect(amounts(result) == [Decimal(string: "4.2")!, 100])
    }

    @Test("Plus an lauter Käufen widerspricht sich: die Datei fragt nach")
    func plusOnPurchasesAsks() async throws {
        let result = try await parse("""
        Date,Description,Type,Amount
        2026-05-02,Musterladen,Purchase,+24.90
        2026-05-03,Cafe Muster,Purchase,+4.20
        """)
        #expect(result.ambiguousDirectionExample != nil)
    }

    @Test("Offene Kartenschuld als Saldo: zählt als Minus auf dem Konto")
    func debtBalance() async throws {
        let result = try await parse("""
        Date,Description,Type,Amount,Balance
        2026-05-02,Musterladen,Purchase,20.00,120.00
        2026-05-03,Cafe Muster,Purchase,5.00,125.00
        2026-05-04,Danke,Payment,-100.00,25.00
        """)
        #expect(amounts(result) == [-20, -5, 100])
        #expect(result.transactions.map(\.balanceAfter) == [-120, -125, -25])
    }

    @Test("Fallender Kontostand belegt die Kartensicht auch ohne Arten")
    func fallingBalance() async throws {
        let result = try await parse("""
        Date,Description,Amount,Balance
        2026-05-02,Musterladen,20.00,80.00
        2026-05-03,Cafe Muster,5.00,75.00
        2026-05-04,Aufgeladen,-100.00,175.00
        """)
        #expect(result.ambiguousDirectionExample == nil)
        #expect(amounts(result) == [-20, -5, 100])
        #expect(result.transactions.map(\.balanceAfter) == [80, 75, 175])
    }

    @Test("Nur Gutschriften sind gekennzeichnet: der Rest sind Käufe")
    func markedCredits() async throws {
        let result = try await parse("""
        Date,Description,Amount
        2026-05-02,Musterladen,24.90
        2026-05-04,Danke,100.00 CR
        """)
        #expect(amounts(result) == [Decimal(string: "-24.9")!, 100])
    }

    @Test("Vorschau: Import bleibt gesperrt, bis die Frage beantwortet ist; die Antwort gilt beim nächsten Mal")
    @MainActor
    func previewRemembersAnswer() async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Karte", type: .creditCard, currency: .eur, source: .csvImport)
        try await dependencies.accountRepository.upsert([account])
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func file(_ day: String) throws -> URL {
            let url = folder.appending(path: "karte-\(day).csv")
            try Data("""
            Date,Description,Amount
            2026-05-\(day),Musterladen,24.90
            2026-05-\(day),Cafe Muster,4.20
            2026-05-\(day),Danke fuer die Zahlung,-29.10
            """.utf8).write(to: url)
            return url
        }
        let model = ImportModel(dependencies: dependencies)
        await model.loadAccounts()
        model.selectTargetAccount(account.id)
        await model.prepareFile(at: try file("14"))
        #expect(model.preparedImport?.canCommit == false)

        await model.applyAmountConvention(.card)
        #expect(model.preparedImport?.canCommit == true)
        #expect(model.previewTransactions.count { $0.amount.isNegative } == 2)

        model.reset()
        await model.prepareFile(at: try file("19"))
        #expect(model.preparedImport?.canCommit == true)
        #expect(model.previewTransactions.count { $0.amount.isNegative } == 2)
    }
}
