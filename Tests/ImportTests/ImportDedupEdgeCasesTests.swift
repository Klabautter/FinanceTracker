import Foundation
import Testing

@testable import FinanceTracker

/// Dedup/Import-Edge-Cases.
///
/// Fixiert das erwartete Verhalten pro Overlap-Fall:
/// a) gleiche CSV 2x → 2. Mal 100% Duplikate, 0 Inserts, FileHash-Warnung.
/// b) Jan drin, dann Dez+Jan+Feb → nur Dez+Feb neu, Jan Duplicates.
/// c) gleiche Zeilen, anderer Account → KEIN Duplikat (konto-scharf).
/// d) pending X → booked X+2 → updatedCount=1 (Reconciliation, kein Insert).
/// e) booked-Datum >7 Tage → neuer Insert (Reconciler-Limit fixiert).
/// Cross-Source: Ein Bankabruf übernimmt eine schon per Datei importierte
/// Buchung (ein Eintrag, Nutzerdaten bleiben); ein Datei-Import überspringt
/// sie und zählt sie (`crossSourceDuplicates`).
///
/// Fixture-basiert wo CSV (inline CSV-Fixtures, vgl. ImportPipelineTests).
@Suite("ImportDedupEdgeCases")
struct ImportDedupEdgeCasesTests {
    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    private func pipeline(
        _ dependencies: AppDependencies,
        withBatchRepository: Bool = true
    ) -> ImportPipeline {
        ImportPipeline(
            providers: [GenericCSVProvider(fallbackCurrency: .eur)],
            transactionRepository: dependencies.transactionRepository,
            ruleRepository: dependencies.ruleRepository,
            importBatchRepository: withBatchRepository ? dependencies.importBatchRepository : nil
        )
    }

    private var janCSV: Data {
        Data("""
        Date,Memo,Merchant,Amount,Currency
        2026-01-05,Coffee,COFFEE SHOP,-5.40,EUR
        2026-01-06,Groceries,GROCER MART,-62.15,EUR
        """.utf8)
    }

    private var dezJanFebCSV: Data {
        Data("""
        Date,Memo,Merchant,Amount,Currency
        2025-12-20,Gift,BOOK STORE,-12.00,EUR
        2026-01-05,Coffee,COFFEE SHOP,-5.40,EUR
        2026-01-06,Groceries,GROCER MART,-62.15,EUR
        2026-02-02,Bus,CITY TRANSIT,-2.80,EUR
        """.utf8)
    }

    // MARK: - Fingerprint-Härtung (#2)

    @Test("canonicalAmount normalisiert Trailing-Zeros ohne zu runden")
    func canonicalAmountNormalizesTrailingZeros() {
        func fp(_ amount: Decimal) -> String {
            TransactionFingerprinter.fingerprint(
                source: .genericCSV,
                accountID: UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!,
                bookingDate: Date(timeIntervalSince1970: 1_750_000_000),
                amount: Money(amount: amount, currency: .eur),
                merchantOrDescription: "X"
            )
        }

        // -5.00 == -5.0 == -5 (sicher gleich trotz unterschiedlicher Skala).
        #expect(fp(Decimal(string: "-5.00")!) == fp(Decimal(string: "-5.0")!))
        #expect(fp(Decimal(string: "-5.00")!) == fp(Decimal(-5)))
        #expect(fp(Decimal(string: "10.00")!) == fp(Decimal(10)))
        #expect(fp(Decimal(string: "-43.270")!) == fp(Decimal(string: "-43.27")!))
        // Keine Identitätsrundung: echte Differenzen bleiben verschieden.
        #expect(fp(Decimal(string: "-10.004")!) != fp(Decimal(-10)))
        #expect(TransactionFingerprinter.canonicalAmount(Money(amount: Decimal(string: "-5.00")!, currency: .eur)) == "-5")
        #expect(TransactionFingerprinter.canonicalAmount(Money(amount: Decimal(string: "0.00")!, currency: .eur)) == "0")
    }

    // MARK: - a) Gleiche CSV 2x

    @Test("a) Gleiche CSV 2x → 2. Mal 100% Duplikate, 0 Inserts, FileHash-Warnung")
    func sameFileTwiceIsFullyDuplicateWithReplayWarning() async throws {
        let dependencies = try makeDependencies()
        let pipe = pipeline(dependencies)
        let accountID = UUID()
        let file = ImportFile(fileName: "jan.csv", data: janCSV)

        let firstPrepared = try await pipe.prepare(file, into: accountID)
        #expect(firstPrepared.isExactFileReplay == false)
        #expect(firstPrepared.transactions.count == 2)
        #expect(firstPrepared.duplicateCount == 0)
        _ = try await pipe.commit(firstPrepared)
        #expect(try await dependencies.transactionRepository.count() == 2)

        let secondPrepared = try await pipe.prepare(file, into: accountID)
        #expect(secondPrepared.isExactFileReplay == true)
        #expect(secondPrepared.fileReplayNotice?.contains("bereits importiert") == true)
        #expect(secondPrepared.transactions.isEmpty)
        #expect(secondPrepared.duplicateCount == 2)
        #expect(secondPrepared.failedCount == 0)
        // Kein stilles Verwerfen (#18): Duplikate sind gezählt, Preview bleibt konsistent (#5).
        #expect(secondPrepared.importResultPreview.duplicateCount == 2)
        #expect(secondPrepared.importResultPreview.summaryMessage.contains("Duplikate übersprungen: 2"))
        #expect(secondPrepared.importResultPreview.isExactFileReplay == true)

        let secondResult = try await pipe.run(file, into: accountID)
        #expect(secondResult.importedCount == 0)
        #expect(secondResult.duplicateCount == 2)
        #expect(secondResult.isExactFileReplay == true)
        #expect(try await dependencies.transactionRepository.count() == 2)
    }

