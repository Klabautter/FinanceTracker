import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("ImportModel")
struct ImportModelTests {
    private func makeModelWithAccount() async throws -> (AppDependencies, ImportModel) {
        let dependencies = try AppDependencies.inMemory()
        try await dependencies.accountRepository.upsert([
            Account(name: "Kartenkonto", type: .creditCard, currency: .eur, source: .csvImport)
        ])
        let model = ImportModel(dependencies: dependencies)
        await model.loadAccounts()
        try #require(model.selectedAccountID != nil)
        return (dependencies, model)
    }

    private func writeTempCSV(_ name: String, _ content: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString).csv")
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private var initialCSV: String {
        """
        timestamp,type,description,status,amount,currency,card,card holder name,original amount,original currency,cashback earned,cashback currency,category,spending mode
        2026-08-23 09:10:38 UTC,card_spend,MCDONALDS 155,PENDING,18.3,EUR,0000,TEST USER,18.3,EUR,0.55,EUR,Food,Direct Pay
        2026-07-31 06:46:57 UTC,card_spend,SP OPTIMIZE.BIKE,CLEARED,16.49,EUR,0000,TEST USER,16.49,EUR,0.49,EUR,Transport,Direct Pay
        """
    }

    private var updateOnlyCSV: String {
        """
        timestamp,type,description,status,amount,currency,card,card holder name,original amount,original currency,cashback earned,cashback currency,category,spending mode
        2026-08-24 18:00:00 UTC,card_spend,MCDONALDS 155,CLEARED,18.3,EUR,0000,TEST USER,18.3,EUR,0.55,EUR,Food,Direct Pay
        2026-07-31 06:46:57 UTC,card_spend,SP OPTIMIZE.BIKE,CLEARED,16.49,EUR,0000,TEST USER,16.49,EUR,0.49,EUR,Transport,Direct Pay
        """
    }

