import Foundation
import Testing

@testable import FinanceTracker

@Suite("ZipArchiveReader")
struct ZipArchiveReaderTests {
    @Test("Kein ZIP wirft Fehler, fehlender Eintrag ebenfalls")
    func errorCases() throws {
        #expect(throws: ZipArchiveError.notAZipArchive) {
            _ = try ZipArchiveReader(data: Data("definitely not a zip".utf8))
        }

        let archive = try ZipArchiveReader(data: fixtureData("fixture_card_cashback", ext: "xlsx"))
        #expect(throws: ZipArchiveError.entryNotFound(name: "xl/does-not-exist.xml")) {
            _ = try archive.extractEntry("xl/does-not-exist.xml")
        }
    }
}

@Suite("XLSXConverter")
struct XLSXConverterTests {
    @Test("Konvertiert Kartenexport-xlsx zu CSV mit Header in erster Zeile")
    func convertsCardExportFixture() throws {
        let data = try fixtureData("fixture_card_cashback", ext: "xlsx")

        #expect(XLSXConverter.isZipArchive(data))

        let csv = try XLSXConverter.csvText(from: data)
        let lines = csv.split(separator: "\n", omittingEmptySubsequences: false)

        #expect(lines[0].hasPrefix("timestamp,type,description,status,amount,currency"))
        #expect(csv.contains("MCDONALDS 155"))
        #expect(csv.contains("18.3"))
        #expect(csv.contains("PENDING"))
        #expect(csv.contains("0.55"))

        let document = try CSVDocument(parsing: Data(csv.utf8))
        #expect(document.headers.first == "timestamp")
        #expect(document.recordCount == 6)
    }

    @Test("Spaltengaps werden mit leeren Zellen aufgefüllt")
    func columnGaps() throws {
        let xml = """
        <?xml version="1.0"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
        <sheetData>
        <row r="1"><c r="A1" t="s"><v>0</v></c><c r="C1"><v>5</v></c></row>
        </sheetData></worksheet>
        """.data(using: .utf8)!

        let rows = try WorksheetRowParser(sharedStrings: ["Header"]).parse(xml)
        #expect(rows.count == 1)
        #expect(rows[0].cells == ["Header", "", "5"])
    }

    private func rows(_ sheetData: String) throws -> [[String]] {
        let xml = "<worksheet><sheetData>\(sheetData)</sheetData></worksheet>"
        return try WorksheetRowParser(sharedStrings: []).parse(Data(xml.utf8)).map(\.cells)
    }