    @Test("a) Ohne Batch-Repository kein Replay-Hinweis, aber row-level Dedup bleibt")
    func sameFileTwiceWithoutBatchRepositoryStillDedups() async throws {
        let dependencies = try makeDependencies()
        let pipe = pipeline(dependencies, withBatchRepository: false)
        let accountID = UUID()
        let file = ImportFile(fileName: "jan.csv", data: janCSV)

        _ = try await pipe.run(file, into: accountID)
        let secondPrepared = try await pipe.prepare(file, into: accountID)
        #expect(secondPrepared.isExactFileReplay == false)
        #expect(secondPrepared.duplicateCount == 2)
        #expect(secondPrepared.transactions.isEmpty)
    }

    // MARK: - b) Überlappende Monate

    @Test("b) Jan drin, dann Dez+Jan+Feb → nur Dez+Feb neu, Jan Duplicates")
    func overlappingMonthsOnlyImportNewRows() async throws {
        let dependencies = try makeDependencies()
        let pipe = pipeline(dependencies)
        let accountID = UUID()

        let first = try await pipe.run(ImportFile(fileName: "jan.csv", data: janCSV), into: accountID)
        #expect(first.importedCount == 2)
        #expect(first.duplicateCount == 0)

        let prepared = try await pipe.prepare(ImportFile(fileName: "dez-jan-feb.csv", data: dezJanFebCSV), into: accountID)
        // Unterschiedlicher Datei-Hash → KEIN exakter Replay, nur row-level Dedup.
        #expect(prepared.isExactFileReplay == false)
        #expect(prepared.transactions.count == 2)
        #expect(prepared.duplicateCount == 2)
        #expect(prepared.failedCount == 0)

        let result = try await pipe.commit(prepared)
        #expect(result.importedCount == 2)
        #expect(result.duplicateCount == 2)
        #expect(try await dependencies.transactionRepository.count() == 4)
    }

    // MARK: - c) Gleicher Inhalt, anderer Account

    @Test("c) Gleiche Zeilen in anderem Account sind KEINE Duplikate")
    func sameRowsInDifferentAccountAreNotDuplicates() async throws {
        let dependencies = try makeDependencies()
        let pipe = pipeline(dependencies)
        let accountA = UUID()
        let accountB = UUID()
        let file = ImportFile(fileName: "jan.csv", data: janCSV)

        let first = try await pipe.run(file, into: accountA)
        #expect(first.importedCount == 2)

        let secondPrepared = try await pipe.prepare(file, into: accountB)
        #expect(secondPrepared.duplicateCount == 0)
        #expect(secondPrepared.transactions.count == 2)
        #expect(secondPrepared.isExactFileReplay == true, "Datei-Hash ist konto-übergreifend gleich: Warnung bleibt, Dedup nicht")
        _ = try await pipe.commit(secondPrepared)
        #expect(try await dependencies.transactionRepository.count() == 4)

        // UI-Hinweis-Text ist vorbereitet (konto-scharfer Fingerprint, #20).
        #expect(!ImportDedupNotices.differentAccountHint.isEmpty)
        #expect(ImportDedupNotices.differentAccountHint.contains("Konto"))
    }

    // MARK: - d) + e) Pending → Booked

