import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import FinanceTracker

/// PDF-Kontoauszüge: Das Test-PDF wird hier gezeichnet (künstliche Daten),
/// damit kein echter Auszug im Repository liegt.
@Suite("PDFStatementImport")
struct PDFStatementImportTests {
    private struct Text {
        let string: String
        let x: CGFloat
        /// Abstand von der Seitenoberkante.
        let top: CGFloat
    }

    private static let pageSize = CGSize(width: 595, height: 842)
    private static let columns: (date: CGFloat, type: CGFloat, text: CGFloat, incoming: CGFloat, outgoing: CGFloat, balance: CGFloat) =
        (74, 110, 190, 350, 425, 510)

    private static func header(top: CGFloat) -> [Text] {
        [
            Text(string: "DATUM", x: columns.date, top: top),
            Text(string: "TYP", x: columns.type, top: top),
            Text(string: "BESCHREIBUNG", x: columns.text, top: top),
            Text(string: "ZAHLUNGSEINGANG", x: columns.incoming, top: top),
            Text(string: "ZAHLUNGSAUSGANG", x: columns.outgoing, top: top),
            Text(string: "SALDO", x: columns.balance, top: top)
        ]
    }

    /// Eine Buchung im Stil eines Auszugs: Datum über zwei Zeilen, die
    /// Beschreibung ggf. über drei, Betrag und Saldo auf der mittleren.
    private static func row(
        top: CGFloat,
        day: String,
        year: String,
        type: String,
        description: [String],
        incoming: String? = nil,
        outgoing: String? = nil,
        balance: String
    ) -> [Text] {
        var texts = [
            Text(string: day, x: columns.date, top: top - 5),
            Text(string: year, x: columns.date, top: top + 5),
            Text(string: type, x: columns.type, top: top),
            Text(string: balance, x: columns.balance, top: top)
        ]
        let firstLine = top - CGFloat(description.count - 1) * 5
        for (index, line) in description.enumerated() {
            texts.append(Text(string: line, x: columns.text, top: firstLine + CGFloat(index) * 10))
        }
        if let incoming { texts.append(Text(string: incoming, x: columns.incoming, top: top)) }
        if let outgoing { texts.append(Text(string: outgoing, x: columns.outgoing, top: top)) }
        return texts
    }

    private static func footer(page: Int) -> [Text] {
        [
            Text(string: "Beispielbank GmbH   HRB 244347 B   Umsatzsteuer-ID DE123456789", x: 74, top: 790),
            Text(string: "Seite \(page) von 2", x: 480, top: 805)
        ]
    }

