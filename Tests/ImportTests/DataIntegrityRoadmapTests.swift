import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

/// Absicherung gegen Datenfehler: Import-Rückgängig
/// räumt vollständig auf, Backups sind immer wiederherstellbar, mehrdeutige
/// Beträge werden nicht geraten, gebuchte Umsätze bekommen nie das Abrufdatum
/// und manuelle Zahlungspläne werden nicht doppelt gezählt.
@Suite("DataIntegrityRoadmap")
struct DataIntegrityRoadmapTests {
    private let csv = """
    timestamp,type,description,status,amount,currency
    2026-08-20 12:00:00 UTC,card_spend,SPAR DANKT,CLEARED,33.08,EUR
    """

    // MARK: - Import-Rückgängig

    @Test("Rückgängig entfernt Anmerkung, Split und Beleg-Metadaten; das Backup bleibt gültig")
    func undoRemovesDependentsAndKeepsBackupRestorable() async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        _ = try await ImportPipeline.withRulesAndBatches(dependencies).run(ImportFile(fileName: nil, data: Data(csv.utf8)), into: account.id)

        let imported = try #require(await dependencies.transactionRepository.transactions(matching: TransactionQuery()).first)
        try await attachDependents(to: imported, dependencies)

        let batch = try #require(await dependencies.importBatchRepository.batches().first)
        try await dependencies.importBatchRepository.rollbackImportBatch(id: batch.id)