    private func bookedDate(_ iso: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: iso)!
    }

    @Test("d) pending X → booked X+2 → updatedCount=1, kein Insert")
    func pendingToBookedWithinToleranceReconciles() async throws {
        let dependencies = try makeDependencies()
        let pipe = ImportPipeline(
            providers: [],
            transactionRepository: dependencies.transactionRepository
        )
        let accountID = UUID()
        let pendingAt = bookedDate("2026-08-23T09:10:38Z")
        let bookedAt = bookedDate("2026-08-25T12:00:00Z")

        _ = try await pipe.commitParsedTransactions(
            [ImportedTransaction(
                externalID: "PENDING-BOOKED-1",
                status: .pending,
                kind: .purchase,
                amount: Money(amount: Decimal(string: "-18.30")!, currency: .eur),
                authorizedAt: pendingAt,
                rawDescription: "MCDONALDS 155",
                rawMerchantName: "MCDONALDS 155"
            )],
            source: .genericCSV,
            providerIdentifier: "generic_csv",
            into: accountID
        )
        #expect(try await dependencies.transactionRepository.count() == 1)

        let result = try await pipe.commitParsedTransactions(
            [ImportedTransaction(
                externalID: "PENDING-BOOKED-1",
                status: .booked,
                kind: .purchase,
                amount: Money(amount: Decimal(string: "-18.30")!, currency: .eur),
                bookedAt: bookedAt,
                rawDescription: "MCDONALDS 155",
                rawMerchantName: "MCDONALDS 155"
            )],
            source: .genericCSV,
            providerIdentifier: "generic_csv",
            into: accountID
        )
        #expect(result.updatedCount == 1)
        #expect(result.importedCount == 0)
        #expect(try await dependencies.transactionRepository.count() == 1)
        let stored = try #require(await dependencies.transactionRepository.transactions(matching: TransactionQuery()).first)
        #expect(stored.status == .booked)
    }

    @Test("e) booked-Datum >7 Tage verschoben → neuer Insert (Reconciler-Limit)")
    func bookedBeyondSevenDaysIsNewInsert() async throws {
        let dependencies = try makeDependencies()
        let pipe = ImportPipeline(
            providers: [],
            transactionRepository: dependencies.transactionRepository
        )
        let accountID = UUID()
        let pendingAt = bookedDate("2026-08-10T09:00:00Z")
        let bookedLate = bookedDate("2026-08-20T09:00:00Z") // +10 Tage > 7-Tage-Limit

        _ = try await pipe.commitParsedTransactions(
            [ImportedTransaction(
                status: .pending,
                kind: .purchase,
                amount: Money(amount: Decimal(string: "-18.30")!, currency: .eur),
                authorizedAt: pendingAt,
                rawDescription: "MCDONALDS 155",
                rawMerchantName: "MCDONALDS 155"
            )],
            source: .genericCSV,
            providerIdentifier: "generic_csv",
            into: accountID
        )

        // Dokumentiert: PendingBookedReconciler.defaultDateTolerance = 7 Tage,
        // amountTolerance = 0.01. Außerhalb → kein Reconcile, neuer Insert.
        #expect(PendingBookedReconciler.defaultDateTolerance == 7 * 24 * 3600)
        #expect(PendingBookedReconciler.amountTolerance == Decimal(string: "0.01")!)

        let result = try await pipe.commitParsedTransactions(
            [ImportedTransaction(
                status: .booked,
                kind: .purchase,
                amount: Money(amount: Decimal(string: "-18.30")!, currency: .eur),
                bookedAt: bookedLate,
                rawDescription: "MCDONALDS 155",
                rawMerchantName: "MCDONALDS 155"
            )],
            source: .genericCSV,
            providerIdentifier: "generic_csv",
            into: accountID
        )
        #expect(result.updatedCount == 0)
        #expect(result.importedCount == 1)
        #expect(try await dependencies.transactionRepository.count() == 2)
    }

    // MARK: - Cross-Source (CSV vs. openBanking)

    @Test("Bankabruf übernimmt die schon per Datei importierte Buchung, Nutzerdaten bleiben")
    func bankSyncAdoptsFileTransaction() async throws {
        let dependencies = try makeDependencies()
        let csvPipe = ImportPipeline(
            providers: [GenericCSVProvider(fallbackCurrency: .eur)],
            transactionRepository: dependencies.transactionRepository,
            importBatchRepository: dependencies.importBatchRepository
        )
        let accountID = UUID()
        let csv = Data("""
        Date,Memo,Merchant,Amount,Currency
        2026-08-05,Coffee,COFFEE SHOP,-5.40,EUR
        """.utf8)

        let first = try await csvPipe.run(ImportFile(fileName: "csv.csv", data: csv), into: accountID)
        #expect(first.importedCount == 1)
        var fileTransaction = try #require(try await dependencies.transactionRepository.transactions(matching: TransactionQuery()).first)
        fileTransaction.categoryID = Category.restaurants.id
        fileTransaction.note = "Mit Anna"
        try await dependencies.transactionRepository.upsert([fileTransaction])

        // Dieselbe Buchung kommt einen Tag später per Bankabruf, mit Kennung.
        let syncPipe = ImportPipeline(
            providers: [],
            transactionRepository: dependencies.transactionRepository,
            importBatchRepository: dependencies.importBatchRepository
        )
        let bankRow = ImportedTransaction(
            externalID: "bank-1",
            status: .booked,
            kind: .purchase,
            amount: Money(amount: Decimal(string: "-5.40")!, currency: .eur),
            bookedAt: bookedDate("2026-08-06T12:00:00Z"),
            rawDescription: "COFFEE SHOP 4711",
            rawMerchantName: "COFFEE SHOP 4711"
        )
        let sync = try await syncPipe.commitParsedTransactions(
            [bankRow], source: .openBanking, providerIdentifier: "openbanking", into: accountID
        )

        #expect(sync.importedCount == 0)
        #expect(sync.updatedCount == 1)
        let all = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(all.count == 1)
        let adopted = try #require(all.first)
        #expect(adopted.id == fileTransaction.id)
        #expect(adopted.source == .openBanking)
        #expect(adopted.externalID == "bank-1")
        #expect(adopted.categoryID == Category.restaurants.id)
        #expect(adopted.note == "Mit Anna")

        // Der nächste Abruf erkennt sie an der Bank-Kennung.
        let secondSync = try await syncPipe.commitParsedTransactions(
            [bankRow], source: .openBanking, providerIdentifier: "openbanking", into: accountID
        )
        #expect(secondSync.importedCount == 0)
        #expect(try await dependencies.transactionRepository.count() == 1)
    }

    @Test("Dieselbe Buchung aus anderer Quelle wird übersprungen und gezählt")
    func crossSourceHintAppearsInPreview() async throws {
        let dependencies = try makeDependencies()
        let accountID = UUID()

        // Bestand aus anderer Quelle direkt anlegen (openBanking).
        let bookedAt = bookedDate("2026-08-05T12:00:00Z")
        try await dependencies.transactionRepository.upsert([
            Transaction(
                accountID: accountID,
                source: .openBanking,
                sourceFingerprint: TransactionFingerprinter.fingerprint(
                    source: .openBanking,
                    accountID: accountID,
                    bookingDate: bookedAt,
                    amount: Money(amount: Decimal(string: "-5.40")!, currency: .eur),
                    merchantOrDescription: "COFFEE SHOP"
                ),
                status: .booked,
                kind: .purchase,
                amount: Money(amount: Decimal(string: "-5.40")!, currency: .eur),
                bookedAt: bookedAt,
                rawDescription: "COFFEE SHOP",
                rawMerchantName: "COFFEE SHOP"
            )
        ])

        // CSV-Import derselben realen Buchung (andere Quelle).
        let csvPipe = ImportPipeline(
            providers: [GenericCSVProvider(fallbackCurrency: .eur)],
            transactionRepository: dependencies.transactionRepository,
            importBatchRepository: dependencies.importBatchRepository
        )
        let csv = Data("""
        Date,Memo,Merchant,Amount,Currency
        2026-08-05,Coffee,COFFEE SHOP,-5.40,EUR
        """.utf8)
        let prepared = try await csvPipe.prepare(ImportFile(fileName: "csv.csv", data: csv), into: accountID)

        // Dieselbe Buchung aus anderer Quelle wird übersprungen, aber gezählt
        // und mit der vorhandenen Quelle benannt (nicht still verworfen).
        #expect(prepared.transactions.isEmpty)
        #expect(prepared.duplicateCount == 0)
        #expect(prepared.failedCount == 0)
        #expect(prepared.crossSourceDuplicates.count == 1)
        #expect(prepared.crossSourceHints.isEmpty)
        #expect(prepared.importResultPreview.crossSourceDuplicateCount == 1)
        #expect(prepared.importResultPreview.summaryMessage.contains("Bereits vorhanden"))
        #expect(prepared.batch?.duplicateCount == 1)

        // „Trotzdem importieren“: Zeile kommt dazu, als Prüfhinweis markiert.
        let forced = try await csvPipe.prepare(
            ImportFile(fileName: "csv.csv", data: csv),
            into: accountID,
            importCrossSourceDuplicates: true
        )
        #expect(forced.transactions.count == 1)
        #expect(forced.crossSourceDuplicates.isEmpty)
        #expect(forced.crossSourceHints.count == 1)
    }

    @Test("PDF und CSV derselben Karte: abweichendes Datum und Händlertext werden erkannt")
    func crossSourceToleratesDateAndTextVariants() async throws {
        let dependencies = try makeDependencies()
        let accountID = UUID()
        let paidAt = bookedDate("2026-08-05T12:00:00Z")
        // Bestand aus einem PDF-Auszug (gleiche Quelle „Datei-Import“,
        // anderes Format).
        let pdfBatch = ImportBatch(
            providerIdentifier: GenericCSVProvider.providerIdentifier,
            sourceRaw: TransactionSource.genericCSV.rawValue,
            fileName: "auszug.pdf",
            fileHashSHA256: "pdf",
            startedAt: paidAt,
            completedAt: paidAt,
            totalRows: 1,
            importedCount: 1,
            updatedCount: 0,
            duplicateCount: 0,
            failedCount: 0
        )
        try await dependencies.importBatchRepository.upsert([pdfBatch])
        try await dependencies.transactionRepository.upsert([
            Transaction(
                accountID: accountID,
                source: .genericCSV,
                status: .booked,
                kind: .purchase,
                amount: Money(amount: Decimal(string: "-18.30")!, currency: .eur),
                bookedAt: paidAt,
                rawDescription: "MCDONALDS 155",
                rawMerchantName: "MCDONALDS 155",
                importBatchID: pdfBatch.id
            )
        ])

        let csvPipe = ImportPipeline(
            providers: [GenericCSVProvider(fallbackCurrency: .eur)],
            transactionRepository: dependencies.transactionRepository,
            importBatchRepository: dependencies.importBatchRepository
        )
        let csv = Data("""
        timestamp,type,description,status,amount,currency
        2026-08-07 09:10:38 UTC,card_spend,McDonald's Wien,CLEARED,18.3,EUR
        2026-08-07 10:00:00 UTC,card_spend,McDonald's Wien,CLEARED,18.3,EUR
        2026-08-07 11:00:00 UTC,card_spend,BILLA,CLEARED,18.3,EUR
        """.utf8)
        let prepared = try await csvPipe.prepare(ImportFile(fileName: "card.csv", data: csv), into: accountID)

        // Eine vorhandene Buchung deckt genau eine neue Zeile ab; der zweite
        // gleiche Einkauf und der andere Händler kommen neu dazu.
        #expect(prepared.crossSourceDuplicates.count == 1)
        #expect(prepared.transactions.count == 2)
    }

    // MARK: - Summary-Konsistenz (#5)

    @Test("summaryMessage und Preview nutzen identisches Duplikat-Label")
    func summaryMessageMatchesPreview() {
        let result = ImportResult(
            providerIdentifier: "generic_csv",
            totalRows: 3,
            importedCount: 1,
            updatedCount: 1,
            duplicateCount: 2,
            failedCount: 1
        )
        #expect(result.summaryMessage.contains("\(ImportResult.duplicateLabel): 2"))
        #expect(result.summaryMessage.contains("Importiert: 1"))
        #expect(result.summaryMessage.contains("Aktualisiert (Vorgemerkt → Gebucht): 1"))
        #expect(result.summaryMessage.contains("Fehlgeschlagen: 1"))

        let replayed = ImportResult(
            providerIdentifier: "generic_csv",
            totalRows: 2,
            importedCount: 0,
            updatedCount: 0,
            duplicateCount: 2,
            failedCount: 0,
            isExactFileReplay: true
        )
        #expect(replayed.summaryMessage.contains(ImportDedupNotices.fileAlreadyImported))
    }
}