    @Test("Zellen ohne Zellbezug stehen nebeneinander, auch nach einer Zelle mit Bezug")
    func missingReferences() throws {
        #expect(try rows("""
        <row><c><v>1</v></c><c><v>2</v></c><c><v>3</v></c></row>\
        <row><c r="B2"><v>4</v></c><c><v>5</v></c></row>
        """) == [["1", "2", "3"], ["", "4", "5"]])
        #expect(throws: XLSXConverterError.malformedXML) { try rows("<row><c r=\"ZZZZZZ1\"><v>1</v></c></row>") }
    }

    @Test("Text aus mehreren Abschnitten bleibt vollständig, Lautschrift gehört nicht dazu")
    func inlineTextRuns() throws {
        #expect(try rows("""
        <row><c t="inlineStr"><is><r><t>REWE </t></r><r><t>Berlin</t></r><rPh sb="0" eb="1"><t>x</t></rPh></is></c></row>
        """) == [["REWE Berlin"]])
    }

    @Test("Zahlenformate: Datum, Uhrzeit und Zahl werden am Format erkannt", arguments: [
        ("dd.mm.yyyy", XLSXNumberFormats.Kind.date), ("[$-407]d. mmm yyyy;@", .date), ("yyyy\\-mm\\-dd hh:mm:ss.000", .date),
        ("mmmm", .date), ("h:mm AM/PM", .time), ("mm:ss.0", .time), ("[h]:mm:ss", .number), ("General", .number),
        ("#,##0.00 \"Tage\"", .number), ("#,##0.00 USD", .number), ("[Red]-0.00", .number), ("@", .number)
    ])
    func formatKinds(code: String, kind: XLSXNumberFormats.Kind) {
        #expect(XLSXNumberFormats.Kind(code: code) == kind)
    }

    @Test("Tageszahlen: Zählung ab 1900 mit falschem Schalttag, ab 1904, Uhrzeit und ungültige Tage")
    func serialDates() {
        let formats = XLSXNumberFormats(cellFormats: [.number, .date, .time])
        #expect(formats.text(forNumber: "46310", style: 1) == "2026-10-15")
        #expect(formats.text(forNumber: "46310.604166666664", style: 1) == "2026-10-15 14:30:00")
        #expect(formats.text(forNumber: "0.5", style: 2) == "12:00:00")
        #expect(formats.text(forNumber: "59", style: 1) == "1900-02-28")
        #expect(formats.text(forNumber: "60", style: 1) == "60")
        #expect(formats.text(forNumber: "61", style: 1) == "1900-03-01")
        #expect(formats.text(forNumber: "-1", style: 1) == "-1")
        #expect(formats.text(forNumber: "46310", style: 0) == "46310")
        #expect(formats.text(forNumber: "43.270000000000003", style: 0) == "43.27")
        #expect(formats.text(forNumber: "1234567890123456", style: 0) == "1234567890123456")
        let since1904 = XLSXNumberFormats(cellFormats: [.date], uses1904Dates: true)
        #expect(since1904.text(forNumber: "44848", style: 0) == "2026-10-15")
    }

    private func workbook(date1904: Bool, serials: [String], amount: String = "-12.5", balances: [String] = []) throws -> Data {
        let dataRows = serials.enumerated().map { index, serial in
            """
            <row><c s="1"><v>\(serial)</v></c><c t="inlineStr"><is><t>Laden \(index + 1)</t></is></c>\
            <c s="2"><v>\(amount)</v></c>\(balances.isEmpty ? "" : "<c s=\"2\"><v>\(balances[index])</v></c>")</row>
            """
        }.joined()
        let entries = [
            "xl/workbook.xml": """
            <workbook xmlns:r="r"><workbookPr date1904="\(date1904 ? 1 : 0)"/>\
            <sheets><sheet name="A" sheetId="1" r:id="rId1"/></sheets></workbook>
            """,
            "xl/_rels/workbook.xml.rels": """
            <Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>
            """,
            "xl/styles.xml": """
            <styleSheet><numFmts count="1"><numFmt numFmtId="164" formatCode="dd/mm/yyyy"/></numFmts>\
            <cellStyleXfs count="1"><xf numFmtId="0"/></cellStyleXfs>\
            <cellXfs count="3"><xf numFmtId="0"/><xf numFmtId="164"/><xf numFmtId="4"/></cellXfs></styleSheet>
            """,
            "xl/worksheets/sheet1.xml": """
            <worksheet><sheetData><row><c t="inlineStr"><is><t>Datum</t></is></c>\
            <c t="inlineStr"><is><t>Beschreibung</t></is></c><c t="inlineStr"><is><t>Betrag</t></is></c>\(balances.isEmpty ? "" : "<c t=\"inlineStr\"><is><t>Saldo</t></is></c>")</row>\
            \(dataRows)</sheetData></worksheet>
            """
        ]
        return try BackupArchiveWriter.archive(entries: entries.sorted { $0.key < $1.key }.map {
            .init(name: $0.key, data: Data($0.value.utf8))
        })
    }

    @Test("Tabelle mit echten Datumszellen wird importiert", arguments: [
        (false, ["46310", "46311"]), (true, ["44848", "44849"])
    ])
    func importsDateCells(date1904: Bool, serials: [String]) throws {
        let source = try StatementSource(ImportFile(fileName: "konto.xlsx", data: workbook(date1904: date1904, serials: serials)))
        let result = try GenericCSVProvider().parse(#require(source.table))
        #expect(result.issues.isEmpty)
        #expect(result.transactions.map(\.bookedAt) == [CSVDateParser.parse("2026-10-15"), CSVDateParser.parse("2026-10-16")])
        #expect(result.transactions.map(\.amount.amount) == [Decimal(string: "-12.5"), Decimal(string: "-12.5")])
        #expect(result.transactions.map(\.rawDescription) == ["Laden 1", "Laden 2"])
    }

    /// Rohwert, gerundet; mit und ohne die einmalige Reparatur beim Update.
    @Test("Tabelle, die eine frühere Version ungerundet übernommen hat, kommt nicht doppelt", arguments: [
        ("-43.270000000000003", "-43.27", nil), ("-1234.5600000000002", "-1234.56", nil),
        ("-0.30000000000000004", "-0.3", nil), ("-43.27", "-43.27", "1234.5600000000002")
    ] as [(String, String, String?)], [false, true])
    func unroundedImportIsRecognized(row: (raw: String, rounded: String, balance: String?), afterRepair: Bool) async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .csvImport)
        try await dependencies.accountRepository.upsert([account])
        let pipeline = ImportPipeline(
            providers: [GenericCSVProvider(fallbackCurrency: .eur)],
            transactionRepository: dependencies.transactionRepository,
            importBatchRepository: dependencies.importBatchRepository
        )
        func file(_ serials: [String]) throws -> ImportFile {
            ImportFile(fileName: "konto.xlsx", data: try workbook(
                date1904: false, serials: serials, amount: row.raw, balances: row.balance.map { [$0, "1191.29"] } ?? []
            ))
        }
        #expect(try await pipeline.run(file(["46310"]), into: account.id).importedCount == 1)
        // So lag die Buchung nach dem Import mit einer Version bis 0.9.2.
        var stored = try #require(try await dependencies.transactionRepository.transactions(matching: TransactionQuery()).first)
        #expect(stored.amount.amount == Decimal(string: row.rounded))
        stored.amount = Money(amount: try #require(Decimal(string: row.raw)), currency: .eur)
        stored.sourceFingerprint = TransactionFingerprinter.fingerprint(
            source: stored.source, accountID: account.id, bookingDate: stored.bookedAt, amount: stored.amount,
            merchantOrDescription: stored.rawMerchantName ?? stored.rawDescription ?? "",
            balanceAfter: row.balance.flatMap { Decimal(string: $0) }, occurrence: 1
        )
        try await dependencies.transactionRepository.upsert([stored])
        if afterRepair {
            await SystemCatalogSeeder(dependencies: dependencies).repairRestoredData()
            let repaired = try await dependencies.transactionRepository.transaction(id: stored.id)
            #expect(repaired?.amount.amount == Decimal(string: row.rounded))
        }

        // Ein späterer Export enthält die alte Zeile und eine neue.
        let again = try await pipeline.run(file(["46310", "46311"]), into: account.id)
        #expect(again.importedCount == 1)
        #expect(again.duplicateCount == 1)
        #expect(try await dependencies.transactionRepository.count() == 2)
    }

    @Test("Beträge mit vielen Stellen aus anderen Quellen rundet die Reparatur nicht")
    func repairKeepsLongAmountsOfOtherSources() async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Depot", type: .checking, currency: .eur, source: .csvImport)
        try await dependencies.accountRepository.upsert([account])
        let amount = try #require(Decimal(string: "0.123456789012345678"))
        let booking = Transaction(accountID: account.id, source: .genericCSV, amount: Money(amount: amount, currency: .eur), bookedAt: Date())
        try await dependencies.transactionRepository.upsert([booking])
        await SystemCatalogSeeder(dependencies: dependencies).repairRestoredData()
        #expect(try await dependencies.transactionRepository.transaction(id: booking.id)?.amount.amount == amount)
    }
}