        #expect(try await dependencies.transactionRepository.transactions(matching: TransactionQuery()).isEmpty)
        try await expectNoDependents(dependencies)
        let backup = try await BackupService.makeBackup(dependencies: dependencies)
        try BackupRestoreService.validate(backup)
    }

    /// Hängt an eine Buchung je eine Zeile jeder abhängigen Tabelle.
    private func attachDependents(to transaction: Transaction, _ dependencies: AppDependencies) async throws {
        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: transaction.id, note: "Geprüft", reviewed: true)
        ])
        try await dependencies.transactionSplitRepository.replaceAll([
            TransactionSplitLine(parentTransactionID: transaction.id, amount: abs(transaction.amount.amount))
        ])
        try await dependencies.transactionAttachmentRepository.add(
            TransactionAttachment(
                transactionID: transaction.id, fileName: "b.pdf", mimeType: "application/pdf",
                localRelativePath: "\(transaction.id.uuidString).pdf"
            )
        )
    }

    private func expectNoDependents(_ dependencies: AppDependencies) async throws {
        #expect(try await dependencies.transactionAnnotationRepository.annotations().isEmpty)
        #expect(try await dependencies.transactionSplitRepository.allSplitLines().isEmpty)
        #expect(try await dependencies.transactionAttachmentRepository.allAttachments().isEmpty)
        #expect(try await dependencies.transactionRepository.purgeOrphanedDependents() == 0)
    }

    @Test("Buchungen löschen nimmt alles Abhängige mit")
    func bulkDeletesRemoveDependents() async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let transaction = Transaction(
            accountID: account.id, source: .manual, externalID: "real-1", status: .booked, kind: .purchase,
            amount: Money(amount: -5, currency: .eur), bookedAt: Date(timeIntervalSince1970: 1_790_000_000),
            rawDescription: "real-1", rawMerchantName: "real-1", merchantDisplayName: "real-1"
        )
        try await dependencies.transactionRepository.upsert([transaction])
        try await attachDependents(to: transaction, dependencies)

        try await dependencies.transactionRepository.deleteTransactions(ids: [transaction.id])
        #expect(try await dependencies.transactionRepository.transactions(matching: TransactionQuery()).isEmpty)
        try await expectNoDependents(dependencies)
    }

    @Test("Unlesbare Rückgängig-Daten und Tag-Listen werfen, statt leer zu erscheinen")
    func corruptStoredJSONThrows() throws {
        let batch = ImportBatch(
            providerIdentifier: "generic", sourceRaw: "genericCSV", fileName: "a.csv", fileHashSHA256: "h",
            startedAt: Date(timeIntervalSince1970: 1_790_000_000), completedAt: Date(timeIntervalSince1970: 1_790_000_001),
            totalRows: 1, importedCount: 1, updatedCount: 0, duplicateCount: 0, failedCount: 0
        )
        let entity = try SDImportBatchEntity(from: batch)
        #expect(try entity.toDomain().mutations.isEmpty)
        entity.mutationsJSON = Data("kein json".utf8)
        #expect(throws: PersistenceDecodingError.invalidJSON(field: "ImportBatch.mutationsJSON")) { try entity.toDomain() }

        #expect(try decodeTagIDs(nil) == nil)
        #expect(throws: PersistenceDecodingError.invalidJSON(field: "tagIDsJSON")) { try decodeTagIDs(Data("x".utf8)) }
    }

    @Test("Reparatur entfernt verwaiste Zeilen früherer Rückgängig-Läufe")
    func purgeRemovesOrphans() async throws {
        let dependencies = try AppDependencies.inMemory()
        let missingTransaction = UUID()
        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: missingTransaction, note: "Rest")
        ])
        try await dependencies.transactionSplitRepository.replaceAll([
            TransactionSplitLine(parentTransactionID: missingTransaction, amount: 5)
        ])

        let removed = try await dependencies.transactionRepository.purgeOrphanedDependents()

        #expect(removed == 2)
        #expect(try await dependencies.transactionAnnotationRepository.annotations().isEmpty)
        #expect(try await dependencies.transactionSplitRepository.allSplitLines().isEmpty)
        #expect(try await dependencies.transactionRepository.purgeOrphanedDependents() == 0)
    }

    @Test("Backup gelingt, nachdem Budget, Tag und Konto gelöscht wurden")
    func backupSurvivesDeletingReferencedItems() async throws {
        let dependencies = try AppDependencies.inMemory()
        let kept = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        let deleted = Account(name: "Alt", type: .cash, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([kept, deleted])
        let tag = FinanceTracker.Tag(name: "Urlaub")
        try await dependencies.tagRepository.upsert([tag])
        var tagged = Transaction(
            accountID: kept.id, source: .manual, status: .booked, kind: .purchase,
            amount: Money(amount: -5, currency: .eur), bookedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        tagged.tagIDs = [tag.id]
        try await dependencies.transactionRepository.upsert([tagged])
        let budget = Budget(name: "Essen", amount: 100)
        try await dependencies.budgetRepository.upsert([budget])
        try await dependencies.transactionCollectionRepository.upsert([TransactionCollection(
            name: "Reise", systemIconName: "airplane", startDate: Date(timeIntervalSince1970: 1_790_000_000),
            endDateExclusive: Date(timeIntervalSince1970: 1_791_000_000), accountIDs: [deleted.id]
        )])
        try await dependencies.recurringCommitmentRepository.upsert([RecurringCommitment(
            name: "Miete", merchantKey: RecurringMerchantIdentity(accountID: deleted.id, merchantKey: "MIETE").persistedKey,
            direction: .expense, cadence: .monthly, amountPolicy: .fixed, expectedAmount: 500, currency: .eur,
            nextExpectedDate: nil, status: .active
        )])

        try await dependencies.budgetRepository.delete(id: budget.id)
        try await dependencies.tagRepository.delete(id: tag.id)
        try await dependencies.accountRepository.deleteAccountWithTransactions(id: deleted.id)

        #expect(try await dependencies.budgetRepository.amountHistory(budgetID: nil).isEmpty)
        #expect(try await dependencies.transactionRepository.transaction(id: tagged.id)?.tagIDs?.isEmpty ?? true)
        _ = try await BackupService.makeBackupPackage(dependencies: dependencies)
    }

    @Test("Start-Reparatur räumt Betragshistorie ohne Budget und gelöschte Tags weg")
    func repairRemovesDanglingReferences() async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        var tagged = Transaction(
            accountID: account.id, source: .manual, status: .booked, kind: .purchase,
            amount: Money(amount: -5, currency: .eur), bookedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        tagged.tagIDs = [UUID()]
        try await dependencies.transactionRepository.upsert([tagged])
        try await dependencies.budgetRepository.upsertAmountHistory(
            BudgetAmountHistory(budgetID: UUID(), periodStart: Date(timeIntervalSince1970: 1_790_000_000), amount: 100, currency: .eur)
        )

        #expect(try await dependencies.transactionRepository.purgeOrphanedDependents() == 2)
        _ = try await BackupService.makeBackupPackage(dependencies: dependencies)
    }

    @Test("Unlesbarer Vorher-Stand wird nicht als 0 / gebucht / manuell wiederhergestellt")
    func corruptSnapshotThrows() throws {
        let original = Transaction(
            accountID: UUID(), source: .genericCSV, externalID: "x", status: .pending, kind: .purchase,
            amount: Money(amount: -5, currency: .eur), bookedAt: nil,
            rawDescription: "A", rawMerchantName: "A", merchantDisplayName: "A"
        )
        let snapshot = TransactionSnapshot(transaction: original)
        #expect(try snapshot.restoring(id: original.id).status == .pending)

        var corrupt = snapshot
        corrupt.statusRaw = "kaputt"
        #expect(throws: ImportMutationError.self) { try corrupt.restoring(id: original.id) }
        var corruptAmount = snapshot
        corruptAmount.amountValue = "abc"
        #expect(throws: ImportMutationError.self) { try corruptAmount.restoring(id: original.id) }
        // Auch ein vorhandener, aber unlesbarer Nebenbetrag ist kein „fehlt".
        var corruptOriginal = snapshot
        corruptOriginal.originalAmountValue = "abc"
        #expect(throws: ImportMutationError.self) { try corruptOriginal.restoring(id: original.id) }
        var truncatedAmount = snapshot
        truncatedAmount.amountValue = "12abc"
        #expect(throws: ImportMutationError.self) { try truncatedAmount.restoring(id: original.id) }
        // Eine Art aus einer neueren Version darf nicht zu „unbekannt“ werden.
        var newerKind = snapshot
        newerKind.kindRaw = "kuenftigeArt"
        #expect(throws: ImportMutationError.corruptSnapshot(field: "kind", raw: "kuenftigeArt")) {
            try newerKind.restoring(id: original.id)
        }
        var withoutKind = snapshot
        withoutKind.kindRaw = nil
        #expect(try withoutKind.restoring(id: original.id).kind == .unknown)
    }

    // MARK: - Dezimaleingabe

    @Test("Eingabefeld: „1.500“ ist auf Deutsch tausendfünfhundert, „0.99“ bleibt 0,99")
    func decimalInputFollowsLocale() {
        let german = Locale(identifier: "de_DE")
        let english = Locale(identifier: "en_US")
        #expect(DecimalInputField.parse("1.500", locale: german) == 1500)
        #expect(DecimalInputField.parse("1.500,50", locale: german) == Decimal(string: "1500.50"))
        #expect(DecimalInputField.parse("0.99", locale: german) == Decimal(string: "0.99"))
        #expect(DecimalInputField.parse("12,5", locale: german) == Decimal(string: "12.5"))
        #expect(DecimalInputField.parse("1,500", locale: english) == 1500)
        #expect(DecimalInputField.parse("1.500", locale: english) == Decimal(string: "1.5"))
        #expect(DecimalInputField.parse("12-3", locale: german) == nil)
        #expect(DecimalInputField.editText(Decimal(string: "1500.5")!, locale: german) == "1500,50")
        #expect(DecimalInputField.editText(985, locale: german) == "985,00")
        // Das Echo erscheint nur, wenn die Eingabe anders verstanden wurde.
        #expect(!DecimalInputField.needsEcho("23,40", locale: german))
        #expect(DecimalInputField.needsEcho("1.500", locale: german))
    }

    // MARK: - CSV ohne erkennbaren Dezimaltrenner

    private let ambiguousCSV = """
    Datum;Beschreibung;Betrag
    01.10.2026;Miete;-1.000
    02.10.2026;Gehalt;2.500
    """

    @Test("CSV mit nur „1.000“-Beträgen fragt nach statt still zu raten")
    func ambiguousCSVNeedsAnswer() async throws {
        let file = ImportFile(fileName: "a.csv", data: Data(ambiguousCSV.utf8))
        let unanswered = try await GenericCSVProvider().parse(file)
        #expect(unanswered.assumedDecimalSeparator != nil)

        let thousands = try await GenericCSVProvider(decimalSeparatorChoice: ",").parse(file)
        #expect(thousands.assumedDecimalSeparator == nil)
        #expect(thousands.transactions.map(\.amount.amount).sorted() == [-1000, 2500])

        let ones = try await GenericCSVProvider(decimalSeparatorChoice: ".").parse(file)
        #expect(ones.transactions.map(\.amount.amount).sorted() == [-1, Decimal(string: "2.5")!])
    }

    @Test("Rückfrage zeigt einen Betrag aus der Datei; Komma-Dateien werden nicht verkehrt herum gelesen")
    func ambiguityQuestionFollowsTheFile() async throws {
        let commaGrouped = """
        Date,Description,Amount
        2026-10-01,Rent,"-1,000"
        2026-10-02,Salary,"2,500"
        """
        let file = ImportFile(fileName: "c.csv", data: Data(commaGrouped.utf8))
        let unanswered = try await GenericCSVProvider().parse(file)
        #expect(unanswered.assumedDecimalSeparator != nil)
        #expect(unanswered.ambiguousAmountExample == "-1,000")

        let german = Locale(identifier: "de_DE")
        let readings = ImportNumberChoice.readings(of: "2,500", locale: german)
        // „zweitausendfünfhundert" liest die Datei mit Punkt als Dezimaltrenner.
        #expect(readings.asThousands.decimalSeparator == ".")
        #expect(readings.asThousands.text.contains("tausend"))
        #expect(readings.asDecimal.decimalSeparator == ",")
        #expect(readings.asDecimal.text.lowercased().contains("komma"))
        let thousands = try await GenericCSVProvider(decimalSeparatorChoice: readings.asThousands.decimalSeparator).parse(file)
        #expect(thousands.transactions.map(\.amount.amount).sorted() == [-1000, 2500])
        #expect(thousands.ambiguousAmountExample == nil)

        // Punkt-Datei: dieselbe Antwort wählt hier das Komma als Dezimaltrenner.
        let dotReadings = ImportNumberChoice.readings(of: "1.000", locale: german)
        #expect(dotReadings.asThousands.decimalSeparator == ",")
        #expect(dotReadings.asDecimal.decimalSeparator == ".")
    }

    @Test("Beschädigte CSV: offenes Anführungszeichen wird gemeldet, statt als fremdes Format zu enden")
    func unterminatedQuoteIsReported() async throws {
        let broken = """
        Datum;Beschreibung;Betrag
        01.10.2026;Miete;-900,00
        02.10.2026;"Bäcker;-3,20
        03.10.2026;Kino;-12,00
        """
        let file = ImportFile(fileName: "kaputt.csv", data: Data(broken.utf8))
        await #expect(throws: ImportError.self) { try await GenericCSVProvider().canHandle(file) }
        do {
            _ = try await GenericCSVProvider().canHandle(file)
        } catch let error as ImportError {
            guard case .unsupportedFormat(let reason) = error else {
                Issue.record("Unerwarteter Fehler: \(error)")
                return
            }
            #expect(reason.contains("Anführungszeichen"))
        }
        // Was keine solche Tabelle ist, bleibt schlicht „nicht zuständig".
        let other = ImportFile(fileName: "bild.png", data: Data("PNG \"binär ohne Tabelle".utf8))
        #expect(try await GenericCSVProvider().canHandle(other) == false)
    }

    @Test("CSV mit erkennbarem Trenner fragt nicht nach")
    func unambiguousCSVDoesNotAsk() async throws {
        let text = ambiguousCSV + "\n03.10.2026;Bäcker;-3,20"
        let result = try await GenericCSVProvider().parse(ImportFile(fileName: "b.csv", data: Data(text.utf8)))
        #expect(result.assumedDecimalSeparator == nil)
        #expect(result.transactions.map(\.amount.amount).contains(-1000))
    }

    // MARK: - Bankabruf ohne Buchungsdatum

    private func decode(_ json: String) throws -> EnableBankingTransaction {
        try JSONDecoder().decode(EnableBankingTransaction.self, from: Data(json.utf8))
    }

    @Test("Gebuchter Umsatz ohne jedes Datum wird abgelehnt, mit Wertstellung angenommen")
    func bookedWithoutDate() throws {
        let noDate = try decode(#"{"entry_reference":"1","transaction_amount":{"amount":"5.00","currency":"EUR"},"credit_debit_indicator":"DBIT","status":"BOOK"}"#)
        #expect(EnableBankingBankDataProvider.rejectionReason(noDate) == "booking_date (fehlt)")

        let valueOnly = try decode(#"{"entry_reference":"2","transaction_amount":{"amount":"5.00","currency":"EUR"},"credit_debit_indicator":"DBIT","status":"BOOK","value_date":"2026-10-02"}"#)
        #expect(EnableBankingBankDataProvider.rejectionReason(valueOnly) == nil)

        let unreadable = try decode(#"{"entry_reference":"3","transaction_amount":{"amount":"5.00","currency":"EUR"},"credit_debit_indicator":"DBIT","status":"BOOK","booking_date":"gestern"}"#)
        #expect(EnableBankingBankDataProvider.rejectionReason(unreadable) == "booking_date")
    }

    // MARK: - Manueller Zahlungsplan ohne Händler

    @Test("Manuelles Gehalt ohne Händler wird in der Prognose nicht doppelt gezählt")
    func keylessSalaryCountsOnce() {
        let calendar = Calendar.berlin
        let start = calendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!
        let period = DateInterval(start: start, end: calendar.date(byAdding: .month, value: 1, to: start)!)
        let now = calendar.date(from: DateComponents(year: 2026, month: 3, day: 15, hour: 12))!
        let salary = RecurringCommitment(
            name: "Gehalt", merchantKey: nil, direction: .income, cadence: .monthly,
            amountPolicy: .fixed, expectedAmount: 2850, currency: .eur,
            nextExpectedDate: calendar.date(from: DateComponents(year: 2026, month: 3, day: 28)), status: .active
        )
        let paid = Transaction(
            accountID: UUID(), source: .demo, externalID: "g", status: .booked, kind: .income,
            amount: Money(amount: 2850, currency: .eur),
            bookedAt: calendar.date(from: DateComponents(year: 2026, month: 3, day: 5, hour: 9)),
            rawDescription: "ACME GMBH", rawMerchantName: "ACME GMBH", merchantDisplayName: "ACME GMBH"
        )
        let snapshot = ForecastService().forecast(
            period: period, transactions: [paid],
            commitments: [salary], baseCurrency: .eur, calendar: calendar, now: now
        )
        #expect(snapshot.realizedIncome == 2850)
        #expect(snapshot.expectedIncome == 0)
        #expect(snapshot.totalIncome == 2850)
    }

    @Test("Händlervorschläge: gleiche Richtung, ähnlicher Betrag, häufigste zuerst")
    func merchantSuggestions() {
        let now = Date()
        let account = UUID()
        func txn(_ name: String, _ amount: Decimal, daysAgo: Int) -> Transaction {
            Transaction(
                accountID: account, source: .demo, externalID: UUID().uuidString, status: .booked, kind: .purchase,
                amount: Money(amount: amount, currency: .eur),
                bookedAt: Calendar.current.date(byAdding: .day, value: -daysAgo, to: now),
                rawDescription: name, rawMerchantName: name, merchantDisplayName: name
            )
        }
        let suggestions = ManualCommitmentMerchantSuggestions.suggest(
            direction: .expense, amount: 985, currency: .eur,
            transactions: [
                txn("Vermieter", -985, daysAgo: 5), txn("Vermieter", -985, daysAgo: 35),
                txn("Bäcker", -3, daysAgo: 2), txn("Arbeitgeber", 985, daysAgo: 3),
                txn("Altmieter", -985, daysAgo: 400)
            ],
            now: now
        )
        #expect(suggestions.map(\.label) == ["Vermieter"])
        #expect(suggestions.first?.count == 2)
    }

    // MARK: - Strenges Lesen

    @Test("CSV: Zoll-Zeichen mitten im Wert ist kein Anführungszeichen")
    func inchMarkInsideField() throws {
        let rows = try CSVReader.parseRows("Datum;Text;Betrag\n01.10.2026;Monitor 27\";-199,00\n02.10.2026;Kabel;-9,99")
        #expect(rows.count == 3)
        #expect(rows[1][1] == "Monitor 27\"")
    }

    @Test("Kontostand: unlesbarer Betrag wirft statt die Zeile zu überspringen")
    func balanceRejectsCorruptRow() async throws {
        let (store, dependencies) = try AppDependencies.inMemoryWithStore()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.transactionRepository.upsert([Transaction(
            accountID: account.id, source: .manual, amount: Money(amount: -5, currency: .eur), bookedAt: Date()
        )])
        let context = ModelContext(store.container)
        try #require(try context.fetch(FetchDescriptor<SDTransactionEntity>()).first).amountValue = "kaputt"
        try context.save()

        let loader = LoadAccountBalances(
            accountRepository: dependencies.accountRepository,
            transactionRepository: dependencies.transactionRepository
        )
        await #expect(throws: PersistenceDecodingError.self) { _ = try await loader.execute() }
    }
}