extension ImportDedupEdgeCasesTests {
    @Test("Gleiche Datei mit geänderter Textaufteilung wird pro Vorkommen erkannt, eine gelöschte Zeile bleibt importierbar")
    func replayAfterTextReflow() async throws {
        let dependencies = try makeDependencies()
        let pipe = pipeline(dependencies)
        let accountID = UUID()
        let file = ImportFile(fileName: "rows.csv", data: Data("""
        Booking Date,Description,Amount,Currency
        2026-03-01,Example North,-17.35,EUR
        2026-03-01,Example North,-17.35,EUR
        2026-03-02,Example South,-2.09,EUR
        """.utf8))
        _ = try await pipe.run(file, into: accountID)
        let repository = dependencies.transactionRepository
        var rows = try await repository.transactions(accountID: accountID, source: .genericCSV)
        #expect(rows.count == 3)
        for i in rows.indices where rows[i].amount.amount == -17.35 {
            rows[i].sourceFingerprint = "old-layout-\(i)"
            rows[i].rawDescription = "North Example"
        }
        try await repository.upsert(rows)
        let replay = try await pipe.prepare(file, into: accountID)
        #expect(replay.duplicateCount == 3)
        #expect(!replay.hasChanges)
        let deleted = try #require(rows.first { $0.amount.amount == -2.09 })
        try await repository.deleteTransactions(ids: [deleted.id])
        let incomplete = try await pipe.prepare(file, into: accountID)
        #expect(incomplete.isExactFileReplay)
        #expect(incomplete.duplicateCount == 2)
        #expect(incomplete.transactions.map(\.amount) == [deleted.amount])
    }

