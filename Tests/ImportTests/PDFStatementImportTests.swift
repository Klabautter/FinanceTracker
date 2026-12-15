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

    @Test("Umsatztabelle eines PDF-Auszugs wird über mehrere Seiten gelesen, Fußzeilen und Nachbarabschnitte nicht")
    func readsStatementTable() async throws {
        let file = ImportFile(fileName: "auszug.pdf", data: Self.statement)
        #expect(PDFStatementConverter.isPDF(file.data))

        let normalized = try ImportPipeline.withNormalizedSpreadsheet(file)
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

    @Test("Kontostand aus dem Kopf eines PDF-Auszugs wird beim Import übernommen")
    func importsHeaderBalance() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let account = Account(name: "Tagesgeld", type: .savings, currency: .eur, source: .csvImport)
        try await dependencies.accountRepository.upsert([account])
        let pipeline = ImportPipeline(
            providers: dependencies.importProviders,
            transactionRepository: dependencies.transactionRepository,
            accountRepository: dependencies.accountRepository
        )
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
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let account = Account(name: "Karte", type: .creditCard, currency: .eur, source: .csvImport)
        try await dependencies.accountRepository.upsert([account])
        let pipeline = ImportPipeline(
            providers: dependencies.importProviders,
            transactionRepository: dependencies.transactionRepository,
            importBatchRepository: dependencies.importBatchRepository,
            accountRepository: dependencies.accountRepository
        )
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

    @Test("PDF ohne Umsatztabelle wird mit verständlicher Meldung abgelehnt")
    func rejectsPDFWithoutTable() {
        let data = Self.makePDF(pages: [[Text(string: "Nur ein Brief ohne Tabelle", x: 74, top: 100)]])
        #expect(throws: ImportError.unsupportedFormat(
            reason: "Im PDF wurde keine Umsatztabelle mit Datum und Betrag gefunden."
        )) {
            try ImportPipeline.withNormalizedSpreadsheet(ImportFile(fileName: "brief.pdf", data: data))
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

        // Ohne Kontostand bleibt der bisherige Fingerprint unverändert.
        let first = result.transactions[0]
        #expect(
            TransactionFingerprinter.fingerprint(
                source: .genericCSV, accountID: accountID, bookingDate: first.bookedAt,
                amount: first.amount, merchantOrDescription: first.rawDescription
            ) == TransactionFingerprinter.fingerprint(
                source: .genericCSV, accountID: accountID, bookingDate: first.bookedAt,
                amount: first.amount, merchantOrDescription: first.rawDescription, balanceAfter: nil
            )
        )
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
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let account = Account(name: "Krypto-Karte", type: .cryptoCard, currency: .usd, source: .csvImport)
        try await dependencies.accountRepository.upsert([account])

        let pipeline = ImportPipeline(
            providers: dependencies.importProviders,
            transactionRepository: dependencies.transactionRepository,
            ruleRepository: dependencies.ruleRepository,
            importBatchRepository: dependencies.importBatchRepository,
            merchantRepository: dependencies.merchantRepository,
            categoryRepository: dependencies.categoryRepository,
            accountRepository: dependencies.accountRepository
        )

        let file = ImportFile(fileName: "card-statement.pdf", data: Self.cryptoCardStatement)
        let detected = try await pipeline.detectProvider(for: file)
        #expect(detected != nil)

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
        let normalized = try ImportPipeline.withNormalizedSpreadsheet(ImportFile(fileName: "Kontoauszug.pdf", data: pdf))
        let result = try await GenericCSVProvider(fallbackCurrency: .eur).parse(normalized)
        #expect(result.issues.isEmpty)
        #expect(result.totalRows == 3)
        #expect(result.transactions.count == 3)
        #expect(result.transactions.map(\.amount.amount) == [
            Decimal(string: "8.98")!, Decimal(string: "-4.21")!, Decimal(string: "-16.82")!
        ])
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
        let normalized = try ImportPipeline.withNormalizedSpreadsheet(ImportFile(fileName: "fortsetzung.pdf", data: pdf))
        let result = try await GenericCSVProvider(fallbackCurrency: .eur).parse(normalized)
        #expect(result.issues.isEmpty)
        #expect(result.totalRows == 3)
        #expect(result.transactions.count == 3)
        #expect(result.transactions.map(\.rawDescription) == ["BAECKEREI NORD", "SUPERMARKT SUED", "CAFE MUSTER"])
        #expect(result.transactions.map(\.amount.amount) == [
            Decimal(string: "-4.50")!, Decimal(string: "-25.00")!, Decimal(string: "-6.20")!
        ])
    }
}