    private static func makePDF(pages: [[Text]], fontSize: CGFloat = 6) -> Data {
        let data = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: pageSize)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return Data()
        }
        let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        for page in pages {
            context.beginPDFPage(nil)
            for text in page {
                let attributed = NSAttributedString(
                    string: text.string,
                    attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
                )
                context.textPosition = CGPoint(x: text.x, y: pageSize.height - text.top)
                CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    private static var statement: Data {
        let pageOne: [Text] =
            [Text(string: "KONTOÜBERSICHT   Anfangssaldo 1.000,00 €", x: 74, top: 120)]
            + header(top: 200)
            + row(top: 230, day: "01 Juli", year: "2026", type: "Zinsen", description: ["Zinszahlung"], incoming: "8,04 €", balance: "1.008,04 €")
            + row(top: 270, day: "02 Juli", year: "2026", type: "Kartentransaktion", description: ["SUPERMARKT MUSTER"], outgoing: "15,73 €", balance: "992,31 €")
            + row(
                top: 320, day: "16 Sept.", year: "2026", type: "Handel",
                description: ["Savings plan execution XX0000000001", "Beispiel World ETF,", "quantity: 2.844788"],
                outgoing: "50,00 €", balance: "942,31 €"
            )
            + footer(page: 1)
        let pageTwo: [Text] =
            header(top: 120)
            + row(top: 150, day: "10 Okt.", year: "2026", type: "Kartentransaktion", description: ["RESTAURANT BEISPIEL"], outgoing: "19,80 €", balance: "922,51 €")
            // Ein anderer Abschnitt unter der Umsatztabelle gehört nicht dazu.
            + [
                Text(string: "BARMITTELÜBERSICHT", x: 74, top: 230),
                Text(string: "TREUHANDKONTEN", x: 74, top: 260),
                Text(string: "SALDO", x: columns.balance, top: 260),
                Text(string: "Musterbank", x: 74, top: 280),
                Text(string: "4.000,00 €", x: columns.balance, top: 280)
            ]
            + footer(page: 2)
        return makePDF(pages: [pageOne, pageTwo])
    }

    @Test("Kurzdaten im Auszugszeitraum, fehlende Textüberschrift und nachgestelltes Minus")
    func shortDateAndAmount() throws {
        let header = [
            Text(string: "Statement Date: 03/13/2024", x: 45, top: 20),
            Text(string: "Statement Dates 2/11/24 thru 3/12/24", x: 220, top: 42),
            Text(string: "Date", x: 42, top: 80), Text(string: "Amount", x: 439, top: 80),
            Text(string: "Balance", x: 537, top: 80)
        ]
        let row: [Text] = [
            Text(string: "2/15", x: 42, top: 100), Text(string: "Cafe", x: 73, top: 100),
            Text(string: "5.21-", x: 443, top: 100), Text(string: "19.79", x: 541, top: 100),
            Text(string: "2/16", x: 42, top: 113), Text(string: "Interest", x: 73, top: 113),
            Text(string: "1.21", x: 443, top: 118), Text(string: "21.00", x: 541, top: 118)
        ]
        let source = try StatementSource(ImportFile(data: Self.makePDF(pages: [header + row], fontSize: 8)))
        let result = try GenericCSVProvider(fallbackCurrency: .usd).parse(#require(source.table))
        #expect(result.issues.isEmpty)
        #expect(result.transactions.map(\.amount.amount) == [Decimal(string: "-5.21"), Decimal(string: "1.21")])
        #expect(result.transactions.last?.bookedAt == CSVDateParser.parse("2024-02-16"))
        #expect(result.transactions.first?.rawDescription == "Cafe")
    }

    @Test("Mehrere Kontoabschnitte dürfen nicht als ein Konto übernommen werden")
    func rejectsMixedAccounts() throws {
        let entries = Self.header(top: 100) + Self.row(top: 130, day: "21 Jan.", year: "2026",
            type: "Kartenzahlung", description: ["Cafe"], outgoing: "2,00", balance: "8,00")
        let pages = ["001200", "001300"].map { [Text(string: "Account Number: \($0)", x: 40, top: 52)] + entries }
        #expect(throws: ImportError.self) { try PDFStatementConverter.extract(from: Self.makePDF(pages: pages)) }
    }

    @Test("Eine fehlende Folgeseite verlangt den Abgleich mit dem Original")
    func checksPagination() throws {
        let entries = Self.header(top: 100) + Self.row(top: 124, day: "21 Jan.", year: "2026",
            type: "Kartenzahlung", description: ["Cafe"], outgoing: "2,00", balance: "8,00")
        let part = try PDFStatementConverter.extract(from: Self.makePDF(pages: [entries + Self.footer(page: 1)]))
        #expect(part.pages.first?.paginationMismatch == true)
        #expect(part.pages.first?.needsReview == true)
        let all = try PDFStatementConverter.extract(from: Self.makePDF(pages: [
            entries + Self.footer(page: 1), entries + Self.footer(page: 2)
        ]))
        #expect(all.pages.allSatisfy { !$0.paginationMismatch })
    }

    @Test("Umsatztabelle eines PDF-Auszugs wird über mehrere Seiten gelesen, Fußzeilen und Nachbarabschnitte nicht")
    func readsStatementTable() async throws {
        let file = ImportFile(fileName: "auszug.pdf", data: Self.statement)
        #expect(PDFStatementConverter.isPDF(file.data))

        let normalized = try StatementSource(file).normalized
        let provider = GenericCSVProvider(fallbackCurrency: .eur)
        #expect(try await provider.canHandle(normalized))

        let result = try await provider.parse(normalized)
        #expect(result.issues.isEmpty)
        #expect(result.totalRows == 4)
        #expect(result.transactions.map(\.amount.amount) == [
            Decimal(string: "8.04")!, Decimal(string: "-15.73")!, -50, Decimal(string: "-19.80")!
        ])

        let calendar = Calendar(identifier: .gregorian)
        let dates = result.transactions.compactMap(\.bookedAt).map {
            calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: $0)
        }
        #expect(dates.map(\.day) == [1, 2, 16, 10])
        #expect(dates.map(\.month) == [7, 7, 9, 10])
        #expect(dates.allSatisfy { $0.year == 2026 })

        #expect(result.transactions[1].rawDescription == "SUPERMARKT MUSTER")
        // Mehrzeilige Beschreibung bleibt in Lesereihenfolge zusammen.
        #expect(result.transactions[2].rawDescription
            == "Savings plan execution XX0000000001 Beispiel World ETF, quantity: 2.844788")
        #expect(result.transactions[2].suggestedCategoryID == Category.investments.id)
        #expect(result.transactions[3].suggestedCategoryID == nil)
    }

    /// Monatsauszug eines Tagesgeld-/Verrechnungskontos: Der Stand steht nur
    /// im Kopf, die Tabelle hat keine Saldo-Spalte.
    private static var savingsStatement: Data {
        makePDF(pages: [[
            Text(string: "Kontoauszug", x: 74, top: 80),
            Text(string: "Kontostand am 01.09.2026", x: 74, top: 110),
            Text(string: "1.000,00 EUR", x: 300, top: 110),
            Text(string: "Kontostand am 30.09.2026", x: 74, top: 125),
            Text(string: "1.004,20 EUR", x: 300, top: 125),
            Text(string: "Buchung", x: 74, top: 170),
            Text(string: "Wertstellung", x: 140, top: 170),
            Text(string: "Beschreibung", x: 220, top: 170),
            Text(string: "Betrag", x: 480, top: 170),
            Text(string: "01.09.2026", x: 74, top: 190),
            Text(string: "31.08.2026", x: 140, top: 190),
            Text(string: "Erhaltene Zinsen", x: 220, top: 190),
            Text(string: "+4,20 EUR", x: 480, top: 190)
        ]])
    }

    @Test("„Übertrag“ mit Text ist eine Buchung, „Zinsen für“ unter einer Buchung beendet die Tabelle nicht")
    func transferRowsAreNoCarryOver() throws {
        typealias Word = PDFStatementConverter.Word
        func line(_ y: Double, _ cells: (x: Double, text: String)...) -> [Word] {
            cells.map { Word(text: $0.text, minX: $0.x, maxX: $0.x + Double($0.text.count) * 5, midY: y, height: 8) }
        }
        let page = [
            line(100, (50, "Datum"), (130, "Beschreibung"), (450, "Betrag")),
            line(120, (50, "02.09.2026"), (130, "Übertrag Sparkonto"), (450, "-200,00")),
            line(140, (50, "03.09.2026"), (130, "Gutschrift"), (450, "3,10")),
            line(152, (130, "Zinsen für das 3. Quartal")),
            line(172, (50, "04.09.2026"), (130, "Bäckerei"), (450, "-4,50")),
            line(192, (50, "04.09.2026"), (130, "Übertrag auf Blatt 2"), (450, "-201,40"))
        ].flatMap { $0 }

        let csv = try PDFStatementConverter.csvText(fromPages: [page])
        #expect(csv.contains("Sparkonto"))
        #expect(csv.contains("Bäckerei"))
        #expect(!csv.contains("Blatt 2"))
    }

    private func makePipeline(
        account: Account, baseCurrency: CurrencyCode = .eur
    ) async throws -> (AppDependencies, ImportPipeline) {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: baseCurrency)
        try await dependencies.accountRepository.upsert([account])
        return (dependencies, ImportPipeline.complete(dependencies))
    }

    @Test("Kontostand aus dem Kopf eines PDF-Auszugs wird beim Import übernommen")
    func importsHeaderBalance() async throws {
        let account = Account(name: "Tagesgeld", type: .savings, currency: .eur, source: .csvImport)
        let (dependencies, pipeline) = try await makePipeline(account: account)
        let prepared = try await pipeline.prepare(ImportFile(fileName: "auszug.pdf", data: Self.savingsStatement), into: account.id)
        #expect(prepared.transactions.map(\.amount.amount) == [Decimal(string: "4.20")!])
        #expect(prepared.transactions.first?.kind == .income)
        #expect(prepared.reportedBalance?.amount == Money(amount: Decimal(string: "1004.20")!, currency: .eur))

        _ = try await pipeline.commit(prepared)
        let stored = try #require(try await dependencies.accountRepository.account(id: account.id))
        #expect(stored.reportedBalance?.amount.amount == Decimal(string: "1004.20")!)
    }

    /// Kontoauszug mit Bilanz-Kästen: Stichwort, Betrag und Datum stehen
    /// untereinander, Stand in USD, darunter eine Umsatztabelle.
    private static var boxedStatement: Data {
        makePDF(pages: [[
            Text(string: "Account statement", x: 74, top: 60),
            Text(string: "Opening balance", x: 74, top: 100),
            Text(string: "Closing balance", x: 250, top: 100),
            Text(string: "Available balance", x: 420, top: 100),
            Text(string: "$0.00", x: 74, top: 115),
            Text(string: "$812.40", x: 250, top: 115),
            Text(string: "$812.40", x: 420, top: 115),
            Text(string: "at start of 1 May 2026", x: 74, top: 130),
            Text(string: "at end of 31 Oct 2026", x: 250, top: 130),
            Text(string: "after pending transactions", x: 420, top: 130),
            Text(string: "Date", x: 74, top: 180),
            Text(string: "Description", x: 160, top: 180),
            Text(string: "Amount (USD)", x: 420, top: 180),
            Text(string: "12 May 2026", x: 74, top: 200),
            Text(string: "Top-up", x: 160, top: 200),
            Text(string: "+$900.00", x: 420, top: 200),
            Text(string: "13 May 2026", x: 74, top: 220),
            Text(string: "Supermarket", x: 160, top: 220),
            Text(string: "-$87.60", x: 420, top: 220)
        ]])
    }

    @Test("Stand aus Bilanz-Kästen in Fremdwährung: nur der Stand wird übernommen und umgerechnet")
    @MainActor
    func boxedBalanceOnly() async throws {
        let account = Account(name: "Karte", type: .creditCard, currency: .eur, source: .csvImport)
        let (dependencies, pipeline) = try await makePipeline(account: account)
        let prepared = try await pipeline.prepare(ImportFile(fileName: "statement.pdf", data: Self.boxedStatement), into: account.id)
        #expect(prepared.reportedBalance?.amount == Money(amount: Decimal(string: "812.40")!, currency: .usd))
        #expect(prepared.reportedBalanceIsNew)
        #expect(!prepared.transactions.isEmpty)

        try await pipeline.commitBalanceOnly(prepared)
        #expect(try await dependencies.transactionRepository.count() == 0)
        #expect(try await dependencies.importBatchRepository.batches().isEmpty)

        let balances = try await LoadAccountBalances(
            accountRepository: dependencies.accountRepository,
            transactionRepository: dependencies.transactionRepository
        ).execute(converter: CurrencyConverter(eurPerUnit: [.usd: Decimal(string: "0.9")!]))
        let summary = try #require(balances.active.first)
        #expect(summary.balance == Money(amount: Decimal(string: "731.16")!, currency: .eur))
        #expect(summary.balanceConvertedFrom == Money(amount: Decimal(string: "812.40")!, currency: .usd))
    }

    @Test("Eng gesetzte Hinweise mit Wertstellung und Betrag sind keine Tabellenüberschrift")
    func mergedProseAndCompactHeading() throws {
        typealias Word = PDFStatementConverter.Word
        func compact(_ text: String, y: Double) -> [Word] {
            var x = 20.0
            return text.components(separatedBy: " ").map { token in
                let end = x + 5 * Double(token.count)
                defer { x = end + 2 }
                return Word(text: token, minX: x, maxX: end, midY: y, height: 10)
            }
        }
        let note = compact("Für die Wertstellung einzelner Buchungen ist der genannte Betrag maßgeblich", y: 20)
        #expect(throws: PDFStatementError.noTable) {
            try PDFStatementConverter.csvText(fromPages: [note])
        }
        // Eine kurze Überschrift ohne breite Zwischenräume bleibt lesbar.
        let page = note + compact("Datum Beschreibung Betrag", y: 50) + [
            Word(text: "01.03.2026", minX: 20, maxX: 44, midY: 72, height: 10),
            Word(text: "Kiosk", minX: 47, maxX: 70, midY: 72, height: 10),
            Word(text: "-4,90", minX: 109, maxX: 135, midY: 72, height: 10)
        ]
        let table = try CSVDocument(parsing: PDFStatementConverter.csvText(fromPages: [page]))
        #expect(table.records.count == 1)
        #expect(table.records.first?.contains("-4,90") == true)
    }

    @Test("PDF ohne Umsatztabelle wird mit verständlicher Meldung abgelehnt")
    func rejectsPDFWithoutTable() {
        let data = Self.makePDF(pages: [[Text(string: "Nur ein Brief ohne Tabelle", x: 74, top: 100)]])
        #expect(throws: ImportError.unsupportedFormat(
            reason: "Im PDF wurde keine Transaktionstabelle mit Datum und Betrag gefunden."
        )) {
            try StatementSource(ImportFile(fileName: "brief.pdf", data: data)).normalized
        }
    }

    @Test("Nur Geldbeträge verankern eine Buchungszeile")
    func amountShape() {
        #expect(PDFStatementConverter.looksLikeAmount("1.234,56"))
        #expect(PDFStatementConverter.looksLikeAmount("1\u{2019}234.56"))
        #expect(PDFStatementConverter.looksLikeAmount("(120.50)"))
        #expect(PDFStatementConverter.looksLikeAmount("8,04€"))
        #expect(PDFStatementConverter.looksLikeAmount("-12.50"))
        #expect(!PDFStatementConverter.looksLikeAmount("244347"))
        #expect(!PDFStatementConverter.looksLikeAmount("DE307510626"))
        #expect(!PDFStatementConverter.looksLikeAmount("1"))
    }

    @Test("Datumsangaben mit Monatsnamen")
    func monthNameDates() {
        #expect(CSVDateParser.parse("01 Juli 2024") == CSVDateParser.parse("01.07.2024"))
        #expect(CSVDateParser.parse("12. Okt. 2026") == CSVDateParser.parse("12.10.2026"))
        #expect(CSVDateParser.parse("16 Sept. 2026") == CSVDateParser.parse("16.09.2026"))
        #expect(CSVDateParser.parse("3 März 2025") == CSVDateParser.parse("03.03.2025"))
        #expect(CSVDateParser.parse("31 Feb. 2026") == nil)
    }

    @Test("Zwei gleiche Buchungen am selben Tag bleiben über den Kontostand unterscheidbar")
    func balanceKeepsIdenticalBookingsApart() async throws {
        let csv = """
        Datum;Beschreibung;Betrag;Saldo
        02.07.2026;BAECKEREI MUSTER;-3,50;996,50
        02.07.2026;BAECKEREI MUSTER;-3,50;993,00
        """
        let result = try await GenericCSVProvider(fallbackCurrency: .eur)
            .parse(ImportFile(fileName: "auszug.csv", data: Data(csv.utf8)))
        #expect(result.transactions.map(\.balanceAfter) == [Decimal(string: "996.50")!, 993])

        let accountID = UUID()
        let fingerprints = Set(result.transactions.map {
            TransactionFingerprinter.fingerprint(
                source: .genericCSV,
                accountID: accountID,
                bookingDate: $0.bookedAt,
                amount: $0.amount,
                merchantOrDescription: $0.rawDescription,
                balanceAfter: $0.balanceAfter
            )
        })
        #expect(fingerprints.count == 2)
    }

    /// Synthetischer Krypto-Kartenauszug:
    /// Spalten `Date | Description | Amount (USD) | Reference`, darunter je
    /// Buchung eine Krypto-Nebenangabe (`10.887 liquidEUR`) direkt unter dem
    /// USD-Betrag sowie `Location:`- und `Original: EUR …`-Zeilen unter dem
    /// Händlernamen. Seite 2 führt eine leere `Pending transactions`-Tabelle.
    private static var cryptoCardStatement: Data {
        let pageOne: [Text] = [
            Text(string: "Card statement", x: 48, top: 80),
            Text(string: "1 Oct 2026 - 31 Oct 2026 · Card ending 0000", x: 48, top: 96),
            Text(string: "Amount in", x: 68, top: 140),
            Text(string: "$0.00", x: 68, top: 158),
            Text(string: "Amount out", x: 237, top: 140),
            Text(string: "$70.91", x: 237, top: 158),
            Text(string: "Activity", x: 48, top: 200),
            Text(string: "Date", x: 56, top: 230),
            Text(string: "Description", x: 122, top: 230),
            Text(string: "Amount (USD)", x: 327, top: 230),
            Text(string: "Reference", x: 385, top: 230),

            Text(string: "1 Oct 2026", x: 56, top: 254),
            Text(string: "Spar", x: 122, top: 254),
            Text(string: "-$12.54", x: 337, top: 254),
            Text(string: "11111111-1111-4111-8111-111111111111", x: 385, top: 253),
            Text(string: "Location: WIEN, AT, Card ending 0000", x: 122, top: 266),
            Text(string: "10.887 liquidEUR", x: 320, top: 266),
            Text(string: "Original: EUR 11.12 (1 EUR = 1.1279 USD)", x: 122, top: 276),

            Text(string: "3 Oct 2026", x: 56, top: 298),
            Text(string: "McDonald's", x: 122, top: 298),
            Text(string: "-$21.69", x: 337, top: 298),
            Text(string: "22222222-2222-4222-8222-222222222222", x: 385, top: 297),
            Text(string: "Location: WIEN, AT, Card ending 0000", x: 122, top: 310),
            Text(string: "18.8844 liquidEUR", x: 316, top: 310),
            Text(string: "Original: EUR 19.30 (1 EUR = 1.1241 USD)", x: 122, top: 320),

            Text(string: "8 Oct 2026", x: 56, top: 342),
            Text(string: "Alza.cz", x: 122, top: 342),
            Text(string: "-$36.68", x: 335, top: 342),
            Text(string: "33333333-3333-4333-8333-333333333333", x: 385, top: 341),
            Text(string: "Location: Prague, CZ, Card ending 0000", x: 122, top: 354),
            // Auch eine Krypto-Zeile mit genau zwei Nachkommastellen darf keine
            // zweite Buchung erzeugen.
            Text(string: "32.05 liquidEUR", x: 314, top: 354),
            Text(string: "Original: EUR 32.77 (1 EUR = 1.1192 USD)", x: 122, top: 364),

            Text(string: "Card Issuer Example · support@example.test", x: 48, top: 740),
            Text(string: "Page 1 of 2", x: 508, top: 740)
        ]
        let pageTwo: [Text] = [
            Text(string: "Pending transactions", x: 48, top: 104),
            Text(string: "Date", x: 56, top: 134),
            Text(string: "Description", x: 139, top: 134),
            Text(string: "Transaction amount", x: 389, top: 134),
            Text(string: "USD", x: 527, top: 134),
            Text(string: "No pending transactions at the document boundary.", x: 56, top: 158)
        ]
        return makePDF(pages: [pageOne, pageTwo])
    }

    @Test("Krypto-Kartenauszug wird ohne manuelle Spaltenzuordnung erkannt")
    @MainActor
    func autoDetectsCryptoCardStatementPDF() async throws {
        let account = Account(name: "Krypto-Karte", type: .cryptoCard, currency: .usd, source: .csvImport)
        let (_, pipeline) = try await makePipeline(account: account)

        let file = ImportFile(fileName: "card-statement.pdf", data: Self.cryptoCardStatement)
        let prepared = try await pipeline.prepare(file, into: account.id)
        #expect(prepared.issues.isEmpty)
        #expect(prepared.reportedBalance == nil)
        #expect(prepared.transactions.count == 3)
        #expect(prepared.transactions.map(\.amount) == [
            Money(amount: Decimal(string: "-12.54")!, currency: .usd),
            Money(amount: Decimal(string: "-21.69")!, currency: .usd),
            Money(amount: Decimal(string: "-36.68")!, currency: .usd)
        ])
        #expect(prepared.transactions.map(\.externalID) == [
            "11111111-1111-4111-8111-111111111111",
            "22222222-2222-4222-8222-222222222222",
            "33333333-3333-4333-8333-333333333333"
        ])
        #expect(prepared.transactions.map(\.originalAmount) == [
            Decimal(string: "11.12")!,
            Decimal(string: "19.30")!,
            Decimal(string: "32.77")!
        ])
        #expect(prepared.transactions.allSatisfy { $0.originalCurrency == .eur })

        // Händler-Normalisierung schneidet Location:/Original:-Metadaten sauber ab.
        let normalizer = MerchantNormalizer()
        #expect(normalizer.canonicalDisplayName(from: prepared.transactions[0].rawDescription) == "SPAR")
        #expect(normalizer.canonicalDisplayName(from: prepared.transactions[1].rawDescription) == "McDonald's")
        #expect(normalizer.canonicalDisplayName(from: prepared.transactions[2].rawDescription) == "Alza.cz")
    }

    @Test("Zentrierter Kontoauszug (9pt, zweizeiliges Datum) wird nicht fälschlich als kopf-ausgerichtet erkannt")
    func centeredStatementWithLargerFontAndSingleLineFirstRowDoesNotLoseDates() async throws {
        // Realistische Schriftgröße (9pt -> Zeichenhöhe ~10.5pt) mit zweizeiligem
        // Datum (±4.5pt um den Betrag) und einzeiliger erster Zeile, gefolgt von
        // mehrzeiliger Sparplan-Buchung und Kartenzahlung.
        let cols: (date: CGFloat, type: CGFloat, text: CGFloat, incoming: CGFloat, outgoing: CGFloat, balance: CGFloat) =
            (40, 95, 175, 320, 425, 530)
        let pageOne: [Text] = [
            Text(string: "DATUM", x: cols.date, top: 160),
            Text(string: "TYP", x: cols.type, top: 160),
            Text(string: "BESCHREIBUNG", x: cols.text, top: 160),
            Text(string: "ZAHLUNGSEINGANG", x: cols.incoming, top: 160),
            Text(string: "ZAHLUNGSAUSGANG", x: cols.outgoing, top: 160),
            Text(string: "SALDO", x: cols.balance, top: 160),

            Text(string: "01 Nov.", x: cols.date, top: 195.5),
            Text(string: "2026", x: cols.date, top: 204.5),
            Text(string: "Zinsen", x: cols.type, top: 200),
            Text(string: "Interest payment", x: cols.text, top: 200),
            Text(string: "8,98 €", x: cols.incoming, top: 200),
            Text(string: "1.008,98 €", x: cols.balance, top: 200),

            Text(string: "02 Nov.", x: cols.date, top: 245.0),
            Text(string: "2026", x: cols.date, top: 255.0),
            Text(string: "Handel", x: cols.type, top: 250),
            Text(string: "Savings plan execution", x: cols.text, top: 240),
            Text(string: "US19260Q1076 COINBASE", x: cols.text, top: 250),
            Text(string: "quantity: 0.033545", x: cols.text, top: 260),
            Text(string: "4,21 €", x: cols.outgoing, top: 250),
            Text(string: "1.004,77 €", x: cols.balance, top: 250),

            Text(string: "03 Nov.", x: cols.date, top: 295.0),
            Text(string: "2026", x: cols.date, top: 305.0),
            Text(string: "Kartentransaktion", x: cols.type, top: 300),
            Text(string: "Spar Dankt 4161", x: cols.text, top: 300),
            Text(string: "16,82 €", x: cols.outgoing, top: 300),
            Text(string: "987,95 €", x: cols.balance, top: 300)
        ]
        let pdf = Self.makePDF(pages: [pageOne], fontSize: 9)
        let normalized = try StatementSource(ImportFile(fileName: "Kontoauszug.pdf", data: pdf)).normalized
        let result = try await GenericCSVProvider(fallbackCurrency: .eur).parse(normalized)
        #expect(result.issues.isEmpty)
        #expect(result.totalRows == 3)
        #expect(result.transactions.count == 3)
        #expect(result.transactions.map(\.amount.amount) == [
            Decimal(string: "8.98")!, Decimal(string: "-4.21")!, Decimal(string: "-16.82")!
        ])
    }

    @Test("Nummerierte Bedingungen hinter dem Auszug sind keine Folgeseite", arguments: [false, true])
    func numberedTermsAreNoContinuation(rowsFollow: Bool) throws {
        let pageOne = Self.header(top: 150)
            + Self.row(top: 190, day: "01 Okt.", year: "2026", type: "Kartentransaktion", description: ["BAECKEREI NORD"], outgoing: "4,50 €", balance: "995,50 €")
        let terms: [Text] = [
            Text(string: "15.10.", x: Self.columns.date, top: 120),
            Text(string: "Einwendungen sind sofort zu erheben", x: Self.columns.text, top: 120)
        ]
        let entry = Self.row(top: 160, day: "03 Okt.", year: "2026", type: "Kartentransaktion", description: ["CAFE MUSTER"], outgoing: "6,20 €", balance: "989,30 €")
        let pdf = Self.makePDF(pages: [pageOne, rowsFollow ? terms + entry : terms])
        let result = try GenericCSVProvider(fallbackCurrency: .eur)
            .parse(#require(try StatementSource(ImportFile(fileName: "auszug.pdf", data: pdf)).table))
        #expect(result.transactions.map(\.amount.amount) == (rowsFollow ? ["-4.50", "-6.20"] : ["-4.50"]).map { Decimal(string: $0)! })
    }

    @Test("Mehrseitiges PDF ohne wiederholte Kopfzeile auf Seite 2 liest Folgeseite, ignoriert Anhangsseite")
    func readsContinuationPageWithoutRepeatedHeaderAndSkipsAppendix() async throws {
        let pageOne: [Text] =
            [Text(string: "Kontoauszug", x: 74, top: 80)]
            + Self.header(top: 150)
            + Self.row(top: 190, day: "01 Okt.", year: "2026", type: "Kartentransaktion", description: ["BAECKEREI NORD"], outgoing: "4,50 €", balance: "995,50 €")
            + Self.row(top: 230, day: "02 Okt.", year: "2026", type: "Kartentransaktion", description: ["SUPERMARKT SUED"], outgoing: "25,00 €", balance: "970,50 €")
        let pageTwoWithoutHeader: [Text] =
            [Text(string: "Kontoauszug Fortsetzung", x: 74, top: 60)]
            + Self.row(top: 120, day: "03 Okt.", year: "2026", type: "Kartentransaktion", description: ["CAFE MUSTER"], outgoing: "(6,20)", balance: "964,30 €")
        let pageThreeAppendix: [Text] = [
            Text(string: "Wichtige Hinweise", x: 74, top: 100),
            Text(string: "Einlagensicherung bis", x: 190, top: 140),
            Text(string: "100.000,00 €", x: Self.columns.outgoing, top: 140)
        ]

        let pdf = Self.makePDF(pages: [pageOne, pageTwoWithoutHeader, pageThreeAppendix])
        let normalized = try StatementSource(ImportFile(fileName: "fortsetzung.pdf", data: pdf)).normalized
        let result = try await GenericCSVProvider(fallbackCurrency: .eur).parse(normalized)
        #expect(result.issues.isEmpty)
        #expect(result.totalRows == 3)
        #expect(result.transactions.count == 3)
        #expect(result.transactions.map(\.rawDescription) == ["BAECKEREI NORD", "SUPERMARKT SUED", "CAFE MUSTER"])
        #expect(result.transactions.map(\.amount.amount) == [
            Decimal(string: "-4.50")!, Decimal(string: "-25.00")!, Decimal(string: "-6.20")!
        ])
    }

    @Test("Folgeseite ohne Kopfzeile: Kurzdaten und Monat zuerst werden wie auf Seite 1 gelesen", arguments: [
        ("Kontoauszug Oktober 2026", ["14.10.", "15.10.", "16.10."]),
        ("Account statement", ["10/14/2026", "10/15/2026", "10/16/2026"]),
        ("Statement Dates 10/01/2026 thru 10/31/2026", ["10/14", "10/15", "10/16"])
    ])
    func continuationPageUsesSameDates(title: String, days: [String]) throws {
        func row(_ index: Int, top: CGFloat) -> [Text] {
            [Text(string: days[index], x: 42, top: top), Text(string: "Laden \(index + 1)", x: 120, top: top),
             Text(string: "-12,50", x: 380, top: top), Text(string: "1.23\(index),50", x: 480, top: top)]
        }
        let pageOne = [Text(string: title, x: 42, top: 40),
                       Text(string: "Datum", x: 42, top: 80), Text(string: "Beschreibung", x: 120, top: 80),
                       Text(string: "Betrag", x: 380, top: 80), Text(string: "Saldo", x: 480, top: 80)]
            + row(0, top: 100)
        let pageTwo = row(1, top: 60) + row(2, top: 80)
        let source = try StatementSource(ImportFile(data: Self.makePDF(pages: [pageOne, pageTwo], fontSize: 8)))
        let result = try GenericCSVProvider().parse(#require(source.table))
        #expect(source.pages.map(\.status) == [.table, .continuation])
        #expect(result.issues.isEmpty)
        #expect(result.transactions.map(\.bookedAt) == ["2026-10-14", "2026-10-15", "2026-10-16"].map { CSVDateParser.parse($0) })
        #expect(result.transactions.map(\.rawDescription) == ["Laden 1", "Laden 2", "Laden 3"])
    }

    @Test("US-Auszug: Der Endstand folgt der Datumsreihenfolge der Buchungszeilen")
    @MainActor
    func closingBalanceUsesRowDateOrder() async throws {
        let account = Account(name: "Example", type: .checking, currency: .usd, source: .csvImport)
        let (_, pipeline) = try await makePipeline(account: account, baseCurrency: .usd)
        let page = [Text(string: "Date", x: 42, top: 80), Text(string: "Description", x: 120, top: 80),
                    Text(string: "Amount", x: 380, top: 80),
                    Text(string: "03/13/2026", x: 42, top: 100), Text(string: "Example Shop", x: 120, top: 100),
                    Text(string: "-12.50", x: 380, top: 100),
                    Text(string: "03/14/2026", x: 42, top: 120), Text(string: "Example Cafe", x: 120, top: 120),
                    Text(string: "-3.00", x: 380, top: 120),
                    Text(string: "Closing balance on 04/03/2026 $1,234.56", x: 42, top: 160)]
        let prepared = try await pipeline.prepare(
            ImportFile(fileName: "us.pdf", data: Self.makePDF(pages: [page], fontSize: 8)), into: account.id
        )
        #expect(prepared.transactions.count == 2)
        let balance = try #require(prepared.reportedBalance)
        #expect(balance.amount == Money(amount: Decimal(string: "1234.56")!, currency: .usd))
        let day = Calendar.current.dateComponents([.year, .month, .day], from: balance.asOf)
        #expect(day == DateComponents(year: 2026, month: 4, day: 3))
    }
}