    @Test("Alter Import mit Valuta als Buchungstag wird erst nach Bestätigung korrigiert und lässt sich zurücknehmen")
    func replayAfterDateFix() async throws {
        let dependencies = try makeDependencies()
        let pipe = pipeline(dependencies)
        let accountID = UUID()
        let file = ImportFile(fileName: "value.csv", data: Data("""
        Booking Date,Value Date,Description,Amount,Currency
        2026-06-02,2026-05-31,Interest,3.75,EUR
        """.utf8))
        _ = try await pipe.run(file, into: accountID)
        let repository = dependencies.transactionRepository
        var old = try #require(await repository.transactions(accountID: accountID, source: .genericCSV).first)
        let valueDate = try #require(old.valueDate)
        old.bookedAt = valueDate
        old.valueDate = nil
        old.sourceFingerprint = "previous-reader"
        old.note = "Testnotiz"
        old.reviewed = true
        old.tagIDs = [UUID()]
        old.excludedFromAnalytics = true
        try await repository.upsert([old])
        let preview = try await pipe.prepare(file, into: accountID)
        #expect(preview.transactions.isEmpty)
        #expect(preview.updates.map(\.id) == [old.id])
        #expect(preview.updates.first?.valueDate == valueDate)
        #expect(preview.updates.first?.bookedAt == CSVDateParser.parse("02.06.2026"))
        #expect(preview.updates.first?.note == old.note)
        #expect(try await repository.transaction(id: old.id)?.valueDate == nil)
        let result = try await pipe.commit(preview)
        #expect(result.updatedCount == 1)
        #expect(try await repository.transaction(id: old.id)?.valueDate == valueDate)
        #expect(try await repository.count() == 1)
        let second = try await pipe.prepare(file, into: accountID)
        #expect(second.duplicateCount == 1)
        var after = try #require(await repository.transaction(id: old.id))
        after.note = "Nach der Aktualisierung geändert"
        try await repository.upsert([after])
        try await dependencies.importBatchRepository.rollbackImportBatch(id: try #require(preview.batch?.id))
        let restored = try #require(await repository.transaction(id: old.id))
        #expect(restored.bookedAt == valueDate)
        #expect(restored.valueDate == nil)
        #expect(restored.note == after.note)
        #expect(restored.reviewed)
        #expect(restored.excludedFromAnalytics)
        #expect(restored.tagIDs == old.tagIDs)
        #expect(restored.sourceFingerprint == old.sourceFingerprint)
    }

    @Test("Die identische alte Kartendatei erkennt auch stornierte Zeilen beim Wechsel zum allgemeinen Reader")
    func legacyCancelledReplay() async throws {
        let dependencies = try makeDependencies()
        let pipe = pipeline(dependencies)
        let accountID = UUID()
        let file = ImportFile(fileName: "card.csv", data: Data("""
        Date,Merchant,Amount,Currency,Status
        2026-05-01,Example Store,-9.50,EUR,CANCELLED
        """.utf8))
        let batch = ImportBatch(providerIdentifier: "legacy", sourceRaw: TransactionSource.legacyCardExportCSV.rawValue,
                                fileName: file.fileName, fileHashSHA256: ImportBatch.fileHash(of: file.data),
                                startedAt: .now, completedAt: .now, totalRows: 1, importedCount: 1, updatedCount: 0,
                                duplicateCount: 0, failedCount: 0)
        let row = Transaction(accountID: accountID, source: .legacyCardExportCSV, sourceFingerprint: "legacy",
                              status: .cancelled, kind: .purchase, amount: Money(amount: -9.50, currency: .eur),
                              bookedAt: CSVDateParser.parse("2026-05-01"), rawDescription: "Example Store", importBatchID: batch.id)
        try await dependencies.importBatchRepository.commitImport(batch: batch, inserts: [row], updates: [])
        let prepared = try await pipe.prepare(file, into: accountID)
        #expect(prepared.duplicateCount == 1)
        #expect(!prepared.hasChanges)
        let differentAccount = try await pipe.prepare(file, into: UUID())
        #expect(differentAccount.transactions.count == 1)
        let changedFile = ImportFile(fileName: "card.csv", data: file.data + Data("\n".utf8))
        let changed = try await pipe.prepare(changedFile, into: accountID)
        #expect(!changed.isExactFileReplay)
        #expect(changed.transactions.count == 1)
    }
}

// MARK: - Kartenabrechnung und Kartenexport (synthetische Gegenproben)

extension ImportDedupEdgeCasesTests {
    private static let cardHeader = "Date,Type,Description,Amount,Currency,Original Amount,Original Currency,Card,Status"