    @Test("Unbekannte Buchungsart: Zuordnung wird pro Konto gespeichert und beim nächsten Import angewendet")
    func unknownTypeMeaningIsRemembered() async throws {
        let defaultsKey = "importTypeMeaningsByAccount"
        let previous = UserDefaults.standard.object(forKey: defaultsKey)
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: defaultsKey) }

        let (_, model) = try await makeModelWithAccount()
        let csv = """
        date,type,description,amount,currency
        2026-10-01,Vault move,Aufladung vom Girokonto,200.00,EUR
        2026-10-02,Card purchase,Bäcker,-3.20,EUR
        """
        await model.prepareFile(at: try writeTempCSV("load", csv))
        let first = try #require(model.preparedImport)
        #expect(first.unknownTypes.map(\.key) == ["VAULT MOVE"])
        #expect(first.transactions.first { $0.rawDescription == "Aufladung vom Girokonto" }?.kind != .transfer)

        await model.applyTypeMeanings(["VAULT MOVE": .transfer])
        let second = try #require(model.preparedImport)
        #expect(second.unknownTypes.isEmpty)
        #expect(second.transactions.first { $0.rawDescription == "Aufladung vom Girokonto" }?.kind == .transfer)

        // Neue Datei, gleiches Konto: keine Rückfrage mehr.
        model.reset()
        await model.prepareFile(at: try writeTempCSV("load2", csv.replacingOccurrences(of: "2026-10-01", with: "2026-10-05")))
        #expect(model.preparedImport?.unknownTypes.isEmpty == true)
    }

    @Test("Ohne Konto wird Konto-Erstellung angeboten und fortgesetzt")
    func needsAccountFlow() async throws {
        let dependencies = try AppDependencies.inMemory()
        let model = ImportModel(dependencies: dependencies)
        await model.loadAccounts()
        #expect(model.accounts.isEmpty)

        let url = try writeTempCSV("fresh", initialCSV)
        await model.prepareFile(at: url)

        guard case .needsAccount = model.phase else {
            Issue.record("Expected needsAccount, got \(model.phase)")
            return
        }

        await model.createAccountAndContinue(named: "Meine Karte")

        guard case .reviewing = model.phase else {
            Issue.record("Expected reviewing after account creation, got \(model.phase)")
            return
        }
        #expect(try await dependencies.accountRepository.accounts().count == 1)

        await model.confirmImport()

        #expect(try await dependencies.transactionRepository.count() == 2)
        let batches = try await dependencies.importBatchRepository.batches()
        #expect(batches.count == 1)
    }

    @Test("Rollback über History entfernt Batch und Transaktionen")
    func historyRollbackRemovesEverything() async throws {
        let (dependencies, model) = try await makeModelWithAccount()

        let url = try writeTempCSV("hist", initialCSV)
        await model.prepareFile(at: url)
        await model.confirmImport()
        await model.loadHistory()

        #expect(try await dependencies.transactionRepository.count() == 2)
        let batchID = try #require(await dependencies.importBatchRepository.batches().first?.id)

        await model.rollback(batchID: batchID)

        #expect(try await dependencies.transactionRepository.count() == 0)
        #expect(try await dependencies.importBatchRepository.batches().isEmpty)
    }

    @Test("Import, Rücknahme und erneuter Import schreiben die Abhebung nur einmal ins Bargeldkonto")
    func rollbackRemovesCashMirror() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let preferences = InMemoryAppPreferences()
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur, preferences: preferences)
        let card = Account(name: "Karte", type: .creditCard, currency: .eur, source: .csvImport)
        let cash = Account(name: "Geldbeutel", type: .cash, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([card, cash])
        preferences.setCashWithdrawalTargetAccountID(cash.id)
        let model = ImportModel(dependencies: dependencies)
        await model.loadAccounts()
        model.selectedAccountID = card.id
        let url = try writeTempCSV("atm", """
        timestamp,type,description,status,amount,currency
        2026-08-20 12:00:00 UTC,card_spend,GELDAUTOMAT WIEN,CLEARED,100,EUR
        """)
        var cashQuery = TransactionQuery()
        cashQuery.accountIDs = [cash.id]

        await model.prepareFile(at: url)
        await model.confirmImport()
        #expect(try await dependencies.transactionRepository.transactions(matching: cashQuery).map(\.amount.amount) == [100])
        await model.rollback(batchID: try #require(model.lastCompletedBatchID))
        #expect(try await dependencies.transactionRepository.count() == 0)
        await model.prepareFile(at: url)
        await model.confirmImport()
        #expect(try await dependencies.transactionRepository.transactions(matching: cashQuery).map(\.amount.amount) == [100])
    }

    /// Der Import selbst speichert über das Import-Repository; nur die
    /// Gegenbuchung im Bargeldkonto läuft über dieses `save`.
    private struct SaveFailingTransactionRepository: ForwardingTransactionRepository {
        struct Failure: Error {}
        let base: any TransactionRepository

        func save(_ transactions: [Transaction], annotations: [TransactionAnnotation]) async throws { throw Failure() }
    }

    @Test("Scheitert die Gutschrift im Bargeldkonto, bleibt der Import gültig und das Ergebnis nennt eine Warnung")
    func failedCashCreditIsSurfacedInResult() async throws {
        let preferences = InMemoryAppPreferences()
        let store = try SwiftDataStore(inMemory: true)
        let base = AppDependencies.make(container: store.container, baseCurrency: .eur, preferences: preferences)
        let dependencies = base.replacing(
            transactions: SaveFailingTransactionRepository(base: base.transactionRepository)
        )
        let card = Account(name: "Karte", type: .creditCard, currency: .eur, source: .csvImport)
        let cash = Account(name: "Geldbeutel", type: .cash, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([card, cash])
        preferences.setCashWithdrawalTargetAccountID(cash.id)
        let model = ImportModel(dependencies: dependencies)
        await model.loadAccounts()
        model.selectedAccountID = card.id
        let url = try writeTempCSV("atm-failure", """
        timestamp,type,description,status,amount,currency
        2026-08-20 12:00:00 UTC,card_spend,GELDAUTOMAT WIEN,CLEARED,100,EUR
        """)
        defer { try? FileManager.default.removeItem(at: url) }

        await model.prepareFile(at: url)
        await model.confirmImport()

        guard case .completed(let result) = model.phase else {
            Issue.record("Expected completed, got \(model.phase)")
            return
        }
        #expect(result.failedFollowUps == [.cashCredit])
        #expect(try await base.transactionRepository.count() == 1)
    }

    @Test("Eine laufende Vorschau lässt sich nicht durch Rücknahme eines älteren Imports entwerten")
    func rollbackRequiresClosedPreview() async throws {
        let (dependencies, model) = try await makeModelWithAccount()
        let original = try writeTempCSV("initial", initialCSV)
        let update = try writeTempCSV("update", updateOnlyCSV)
        defer {
            try? FileManager.default.removeItem(at: original)
            try? FileManager.default.removeItem(at: update)
        }
        await model.prepareFile(at: original)
        await model.confirmImport()
        let batchID = try #require(model.lastCompletedBatchID)
        await model.prepareFile(at: update)
        let preview = try #require(model.preparedImport)
        let previousPhase = model.phase
        #expect(!previousPhase.allowsRollback)
        await model.rollback(batchID: batchID)
        #expect(model.phase == previousPhase)
        #expect(model.preparedImport?.targetAccountID == preview.targetAccountID)
        #expect(try await dependencies.transactionRepository.count() == 2)
        model.reset()
        await model.rollback(batchID: batchID)
        #expect(try await dependencies.transactionRepository.count() == 0)
    }

    @Test("Schreibphasen verhindern einen zweiten Auftrag und erlauben keine Spaltenänderung")
    func exclusiveWrites() {
        let writes: [ImportModel.Phase] = [.savingAccount, .committing, .rollingBack(UUID())]
        for phase in writes {
            #expect(phase.isWriting)
            #expect(!phase.allowsRollback)
            #expect(!phase.allowsColumnChoice)
        }
        let reading = ImportModel.Phase.preparing(.reading)
        #expect(!reading.isWriting)
        #expect(!reading.allowsRollback)
        #expect(ImportModel.Phase.idle.allowsRollback)
    }

    @Test("Update-only-Vorschau wird nicht als abgeschlossen übersprungen")
    func updateOnlyImportGoesToReview() async throws {
        let (dependencies, model) = try await makeModelWithAccount()

        let firstURL = try writeTempCSV("initial", initialCSV)
        await model.prepareFile(at: firstURL)

        guard case .reviewing = model.phase else {
            Issue.record("Expected reviewing after first import, got \(model.phase)")
            return
        }
        await model.confirmImport()

        #expect(try await dependencies.transactionRepository.count() == 2)
        let storedBefore = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(storedBefore.filter { $0.status == .pending }.count == 1)

        let secondURL = try writeTempCSV("update", updateOnlyCSV)
        await model.prepareFile(at: secondURL)

        guard case .reviewing = model.phase else {
            Issue.record("Update-only import must go to review, got \(model.phase)")
            return
        }
        let prepared = model.preparedImport
        #expect(prepared?.transactions.isEmpty == true)
        #expect(prepared?.updates.count == 1)
        #expect(prepared?.duplicateCount == 1)

        await model.confirmImport()

        let storedAfter = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(storedAfter.count == 2)
        let mcdonalds = try #require(storedAfter.first { $0.effectiveMerchantName.contains("McDonald") })
        #expect(mcdonalds.status == .booked)
        #expect(mcdonalds.bookedAt != nil)
    }

    @Test("Alles-Duplikate landen weiterhin direkt im Ergebnis ohne Commit-Schaden")
    func allDuplicatesShortCircuit() async throws {
        let (dependencies, model) = try await makeModelWithAccount()

        let url = try writeTempCSV("dup", initialCSV)
        await model.prepareFile(at: url)
        await model.confirmImport()
        #expect(try await dependencies.transactionRepository.count() == 2)

        let sameAgain = try writeTempCSV("dup2", initialCSV)
        await model.prepareFile(at: sameAgain)

        guard case .completed(let result) = model.phase else {
            Issue.record("Expected completed for all-duplicates, got \(model.phase)")
            return
        }
        #expect(result.importedCount == 0)
        #expect(result.duplicateCount == 2)
        #expect(model.lastCompletedBatchID == nil, "Ein Ergebnis ohne Batch darf keinen Rollback für einen älteren Import anbieten")
        #expect(try await dependencies.transactionRepository.count() == 2)
    }

    @Test("Alles-Duplikate mit neuem Kontostand: Vorschau bleibt, Stand lässt sich übernehmen")
    func allDuplicatesWithNewBalanceStaysInReview() async throws {
        let (dependencies, model) = try await makeModelWithAccount()
        let accountID = try #require(model.selectedAccountID)
        let csv = """
        Datum;Beschreibung;Betrag;Saldo
        01.10.2026;REWE;-20,00;980,00
        02.10.2026;Miete;-500,00;480,00
        """
        // Import wie vor 0.4.0: Buchungen da, Stand nicht gespeichert.
        _ = try await ImportPipeline(
            providers: [GenericCSVProvider(fallbackCurrency: .eur)],
            transactionRepository: dependencies.transactionRepository,
            importBatchRepository: dependencies.importBatchRepository
        ).run(ImportFile(fileName: "giro.csv", data: Data(csv.utf8)), into: accountID)

        await model.prepareFile(at: try writeTempCSV("balance-again", csv))
        guard case .reviewing = model.phase else {
            Issue.record("Expected reviewing, got \(model.phase)")
            return
        }
        #expect(model.preparedImport?.reportedBalanceIsNew == true)
        #expect(model.preparedImport?.transactions.isEmpty == true)

        await model.confirmImport()
        guard case .completed(let result) = model.phase else {
            Issue.record("Expected completed, got \(model.phase)")
            return
        }
        #expect(result.savedBalance?.amount == Money(amount: 480, currency: .eur))
        #expect(model.lastCompletedBatchID == nil, "Nur der Kontostand kam dazu, es gibt keinen Import zum Zurücknehmen")
        #expect(try await dependencies.accountRepository.account(id: accountID)?.reportedBalance?.amount
            == Money(amount: 480, currency: .eur))
        #expect(try await dependencies.transactionRepository.count() == 2)
    }

    @Test("Review zeigt das vorbereitete Importziel und fixiert die Auswahl")
    func preparedTargetAccountIsBoundToPreview() async throws {
        let (dependencies, model) = try await makeModelWithAccount()
        let preparedAccountID = try #require(model.selectedAccountID)
        let otherAccount = Account(name: "Privatkonto", type: .checking, currency: .eur, source: .csvImport)
        try await dependencies.accountRepository.upsert([otherAccount])
        await model.loadAccounts()

        let url = try writeTempCSV("target-preview", initialCSV)
        await model.prepareFile(at: url)

        guard case .reviewing = model.phase else {
            Issue.record("Expected reviewing, got \(model.phase)")
            return
        }
        #expect(model.preparedImport?.targetAccountID == preparedAccountID)
        #expect(!model.canChangeTargetAccount)

        model.selectedAccountID = otherAccount.id
        #expect(model.preparedImport?.targetAccountID == preparedAccountID)

        await model.confirmImport()

        let importedTransactions = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(importedTransactions.count == 2)
        #expect(importedTransactions.allSatisfy { $0.accountID == preparedAccountID })
    }

    @Test("Zielwechsel prüft die vorhandene Datei erneut und verwirft die alte Freigabe")
    func changePreviewAccountWithoutReopening() async throws {
        let (dependencies, model) = try await makeModelWithAccount()
        let previous = try #require(model.selectedAccountID)
        let other = Account(name: "Dollar", type: .checking, currency: .usd, source: .csvImport)
        try await dependencies.accountRepository.upsert([other])
        await model.loadAccounts()
        model.selectTargetAccount(previous)
        let file = try writeTempCSV("change-target", """
        Date,Description,Amount
        2026-03-20,Test Cinema,-5.30
        """)
        await model.prepareFile(at: file)
        try FileManager.default.removeItem(at: file)
        #expect(model.preparedImport?.transactions.first?.amount.currency == .eur)
        model.confirmReview(true)
        await model.changePreviewTarget(to: UUID())
        #expect(model.preparedImport?.targetAccountID == previous)
        #expect(model.preparedImport?.reviewConfirmed == true)
        await model.changePreviewTarget(to: other.id)
        let preview = try #require(model.preparedImport)
        #expect(preview.targetAccountID == other.id)
        #expect(preview.transactions.first?.amount.currency == .usd)
        #expect(preview.reviewConfirmed == false)
        #expect(try await dependencies.transactionRepository.count() == 0)
        await model.confirmImport()
        let saved = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(saved.count == 1)
        #expect(saved.first?.accountID == other.id)
    }

    @Test("Die Vorschau nennt den bisherigen Tag oder Status und sucht nur in sichtbaren Angaben")
    func searchablePreviewAndChanges() async throws {
        let day = try #require(CSVDateParser.parse("2026-11-03"))
        var old = Transaction(accountID: UUID(), source: .genericCSV, kind: .purchase,
                              amount: Money(amount: -12, currency: .usd), bookedAt: day,
                              rawDescription: "Café Test Location: Example, Card ending 0000 Original: EUR 9.40",
                              originalCurrency: .eur, originalAmount: Decimal(94) / 10)
        var updated = old
        updated.bookedAt = day.addingTimeInterval(86400)
        func changes(_ old: Transaction) -> String? {
            let mutation = ImportMutation(transactionID: old.id, kind: .updated,
                                          previousSnapshot: TransactionSnapshot(transaction: old))
            return ImportPreviewPresentation.updateNotes(for: [updated], mutations: [mutation])[old.id]
        }
        #expect(changes(old)?.contains(AppDateFormatter.day(day)) == true)
        old.status = .pending
        #expect(changes(old)?.contains(TransactionStatus.pending.displayName) == true)
        #expect(ImportPreviewPresentation.title(for: updated) == "Café Test")
        #expect(try await ImportPreviewPresentation.search("test cafe", in: [updated]).count == 1)
        #expect(try await ImportPreviewPresentation.search("9.40", in: [updated]).isEmpty)
        #expect(try await ImportPreviewPresentation.search("0000", in: [updated]).isEmpty)
        let date = AppDateFormatter.day(updated.displayDate)
        #expect(try await ImportPreviewPresentation.search(date, in: [updated]).count == 1)
    }

    @Test("Fehler des Datei-Pickers wird als sichtbarer Fehlerzustand übernommen")
    func filePickerFailureIsVisible() throws {
        let model = ImportModel(dependencies: try AppDependencies.inMemory())

        model.fileSelectionFailed()

        guard case .failed(let message) = model.phase else {
            Issue.record("Expected failed, got \(model.phase)")
            return
        }
        #expect(message.contains("Dateiauswahl"))
        #expect(model.lastCompletedBatchID == nil)
    }
}