extension PDFStatementImportTests {
    @Test("Bei engem Tabellenkopf bleiben Buchungstag, Wertstellung, Vorzeichen und Vormerkungen erhalten",
          arguments: [1, 3])
    func compactPairedDateTable(spaces: Int) throws {
        let heading = ["Buchung", "Wertstellung", "Beschreibung", "Betrag"]
            .joined(separator: String(repeating: " ", count: spaces))
        let pages = [
            [heading, "01.05.2026 30.04.2026 Erhaltene Zinsen +5,25 EUR",
             "05.05.2026 06.05.2026 Kauf eines Finanzinstruments - 100,00 EUR",
             "1,25 Stk. Beispiel Weltfonds", "Seite 1 von 2"],
            [heading, "12.05.2026 12.05.2026 Überweisung +200,00 EUR",
             "Vorgemerkte Buchungen", "15.05.2026 16.05.2026 Kartenzahlung -7,50 EUR", "Seite 2 von 2"]
        ].map { lines in
            lines.enumerated().map { index, text in
                Text(string: text, x: 40, top: 50 + CGFloat(index * 16))
            }
        }
        let file = ImportFile(data: Self.makePDF(pages: pages, fontSize: 8))
        let source = try StatementSource(file)
        let result = try GenericCSVProvider().parse(#require(source.table))
        #expect(source.pages.map(\.rowCount) == [2, 2])
        #expect(source.pages.map(\.needsReview) == [true, true])
        #expect(result.issues.isEmpty)
        #expect(result.transactions.map(\.amount.amount) == [5.25, -100, 200, -7.50])
        #expect(result.transactions.map(\.status) == [.booked, .booked, .booked, .pending])
        #expect(result.transactions.first?.valueDate == CSVDateParser.parse("30.04.2026"))
        #expect(result.transactions.last?.valueDate == CSVDateParser.parse("16.05.2026"))
    }

    @Test("Auszug ohne unterscheidbare X-Positionen wird nur bei vollständiger, stimmiger Saldoübersicht gelesen")
    @MainActor
    func validatesFlattenedPDF() async throws {
        func pdf(ending: String) -> Data {
            var values: [Text] = []
            let lines = [
                "KONTOÜBERSICHT",
                "PRODUKT ANFANGSSALDO ZAHLUNGSEINGANG ZAHLUNGSAUSGANG ENDSALDO",
                "Cashkonto 90,00 EUR 100,00 EUR 12,25 EUR \(ending) EUR",
                "UMSATZÜBERSICHT",
                "DATUM TYP BESCHREIBUNG ZAHLUNGSEINGANG ZAHLUNGSAUSGANG SALDO",
                "02 Okt. 2026 Einzahlung Gehalt 100,00 EUR 190,00 EUR",
                "03 Okt. 2026 Kartentransaktion Bäckerei 12,25 EUR 177,75 EUR"
            ]
            for (index, line) in lines.enumerated() {
                values.append(Text(string: line, x: 40, top: 50 + CGFloat(index * 16)))
            }
            return Self.makePDF(pages: [values], fontSize: 8)
        }
        let account = Account(name: "Test", type: .checking, currency: .eur, source: .csvImport)
        let (dependencies, pipeline) = try await makePipeline(account: account)
        let prepared = try await pipeline.prepare(ImportFile(fileName: "Stimmig.pdf", data: pdf(ending: "177,75")), into: account.id)
        #expect(prepared.pages.map(\.status) == [.verifiedBalance])
        #expect(prepared.pages.first?.rowCount == 2)
        #expect(prepared.transactions.map(\.amount.amount) == [100, Decimal(string: "-12.25")!])
        #expect(prepared.reconciliation.first?.difference == 0)
        #expect(prepared.canCommit)
        let saved = try await pipeline.commit(prepared)
        #expect(saved.importedCount == 2)
        let broken = ImportFile(fileName: "Fehler.pdf", data: pdf(ending: "190,00"))
        await #expect(throws: ImportError.self) { try await pipeline.prepare(broken, into: account.id) }
        #expect(try await dependencies.transactionRepository.count() == 2)
    }

    @Test("Pfund-Spalte vor dem Betragsnamen und Vormerkung direkt am Händler")
    func embeddedPendingMarker() async throws {
        let statement: [Text] = [
            Text(string: "Date", x: 45, top: 80), Text(string: "Description", x: 150, top: 80),
            Text(string: "(GBP) Amount", x: 360, top: 80), Text(string: "(GBP) Balance", x: 450, top: 80),
            Text(string: "24/08/2026", x: 45, top: 110), Text(string: "Shop (pending)", x: 150, top: 110),
            Text(string: "-9.80", x: 360, top: 110), Text(string: "990.20", x: 450, top: 110),
            Text(string: "24/08/2026", x: 45, top: 140), Text(string: "Salary", x: 150, top: 140),
            Text(string: "1000.00", x: 360, top: 140), Text(string: "1000.00", x: 450, top: 140)
        ]
        let source = try StatementSource(ImportFile(fileName: "card.pdf", data: Self.makePDF(pages: [statement])))
        let parsed = try GenericCSVProvider(fallbackCurrency: .eur).parse(#require(source.table))
        #expect(parsed.issues.isEmpty)
        #expect(parsed.transactions.map(\.status) == [.pending, .booked])
        #expect(parsed.transactions.map(\.amount.currency.rawValue) == ["GBP", "GBP"])
        #expect(ImportedBalanceExtractor.latestBalance(in: parsed.transactions, currency: CurrencyCode("GBP"))?.amount.amount == 1000)
    }

    @Test("Eine Seite ohne Kopfzeile setzt den Status fort, bis der nächste Abschnitt beginnt")
    func continuesPendingSection() async throws {
        func row(_ day: String, _ description: String, _ amount: String, top: CGFloat) -> [Text] {
            [Text(string: day, x: 50, top: top), Text(string: description, x: 180, top: top),
             Text(string: amount, x: 380, top: top)]
        }
        let first = row("Datum", "Beschreibung", "Betrag (EUR)", top: 60)
            + row("10.10.2026", "Bahn", "-20,00", top: 85)
            + [Text(string: "Vorgemerkte Buchungen", x: 50, top: 110)]
            + row("11.10.2026", "Kiosk", "-4,90", top: 135)
        let second = row("12.10.2026", "Markt", "-10,50", top: 60)
            + [Text(string: "Gebuchte Transaktionen", x: 50, top: 85)]
            + row("13.10.2026", "Taxi", "-9,90", top: 110)
        let source = try StatementSource(ImportFile(fileName: "karte.pdf", data: Self.makePDF(pages: [first, second])))
        let parsed = try GenericCSVProvider().parse(#require(source.table))
        #expect(parsed.issues.isEmpty)
        #expect(parsed.transactions.map(\.status) == [.booked, .pending, .pending, .booked])
        #expect(parsed.transactions.compactMap(\.rawDescription) == ["Bahn", "Kiosk", "Markt", "Taxi"])
        #expect(source.pages.map(\.rowCount) == [2, 2])
    }

    @Test("Kartenabrechnung erkennt Vormerkungen unabhängig von umgestellten Spalten und Krypto-Gegenwerten")
    func separatePendingSection() async throws {
        let pages: [[Text]] = [
            [
                Text(string: "Activity", x: 50, top: 60),
                Text(string: "Date", x: 50, top: 85),
                Text(string: "Description", x: 150, top: 85),
                Text(string: "Amount (USD)", x: 340, top: 85),
                Text(string: "Reference", x: 450, top: 85),
                Text(string: "10 Oct 2026", x: 50, top: 110),
                Text(string: "Example Shop", x: 150, top: 110),
                Text(string: "-$9.80", x: 340, top: 110),
                Text(string: "TEST-001", x: 450, top: 110),
                Text(string: "Original: EUR 9.40 (1 EUR = 1.0426 USD)", x: 150, top: 122),
                Text(string: "9.80 USDC", x: 340, top: 122)
            ],
            [
                Text(string: "Pending transactions", x: 48, top: 70),
                Text(string: "Date", x: 48, top: 90),
                Text(string: "Transaction amount", x: 160, top: 90),
                Text(string: "Description", x: 300, top: 90),
                Text(string: "11 Oct 2026", x: 48, top: 115),
                Text(string: "-8.95 USD", x: 160, top: 115),
                Text(string: "Example Cafe", x: 300, top: 115)
            ]
        ]
        let source = try StatementSource(ImportFile(fileName: "card.pdf", data: Self.makePDF(pages: pages)))
        let table = try #require(source.table)
        let parsed = try GenericCSVProvider().parse(table)
        #expect(parsed.issues.isEmpty)
        #expect(parsed.transactions.map(\.status) == [.booked, .pending])
        #expect(parsed.transactions.map(\.amount.currency) == [.usd, .usd])
        #expect(parsed.transactions.first?.originalCurrency == .eur)
        #expect(parsed.transactions.first?.originalAmount == Decimal(string: "9.40"))
        #expect(parsed.transactions.last?.rawDescription == "Example Cafe")
        #expect(parsed.transactions.last?.authorizedAt != nil)
        #expect(source.pages.map(\.rowCount) == [1, 1])
    }
}

extension PDFStatementImportTests {
    @Test("Dreizeilige Daten, versetzte Textzeilen und nachträglich gebuchte Gutschriften bleiben in Saldenreihenfolge")
    func multiLineDateAndDescription() throws {
        let c = Self.columns
        func document(lastBalance: String) -> Data {
            var page = [
                Text(string: "PRODUKT ANFANGSSALDO ZAHLUNGSEINGANG ZAHLUNGSAUSGANG ENDSALDO", x: 40, top: 40),
                Text(string: "Konto 80,00 EUR 7,35 EUR 20,00 EUR 67,35 EUR", x: 40, top: 52)
            ]
            page += [
                Text(string: "DATUM", x: c.date, top: 80),
                Text(string: "TYP", x: c.type, top: 80),
                Text(string: "BESCHREIBUNG", x: c.text, top: 80),
                Text(string: "ZAHLUNGSEINGANG", x: 320, top: 80),
                Text(string: "ZAHLUNGSAUSGANG", x: c.outgoing, top: 80),
                Text(string: "SALDO", x: c.balance, top: 80)
            ]
            page += [
                Text(string: "19", x: c.date, top: 100),
                Text(string: "Kauf", x: c.type, top: 106),
                Text(string: "Fonds Beispiel", x: c.text, top: 106),
                Text(string: "Okt.", x: c.date, top: 110),
                Text(string: "zwei Anteile", x: c.text, top: 114),
                Text(string: "20,00 EUR", x: c.outgoing, top: 114),
                Text(string: "60,00 EUR", x: c.balance, top: 114),
                Text(string: "2026", x: c.date, top: 120),
                Text(string: "18 Okt.", x: c.date, top: 146),
                Text(string: "2026", x: c.date, top: 154),
                Text(string: "Kartentransaktion", x: c.type, top: 150),
                Text(string: "Nordmarkt", x: c.text, top: 142),
                Text(string: "Umtausch", x: c.text, top: 150),
                Text(string: "Filiale West", x: c.text, top: 158),
                Text(string: "7,35 EUR", x: c.incoming, top: 150),
                Text(string: lastBalance, x: c.balance, top: 150)
            ]
            return Self.makePDF(pages: [page], fontSize: 8)
        }
        let input = try StatementSource(ImportFile(data: document(lastBalance: "67,35 EUR")))
        let result = try GenericCSVProvider().parse(#require(input.table), verifiedSigns: input.inferredDirection)
        #expect(input.pages.map(\.status) == [.verifiedBalance])
        #expect(input.pages.map(\.rowCount) == [2])
        #expect(result.issues.isEmpty)
        #expect(result.transactions.map(\.bookedAt) == [CSVDateParser.parse("19.10.2026"), CSVDateParser.parse("18.10.2026")])
        #expect(result.transactions.map(\.amount.amount) == [-20, 7.35])
        #expect(result.transactions.map(\.kind) == [.purchase, .refund])
        #expect(result.transactions.map(\.rawDescription) == ["Fonds Beispiel zwei Anteile", "Nordmarkt Umtausch Filiale West"])
        #expect(throws: ImportError.self) {
            _ = try StatementSource(ImportFile(data: document(lastBalance: "67,34 EUR")))
        }
    }

    private static func activityPDF(cardOnly: Bool = false, countervalue: String = "12.37 USD",
                                    swapReturn: String = "+$43.19", original: String = "Original: EUR 9.40") -> Data {
        var items: [Text] = [
            Text(string: "Activity", x: 40, top: 42),
            Text(string: "Date", x: 48, top: 65),
            Text(string: "Description", x: 142, top: 65),
            Text(string: "Amount (USD)", x: 345, top: 65),
            Text(string: "Reference", x: 465, top: 65)
        ]
        func entry(_ top: CGFloat, _ name: String, _ amount: String, _ id: String) {
            items += [Text(string: "3 Nov 2026", x: 48, top: top),
                      Text(string: name, x: 142, top: top),
                      Text(string: amount, x: 345, top: top),
                      Text(string: id, x: 465, top: top)]
        }
        entry(85, "Example Cinema", "-$12.37", "EXAMPLE-A")
        items += [
            Text(string: "Location: Example, Card ending 0000", x: 142, top: 97),
            Text(string: countervalue, x: 345, top: 97),
            Text(string: original, x: 142, top: 108)
        ]
        entry(132, "Example Cafe", "+$2.25", "EXAMPLE-B")
        items += [
            Text(string: "Location: Example, Card ending 0000", x: 142, top: 144),
            Text(string: "2.123 liquidEUR", x: 345, top: 144)
        ]
        if !cardOnly {
            entry(172, "Swap", "-$43.29", "EXAMPLE-C")
            items += [Text(string: "43.29 USDC to 40.64 EURC", x: 142, top: 184),
                      Text(string: swapReturn, x: 345, top: 184)]
            entry(211, "Cashback", "+$0.32", "EXAMPLE-D")
            items.append(Text(string: "0.32 USDC", x: 345, top: 223))
            entry(245, "Top-up", "+$15.00", "EXAMPLE-E")
            items.append(Text(string: "15.00 USDC", x: 345, top: 257))
            entry(280, "Cashback claim", "+$0.43", "EXAMPLE-F")
            items.append(Text(string: "0.7654 TOKEN", x: 345, top: 292))
        }
        return makePDF(pages: [items], fontSize: 8)
    }

    @Test("Gegenwerte, Fremdwährung und beide ausdrücklich ausgewiesenen Tauschbeträge bleiben getrennt")
    func cardUnitsAndSwap() throws {
        let source = try StatementSource(ImportFile(data: Self.activityPDF()))
        let parsed = try GenericCSVProvider().parse(#require(source.table))
        let rows = parsed.transactions
        #expect(parsed.issues.isEmpty)
        #expect(source.pages.map(\.rowCount) == [7])
        #expect(rows.map(\.amount.amount) == [-12.37, 2.25, -43.29, 43.19, 0.32, 15, 0.43])
        #expect(rows.allSatisfy { $0.amount.currency == .usd && $0.status == .booked })
        #expect(rows.map(\.kind) == [.purchase, .refund, .transfer, .transfer, .cashback, .transfer, .transfer])
        #expect(rows.first?.originalCurrency == .eur)
        #expect(rows.first?.originalAmount == Decimal(string: "9.40"))
        #expect(rows.map(\.cryptoAsset) == [nil, "liquidEUR", "USDC", "EURC", "USDC", "USDC", "TOKEN"])
        let quantities = ["", "2.123", "43.29", "40.64", "0.32", "15", "0.7654"].map { Decimal(string: $0) }
        #expect(rows.map(\.cryptoAmount) == quantities)
        #expect(Set(rows.compactMap(\.externalID)).count == rows.count)
    }

    @Test("Widersprüchliche Gegenwerte, unvollständige Fremdbeträge und fehlende Gegenseiten werden abgewiesen")
    func rejectsBrokenActivityDetails() {
        for data in [Self.activityPDF(countervalue: "12.38 USD"), Self.activityPDF(swapReturn: "-$3.00"),
                     Self.activityPDF(swapReturn: ""), Self.activityPDF(original: "Original: EUR")] {
            #expect(throws: ImportError.self) { _ = try StatementSource(ImportFile(data: data)) }
        }
    }

    @Test("Umgestellte Kartenfelder mit separater Vormerkung und gruppiertem Originalbetrag")
    func reorderedActivityColumns() throws {
        let header = [
            Text(string: "Date", x: 42, top: 62),
            Text(string: "Amount (USD)", x: 134, top: 62),
            Text(string: "Reference", x: 228, top: 62),
            Text(string: "Description", x: 320, top: 62)
        ]
        let booked = header + [
            Text(string: "Activity", x: 42, top: 40),
            Text(string: "4 Nov 2026", x: 42, top: 80),
            Text(string: "+$1.20", x: 134, top: 80),
            Text(string: "EXAMPLE-A", x: 228, top: 80),
            Text(string: "Cashback", x: 320, top: 80),
            Text(string: "1.20 USDC", x: 134, top: 92)
        ]
        let pending = header + [
            Text(string: "Pending transactions", x: 42, top: 40),
            Text(string: "6 Nov 2026", x: 42, top: 80),
            Text(string: "-$9.67", x: 134, top: 80),
            Text(string: "EXAMPLE-B", x: 228, top: 80),
            Text(string: "City Museum", x: 320, top: 80),
            Text(string: "9.67 USD", x: 134, top: 92),
            Text(string: "Location: Example, Card ending 0000", x: 320, top: 92),
            Text(string: "Original: JPY 1 540 (1 USD = 159.26 JPY)", x: 320, top: 105)
        ]
        let input = try StatementSource(ImportFile(data: Self.makePDF(pages: [booked, pending], fontSize: 8)))
        let result = try GenericCSVProvider().parse(#require(input.table))
        #expect(result.issues.isEmpty)
        #expect(result.transactions.map(\.status) == [.booked, .pending])
        #expect(result.transactions.map(\.externalID) == ["EXAMPLE-A", "EXAMPLE-B"])
        #expect(result.transactions.first?.cryptoAsset == "USDC")
        #expect(result.transactions.last?.originalAmount == 1540)
        #expect(result.transactions.last?.originalCurrency == CurrencyCode("JPY"))
    }

    @Test("Konto- und Kartenauszug ergänzen sich in beiden Reihenfolgen genau einmal", arguments: [false, true])
    @MainActor
    func overlappingCardAndAccountStatements(cardFirst: Bool) async throws {
        let account = Account(name: "Example", type: .cryptoCard, currency: .usd, source: .csvImport)
        let (dependencies, pipeline) = try await makePipeline(account: account, baseCurrency: .usd)
        for cardOnly in [cardFirst, !cardFirst] {
            let file = ImportFile(fileName: cardOnly ? "card.pdf" : "account.pdf", data: Self.activityPDF(cardOnly: cardOnly))
            var prepared = try await pipeline.prepare(file, into: account.id)
            #expect(prepared.failedCount == 0)
            if cardOnly != cardFirst { #expect(prepared.duplicateCount == 2) }
            prepared.reviewConfirmed = true
            if prepared.hasChanges { _ = try await pipeline.commit(prepared) }
        }
        #expect(try await dependencies.transactionRepository.count() == 7)
    }

    @Test("Karten-CSV und Abrechnung mit ausgewiesenem Originalbetrag", arguments: [false, true])
    @MainActor
    func originalMoneyOverlap(pdfFirst: Bool) async throws {
        let account = Account(name: "Example", type: .cryptoCard, currency: .usd, source: .csvImport)
        let (dependencies, pipeline) = try await makePipeline(account: account, baseCurrency: .usd)
        let pdf = ImportFile(fileName: "card.pdf", data: Self.activityPDF(cardOnly: true))
        let csv = ImportFile(fileName: "purchases.csv", data: Data("""
        Date,Type,Description,Amount,Currency,Original Amount,Original Currency,Card,Status
        2026-11-03,Card purchase,Example Cinema 123,-9.40,EUR,9.40,EUR,**** 0000,booked
        """.utf8))
        let next = pdfFirst ? csv : pdf
        var first = try await pipeline.prepare(pdfFirst ? pdf : csv, into: account.id)
        #expect(first.failedCount == 0)
        #expect(first.transactions.count == (pdfFirst ? 2 : 1))
        first.reviewConfirmed = true
        _ = try await pipeline.commit(first)
        var second = try await pipeline.prepare(next, into: account.id)
        #expect(second.failedCount == 0)
        #expect(second.crossSourceDuplicates.count == 1)
        #expect(second.transactions.count == (pdfFirst ? 0 : 1))
        #expect(second.updates.isEmpty)
        let forced = try await pipeline.prepare(next, into: account.id, importCrossSourceDuplicates: true)
        #expect(forced.crossSourceHints.count == 1)
        #expect(forced.transactions.count == second.transactions.count + 1)
        #expect(forced.crossSourceDuplicates.isEmpty)
        second.reviewConfirmed = true
        if second.hasChanges { _ = try await pipeline.commit(second) }
        #expect(try await dependencies.transactionRepository.count() == 2)

        let otherCard = ImportFile(fileName: "purchases-other.csv", data: Data("""
        Date,Type,Description,Amount,Currency,Original Amount,Original Currency,Card,Status
        2026-11-03,Card purchase,Example Cinema 123,-9.40,EUR,9.40,EUR,9999,booked
        2026-11-03,Refund,Example Cafe,2.25,USD,2.25,USD,9999,booked
        """.utf8))
        let separate = try await pipeline.prepare(otherCard, into: account.id)
        #expect(separate.transactions.count == 2)
        #expect(separate.crossSourceDuplicates.isEmpty)
        #expect(separate.duplicateCount == 0)
    }
}