    /// Legt eine schon importierte Abrechnungszeile wie aus einem PDF-Auszug
    /// an: Hauptbetrag in Kontowährung, Originalbetrag ausdrücklich genannt.
    private func seedStatement(
        _ dependencies: AppDependencies, accountID: UUID,
        rows: [(name: String, amount: Decimal, currency: CurrencyCode, original: Decimal?, originalCurrency: CurrencyCode?)],
        day: String = "2026-11-03", card: String = "0000"
    ) async throws {
        let batch = ImportBatch(providerIdentifier: "generic", sourceRaw: TransactionSource.genericCSV.rawValue,
                                fileName: "statement.pdf", fileHashSHA256: UUID().uuidString,
                                startedAt: .now, completedAt: .now, totalRows: rows.count, importedCount: rows.count,
                                updatedCount: 0, duplicateCount: 0, failedCount: 0)
        let inserts = rows.enumerated().map { index, row in
            Transaction(accountID: accountID, source: .genericCSV, externalID: "REF-\(index)",
                        sourceFingerprint: "statement-\(index)", status: .booked,
                        kind: row.amount < 0 ? .purchase : .refund,
                        amount: Money(amount: row.amount, currency: row.currency),
                        bookedAt: CSVDateParser.parse(day),
                        rawDescription: "\(row.name) Location: Example City, Card ending \(card)",
                        originalCurrency: row.originalCurrency, originalAmount: row.original,
                        importBatchID: batch.id)
        }
        try await dependencies.importBatchRepository.commitImport(batch: batch, inserts: inserts, updates: [])
    }

    private func cardCSV(_ lines: String...) -> ImportFile {
        ImportFile(fileName: "card-\(UUID().uuidString).csv",
                   data: Data(([Self.cardHeader] + lines).joined(separator: "\n").utf8))
    }

    @Test("Kartenexport mit ausdrücklichem Originalbetrag deckt die Abrechnung genau einmal ab", arguments: [
        "2026-11-03,Card purchase,Example Cinema,-9.40,EUR,9.40,EUR,0000,booked",
        "2026-11-03,Card purchase,Example Cinema 123,-9.40,EUR,9.40,EUR,**** 0000,booked",
        "2026-11-03,Card purchase,EX Example Cinema,-9.40,EUR,9.40,EUR,XXXX XXXX XXXX 0000,booked",
        "2026-11-03,Card purchase,Example Cinema Lyon 12,-9.40,EUR,9.40,EUR,0000,booked",
        "2026-11-03,Card purchase,EXAMPLE-CINEMA,-9.40,EUR,9.40,EUR,0000,booked",
        // Alter Export ohne Kartenspalte: alle übrigen Merkmale stimmen exakt.
        "2026-11-03,Card purchase,Example Cinema,-9.40,EUR,9.40,EUR,,booked"
    ])
    func cardOriginalAmountMatches(line: String) async throws {
        let dependencies = try makeDependencies()
        let accountID = UUID()
        try await seedStatement(dependencies, accountID: accountID,
                                rows: [("Example Cinema", -12.37, .usd, 9.40, .eur)])
        let prepared = try await pipeline(dependencies).prepare(cardCSV(line), into: accountID)
        #expect(prepared.failedCount == 0)
        #expect(prepared.crossSourceDuplicates.count == 1)
        #expect(prepared.transactions.isEmpty)
        #expect(prepared.updates.isEmpty)
    }

    @Test("Abweichende Karte, Tag, Status, Richtung, Originalbetrag oder Teilwort bleiben getrennt", arguments: [
        "2026-11-03,Card purchase,Example Cinema,-9.40,EUR,9.40,EUR,9999,booked",
        "2026-11-04,Card purchase,Example Cinema,-9.40,EUR,9.40,EUR,0000,booked",
        "2026-11-03,Card purchase,Example Cinema,-9.40,EUR,9.40,EUR,0000,cancelled",
        "2026-11-03,Card purchase,Example Cinema,-9.40,EUR,9.40,EUR,0000,reversed",
        "2026-11-03,Card refund,Example Cinema,9.40,EUR,9.40,EUR,0000,booked",
        "2026-11-03,Card purchase,Example Cinema,-9.41,EUR,9.41,EUR,0000,booked",
        "2026-11-03,Card purchase,Example Cinema,-9.40,GBP,9.40,GBP,0000,booked",
        "2026-11-03,Card purchase,Example Cin,-9.40,EUR,9.40,EUR,0000,booked",
        "2026-11-03,Card purchase,Example Cinemas,-9.40,EUR,9.40,EUR,0000,booked",
        "2026-11-03,Card purchase,Cinema,-9.40,EUR,9.40,EUR,0000,booked",
        "2026-11-03,Card purchase,Other Example Cinema Store,-9.40,EUR,9.40,EUR,0000,booked"
    ])
    func cardOriginalAmountConflictsStaySeparate(line: String) async throws {
        let dependencies = try makeDependencies()
        let accountID = UUID()
        try await seedStatement(dependencies, accountID: accountID,
                                rows: [("Example Cinema", -12.37, .usd, 9.40, .eur)])
        let prepared = try await pipeline(dependencies).prepare(cardCSV(line), into: accountID)
        #expect(prepared.failedCount == 0)
        #expect(prepared.crossSourceDuplicates.isEmpty)
        #expect(prepared.duplicateCount == 0)
        #expect(prepared.updates.isEmpty)
        #expect(prepared.transactions.count == 1)
    }

    @Test("Zwei gleich passende Abrechnungszeilen werden nicht geraten")
    func ambiguousCardOriginalStaysSeparate() async throws {
        let dependencies = try makeDependencies()
        let accountID = UUID()
        try await seedStatement(dependencies, accountID: accountID, rows: [
            ("Example Cinema", -12.37, .usd, 9.40, .eur),
            ("Example Cinema", -12.38, .usd, 9.40, .eur)
        ])
        let prepared = try await pipeline(dependencies).prepare(
            cardCSV("2026-11-03,Card purchase,Example Cinema,-9.40,EUR,9.40,EUR,0000,booked"), into: accountID)
        #expect(prepared.crossSourceDuplicates.isEmpty)
        #expect(prepared.transactions.count == 1)
    }

    @Test("Direkt in Kontowährung gebuchte Kartenzahlung braucht Karte, Tag, Status und ganzen Händlernamen", arguments: [
        ("2026-11-03,Card purchase,Example Bakery,-5.00,EUR,,,0000,booked", true),
        ("2026-11-03,Card purchase,Example Bakery 7,-5.00,EUR,,,,booked", true),
        ("2026-11-03,Card purchase,Example Bakery,-5.00,EUR,5.00,EUR,0000,booked", true),
        ("2026-11-03,Card purchase,Example Bakery,-5.00,EUR,,,9999,booked", false),
        ("2026-11-05,Card purchase,Example Bakery,-5.00,EUR,,,0000,booked", false),
        ("2026-11-03,Card purchase,Example Bakery,-5.00,EUR,,,0000,cancelled", false),
        ("2026-11-03,Card purchase,Example Bake,-5.00,EUR,,,0000,booked", false),
        ("2026-11-03,Card purchase,Other Shop,-5.00,EUR,,,0000,booked", false),
        // Der Altbestand nennt keinen Originalbetrag: kein ausdrücklicher Widerspruch.
        ("2026-11-03,Card purchase,Example Bakery,-5.00,EUR,4.20,GBP,0000,booked", true)
    ])
    func directCardPayment(line: String, matches: Bool) async throws {
        let dependencies = try makeDependencies()
        let accountID = UUID()
        try await seedStatement(dependencies, accountID: accountID,
                                rows: [("Example Bakery", -5.00, .eur, nil, nil)])
        let prepared = try await pipeline(dependencies).prepare(cardCSV(line), into: accountID)
        #expect(prepared.failedCount == 0)
        #expect(prepared.crossSourceDuplicates.count == (matches ? 1 : 0))
        #expect(prepared.transactions.count == (matches ? 0 : 1))
        #expect(prepared.updates.isEmpty)
    }

    @Test("Ausdrücklich abweichender Originalbetrag oder Originalwährung verhindert die direkte Zuordnung", arguments: [
        ("2026-11-03,Card purchase,Example Bakery,-5.00,EUR,4.20,GBP,0000,booked", true),
        ("2026-11-03,Card purchase,Example Bakery,-5.00,EUR,4.30,GBP,0000,booked", false),
        ("2026-11-03,Card purchase,Example Bakery,-5.00,EUR,4.20,CHF,0000,booked", false)
    ])
    func directCardPaymentOriginalConflict(line: String, matches: Bool) async throws {
        let dependencies = try makeDependencies()
        let accountID = UUID()
        try await seedStatement(dependencies, accountID: accountID,
                                rows: [("Example Bakery", -5.00, .eur, 4.20, CurrencyCode("GBP"))])
        let prepared = try await pipeline(dependencies).prepare(cardCSV(line), into: accountID)
        #expect(prepared.failedCount == 0)
        #expect(prepared.crossSourceDuplicates.count == (matches ? 1 : 0))
        #expect(prepared.transactions.count == (matches ? 0 : 1))
    }

    @Test("Gemeinsame Orts- oder Kartenzusätze machen verschiedene Händler nicht gleich, Teilwörter auch nicht")
    func metadataAndPartialWordsDoNotMatch() async throws {
        let dependencies = try makeDependencies()
        let accountID = UUID()
        let batch = ImportBatch(providerIdentifier: "generic", sourceRaw: TransactionSource.genericCSV.rawValue,
                                fileName: "statement.pdf", fileHashSHA256: UUID().uuidString,
                                startedAt: .now, completedAt: .now, totalRows: 2, importedCount: 2,
                                updatedCount: 0, duplicateCount: 0, failedCount: 0)
        let stored = [("Alpha Location: Example City", Decimal(-7)), ("BREWERY", Decimal(-8))].enumerated().map { index, row in
            Transaction(accountID: accountID, source: .genericCSV, sourceFingerprint: "stored-\(index)", status: .booked,
                        kind: .purchase, amount: Money(amount: row.1, currency: .eur),
                        bookedAt: CSVDateParser.parse("2026-11-03"), rawDescription: row.0, importBatchID: batch.id)
        }
        try await dependencies.importBatchRepository.commitImport(batch: batch, inserts: stored, updates: [])
        let file = ImportFile(fileName: "plain.csv", data: Data("""
        Date,Description,Amount,Currency
        2026-11-03,Beta Location: Example City,-7.00,EUR
        2026-11-03,REWE,-8.00,EUR
        """.utf8))
        let prepared = try await pipeline(dependencies).prepare(file, into: accountID)
        #expect(prepared.crossSourceDuplicates.isEmpty)
        #expect(prepared.transactions.count == 2)

        let same = ImportFile(fileName: "same.csv", data: Data("""
        Date,Description,Amount,Currency
        2026-11-04,Alpha Location: Other Place,-7.00,EUR
        2026-11-03,Brewery Example,-8.00,EUR
        """.utf8))
        let matched = try await pipeline(dependencies).prepare(same, into: accountID)
        #expect(matched.crossSourceDuplicates.count == 2)
        #expect(matched.transactions.isEmpty)
    }

    @Test("Dieselbe Transaktions-ID auf einer anderen Karte wird nicht still zusammengeführt")
    func collidingIDOnOtherCard() async throws {
        let dependencies = try makeDependencies()
        let pipe = pipeline(dependencies)
        let accountID = UUID()
        let id = "6F1C2B4A-0000-4000-8000-000000000001"
        func file(_ card: String, _ tag: String) -> ImportFile {
            ImportFile(fileName: "ids-\(tag).csv", data: Data("""
            Date,Transaction ID,Type,Description,Amount,Currency,Card,Status
            2026-11-03,\(id),Card purchase,Example Cinema,-9.40,EUR,\(card),booked
            """.utf8))
        }
        _ = try await pipe.run(file("0000", "a"), into: accountID)
        let sameCard = try await pipe.prepare(file("**** 0000", "b"), into: accountID)
        #expect(sameCard.duplicateCount == 1)
        #expect(!sameCard.hasChanges)
        let otherCard = try await pipe.prepare(file("9999", "c"), into: accountID)
        #expect(otherCard.duplicateCount == 0)
        #expect(otherCard.updates.isEmpty)
        #expect(otherCard.transactions.count == 1)
    }

    @Test("Gespeichert werden nur die ausdrücklich gekürzten Endziffern, nie eine ganze Kartennummer")
    func onlyCardEndingIsStored() async throws {
        let dependencies = try makeDependencies()
        let accountID = UUID()
        let file = cardCSV(
            "2026-11-03,Card purchase,Example Cinema,-9.40,EUR,9.40,EUR,XXXX XXXX XXXX 0000,booked",
            "2026-11-04,Card purchase,Example Cafe,-3.10,EUR,3.10,EUR,4000 0012 3456 7899,booked",
            "2026-11-05,Card purchase,Example Shop,-4.20,EUR,4.20,EUR,4000001234567899,booked"
        )
        _ = try await pipeline(dependencies).run(file, into: accountID)
        let rows = try await dependencies.transactionRepository.transactions(accountID: accountID, source: .genericCSV)
        #expect(rows.count == 3)
        for row in rows {
            let stored = [row.rawDescription, row.rawMerchantName, row.merchantDisplayName, row.externalID, row.note]
                .compactMap { $0 }.joined(separator: " ")
            #expect(!stored.contains("XXXX"))
            #expect(!stored.contains("0012"))
            #expect(!stored.contains("3456"))
            #expect(!stored.contains("7899"))
        }
        #expect(rows.compactMap(CardStatementMatcher.ending) == ["0000"])
    }
}
