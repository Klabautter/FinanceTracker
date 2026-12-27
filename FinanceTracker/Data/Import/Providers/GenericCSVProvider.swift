import Foundation

/// Welche Spalte einer Tabelle welche Bedeutung hat. Die Namen sind die
/// Überschriften, wie sie in der Datei stehen.
struct GenericCSVMapping: Sendable, Equatable {
    var dateColumn: String
    /// Vorzeichenbehafteter Betrag. Leer, wenn die Datei stattdessen
    /// getrennte Soll-/Haben-Spalten führt.
    var amountColumn: String
    var descriptionColumn: String?
    var merchantColumn: String?
    var currencyColumn: String?
    var externalIDColumn: String?
    static let transactionIDHeaders = [
        "transaction id", "transaktions id", "transaktionsnummer", "umsatz id",
        "transferwise id", "payment id", "transaction identifier", "transaktionskennung", "id"
    ]
    static let referenceHeaders = ["reference", "referenz", "buchungsreferenz", "kundenreferenz"]
    /// Getrennte Spalten für Abgänge und Zugänge (Soll/Haben).
    var debitColumn: String?
    var creditColumn: String?
    var statusColumn: String?
    var typeColumn: String?
    /// Kontostand nach der Buchung.
    var balanceColumn: String?
    /// Soll/Haben-Kennzeichen zu einem vorzeichenlosen Betrag („S"/„H").
    var signColumn: String?
    /// Zweites Datum, falls das erste leer ist (z. B. „Completed Date" fehlt
    /// bei ausstehenden Revolut-Zahlungen, „Started Date" ist da).
    var fallbackDateColumn: String?
    var fallbackIsValueDate: Bool {
        guard let column = fallbackDateColumn else { return false }
        return ["valuta", "valutadatum", "wertstellung", "wertstellungsdatum", "value date"].contains(CSVDetection.comparisonKey(column))
    }
    /// Uhrzeit in eigener Spalte neben dem Datum.
    var timeColumn: String?
    /// Gebühr zur Buchung (wird eine eigene Gebührenbuchung).
    var feeColumn: String?
    var feeCurrencyColumn: String?
    /// Betrag in der Währung des Händlers, z. B. Euro neben einem USD-Konto.
    var originalAmountColumn: String?
    var originalCurrencyColumn: String?
    var cashbackColumn: String?
    var cashbackCurrencyColumn: String?
    /// Branchenangabe des Händlers (Kartenexporte, teils mit MCC).
    var merchantCategoryColumn: String?
    var cryptoAssetColumn: String?
    var cryptoAmountColumn: String?
    /// Manche Kontoexporte wiederholen den signierten Betrag neben Soll/Haben.
    var controlAmountColumn: String?

    private enum Match {
        /// Nur die exakte Überschrift.
        case exact
        /// Exakt, sonst als Wortanfang, sonst irgendwo enthalten.
        case loose
    }

    /// Nebenbeträge dürfen nicht als Buchungsbetrag durchgehen.
    private static let notTheAmount = [
        "original", "fremd", "foreign", "saldo", "balance", "fee", "gebuhr", "tax", "steuer", "exchange", "converted",
        "price", "preis", "kurs", "shares", "stuck", "rate", "datum", "date",
        "local", "lokal", "cashback", "crypto", "currency", "wahrung"
    ]

    static func detect(in document: CSVDocument) -> GenericCSVMapping? {
        let keys = document.headers.map(CSVDetection.comparisonKey)

        func find(_ candidates: [String], _ match: Match = .loose, excluding: [String] = []) -> String? {
            func allowed(_ key: String) -> Bool {
                !key.isEmpty && !excluding.contains { key.contains($0) }
            }
            for candidate in candidates {
                if let index = keys.firstIndex(where: { $0 == candidate }) {
                    return document.headers[index]
                }
            }
            guard match == .loose else { return nil }
            for candidate in candidates {
                if let index = keys.firstIndex(where: { allowed($0) && $0.hasPrefix(candidate + " ") }) {
                    return document.headers[index]
                }
            }
            for candidate in candidates {
                if let index = keys.firstIndex(where: { allowed($0) && $0.contains(candidate) }) {
                    return document.headers[index]
                }
            }
            return nil
        }

        // Währungsspalten von Nebenbeträgen sind nicht die Kontowährung.
        let notTheCurrency = ["original", "fremd", "foreign", "local", "lokal", "fee", "gebuhr", "cashback", "crypto", "exchange", "card currency amount"]

        guard let date = find([
            "buchungstag", "buchungsdatum", "datum", "date", "booking date", "transaction date", "buchung",
            "datetime", "timestamp", "completed date", "started date", "posted", "settled",
            "valuta", "valutadatum", "wertstellung", "value date", "fecha", "data", "boekdatum",
            "booking day", "transaction day", "posted on", "operazione", "posted at", "bokforingsdatum"
        ]) else {
            return nil
        }

        // Mehrdeutige Wörter gelten nur als ganze Überschrift („Wert" steckt
        // sonst auch in „Wertstellung"). Bei Kartenexporten mit zwei Beträgen
        // hat der Abrechnungsbetrag („Transaction currency amount") Vorrang vor
        // dem Fremdwährungs-/Kartenbetrag („Card currency amount").
        let singleAmount = find([
            "transaction currency amount", "billing currency amount", "billing amount",
            "settlement currency amount", "settlement amount", "account currency amount"
        ], .exact)
            ?? find(["betrag", "amount", "umsatz", "importe", "montant", "bedrag", "importo", "kwota", "valor", "belopp", "belob", "castka"], excluding: Self.notTheAmount)
            ?? find(["value", "wert", "summe", "total", "net", "net amount", "movement"], .exact)
        let currency = find([
            "transaction currency", "billing currency", "settlement currency", "account currency"
        ], .exact)
            ?? find(["wahrung", "waehrung", "currency", "ccy", "devise", "moneda", "divisa", "waluta", "moeda", "muntsoort", "valuta conto", "mena", "valutakod"], excluding: notTheCurrency)
                .flatMap { $0 == singleAmount ? nil : $0 }
            ?? find(["cur", "whr", "whrg"], .exact)
        // Erst das Paar auflösen. „Debit Amount“ enthält ebenfalls „Amount“.
        // Ein angehängter ISO-Code oder ein Symbol ändert die Rolle nicht.
        func side(_ aliases: Set<String>) -> String? {
            guard let index = keys.indices.first(where: { i in
                let tokens = keys[i].split(separator: " ").filter {
                    CSVMoneyParser.columnCurrency(String($0)) == nil
                }
                return aliases.contains(tokens.joined(separator: " "))
            }) else { return nil }
            return document.headers[index]
        }
        let debit = side([
            "soll", "debit", "belastung", "ausgang", "abgang", "zahlungsausgang", "ausgaben", "auszahlung",
            "soll betrag", "sollbetrag", "debit amount", "amount debit", "betrag soll", "money out", "debits",
            "paid out", "outflow", "withdrawal", "withdrawals", "charge", "debitbetrag", "montant debit",
            "debit montant", "debe", "cargo", "uscite", "addebito", "af", "afschrijvingen", "obciazenie", "debito"
        ])
        let credit = side([
            "haben", "credit", "gutschrift", "eingang", "zugang", "zahlungseingang", "einnahmen", "einzahlung",
            "haben betrag", "habenbetrag", "credit amount", "amount credit", "betrag haben", "money in", "credits",
            "paid in", "inflow", "deposit", "deposits", "creditbetrag", "montant credit", "credit montant",
            "haber", "abono", "entrate", "accredito", "bij", "bijschrijvingen", "uznanie", "credito"
        ])
        // Reine Ausgaben- oder Einnahmenexporte haben manchmal nur eine
        // der beiden Spalten. Auch dort gibt die Überschrift die Richtung vor.
        let hasSplitAmounts = (debit != nil && credit != nil)
            || ((debit != nil || credit != nil) && (singleAmount == nil || singleAmount == debit || singleAmount == credit))
        let amount = hasSplitAmounts ? nil : singleAmount
        // „Buchungsbetrag“ kann auch den Suchbegriff „Buchung“ enthalten.
        // Ein Feld allein darf niemals Datum und Geldbetrag zugleich liefern.
        guard amount != nil || hasSplitAmounts, date != amount, date != debit, date != credit else { return nil }

        return GenericCSVMapping(
            dateColumn: date,
            amountColumn: amount ?? "",
            descriptionColumn: find([
                "verwendungszweck", "buchungstext", "buchungsinformation", "umsatztext", "beschreibung",
                "description", "memo", "purpose", "details", "payment reference", "zahlungsreferenz",
                "vorgang", "text", "notiz", "note", "comment", "remark", "title", "titel", "narration",
                "erlauterung", "erlaeuterung", "narrative", "transaction details", "libelle", "motif", "concepto", "descripcion", "causale", "descrizione", "omschrijving",
                "mededelingen", "opis", "tytul", "descricao", "historico", "detalhes", "popis", "payment details"
            ]),
            merchantColumn: find(
                [
                    "empfanger", "empfaenger", "begunstigter", "beguenstigter", "zahlungsempfanger",
                    "auftraggeber", "name zahlungsbeteiligter", "counterparty name", "counterparty",
                    "merchant", "handler", "haendler", "handelspartner", "geschaftspartner",
                    "geschaeftspartner", "payee", "recipient", "partner name", "partnername",
                    "vendor", "shop", "store", "gegenkonto", "gegenseite", "name", "beneficiaire",
                    "beneficiario", "tegenpartij", "contrahent", "kontrahent", "payor", "payer"
                ],
                excluding: ["account", "konto", "bank", "user", "holder", "inhaber", "iban", "bic"]
            ),
            currencyColumn: currency,
            // Nur eindeutige Überschriften: Eine falsch erkannte ID-Spalte
            // (z. B. Gläubiger-ID) ließe verschiedene Buchungen als Duplikate
            // zusammenfallen.
            externalIDColumn: find(transactionIDHeaders + referenceHeaders, .exact),
            debitColumn: hasSplitAmounts ? debit : nil,
            creditColumn: hasSplitAmounts ? credit : nil,
            statusColumn: find(["status", "state", "buchungsstatus", "transaction status", "payment status", "settlement status", "statut", "estado", "stato", "statut operation"], .exact),
            typeColumn: find(
                ["type", "typ", "transaction type", "transaktionstyp", "umsatzart", "buchungsart", "art",
                 "merchant type", "payment type", "zahlungsart", "transaction details type"],
                .exact
            ),
            balanceColumn: find(["saldo", "kontostand", "balance", "saldo nach buchung", "solde", "running balance"],
                                excluding: ["opening", "anfang", "vorher", "before"]),
            signColumn: find(
                ["s h", "soll haben", "soll oder haben", "sh", "debit credit", "credit debit", "dr cr", "cr dr",
                 "credit debit indicator", "debit credit indicator", "cd indicator", "af bij", "bij af",
                 "direction", "sens", "debe haber", "debit ou credit", "in out", "out in", "d c", "c d"],
                .exact
            ),
            fallbackDateColumn: find(
                ["started date", "valuta", "valutadatum", "wertstellung", "wertstellungsdatum",
                 "value date", "transaction date", "buchungsdatum", "buchungstag", "datum", "date",
                 "post date", "posting date"], .exact
            ).flatMap { $0 == date ? nil : $0 },
            timeColumn: find(["time", "uhrzeit", "zeit", "buchungszeit", "transaction time"], .exact),
            feeColumn: find(["fee", "fees", "gebuhr", "gebuhren", "entgelt", "fee amount", "gebuhrenbetrag"], .exact),
            feeCurrencyColumn: find(["fee currency", "gebuhr wahrung", "gebuhrenwahrung"], .exact),
            originalAmountColumn: find([
                "original amount", "originalbetrag", "betrag original", "amount local", "local amount",
                "foreign amount", "amount foreign currency", "foreign currency amount", "fremdwahrungsbetrag", "betrag in fremdwahrung", "fiat amount local",
                "card currency amount"
            ], .exact).flatMap { $0 == amount ? nil : $0 },
            originalCurrencyColumn: find([
                "original currency", "originalwahrung", "amount local currency", "local currency",
                "foreign currency", "type foreign currency", "fremdwahrung", "card currency"
            ], .exact).flatMap { $0 == currency ? nil : $0 },
            cashbackColumn: find(["cashback earned", "cashback", "cashback amount", "cashback betrag"], .exact),
            cashbackCurrencyColumn: find(["cashback currency", "cashback wahrung"], .exact),
            merchantCategoryColumn: find(["category", "merchant category", "mcc", "branche", "kategorie"], .exact),
            cryptoAssetColumn: find(["crypto asset"], .exact),
            cryptoAmountColumn: find(["crypto amount"], .exact),
            controlAmountColumn: hasSplitAmounts ? find(["amount", "betrag", "betrag eur", "amount eur", "umsatz"], .exact) : nil
        )
    }

    /// Passt die Zuordnung zu den Daten darunter? Mindestens eine der ersten
    /// Zeilen muss ein lesbares Datum und einen lesbaren Betrag haben:
    /// sonst war es eine Kopfzeile wie „Datei erstellt am …".
    func matchesData(in document: CSVDocument) -> Bool {
        let sample = document.records.prefix(8).filter { $0.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty } }
        guard !sample.isEmpty else { return true }
        let monthFirst = CSVDateParser.prefersMonthFirst(in: sample.compactMap { document.value(dateColumn, in: $0) })
        return sample.contains { record in
            let dateOK = [dateColumn, fallbackDateColumn].compactMap { $0 }.contains {
                CSVDateParser.parse(document.value($0, in: record), monthFirst: monthFirst) != nil
            }
            let amountColumns = amountColumn.isEmpty ? [debitColumn, creditColumn].compactMap { $0 } : [amountColumn]
            let amountOK = amountColumns.contains { CSVMoneyParser.parse(document.value($0, in: record)) != nil }
            return dateOK && amountOK
        }
    }

    /// Stufe 2 (inhaltsbasierter Auto-Mapper): Erkennt Datum, Betrag, Währung,
    /// Referenz und Beschreibung direkt aus den Datenzeilen, wenn eine Bank
    /// unübliche oder fremdsprachige Überschriften nutzt. Bricht bei
    /// Mehrdeutigkeit (z. B. zwei unbenannte Betragsspalten) strikt ab (#17).
    static func inferFromContent(in document: CSVDocument) -> GenericCSVMapping? {
        let headers = document.headers
        guard headers.count >= 2 else { return nil }
        let sample = Array(
            document.records.lazy
                .filter { $0.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
                .prefix(25)
        )
        guard !sample.isEmpty else { return nil }

        let keys = headers.map(CSVDetection.comparisonKey)

        func columnValues(_ columnIndex: Int) -> [String] {
            sample.compactMap { row -> String? in
                guard columnIndex < row.count else { return nil }
                let trimmed = row[columnIndex].trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
        }

        // 1. Datumsspalte: ≥ 80 % der nicht-leeren Zellen sind gültige Daten.
        var dateIndices: [Int] = []
        for idx in headers.indices {
            let values = columnValues(idx)
            guard !values.isEmpty else { continue }
            let monthFirst = CSVDateParser.prefersMonthFirst(in: values)
            let parsedCount = values.filter { CSVDateParser.parse($0, monthFirst: monthFirst) != nil }.count
            if Double(parsedCount) / Double(values.count) >= 0.8 {
                dateIndices.append(idx)
            }
        }
        guard dateIndices.count == 1, let dateIndex = dateIndices.first else { return nil }
        let dateIndexSet = Set(dateIndices)

        // 2. Währungsspalte: ≥ 80 % bekannte 3-stellige ISO-Codes.
        var currencyIndex: Int?
        for idx in headers.indices where !dateIndexSet.contains(idx) {
            let values = columnValues(idx)
            guard !values.isEmpty else { continue }
            let currencyCount = values.filter { value in
                value.count == 3 && value.allSatisfy(\.isLetter) && CSVMoneyParser.statedCurrency(in: value.uppercased()) != nil
            }.count
            if Double(currencyCount) / Double(values.count) >= 0.8 {
                currencyIndex = idx
                break
            }
        }

        // 3. Betragsspalte: ≥ 80 % gültige Geldbeträge mit Dezimal-, Währungs-
        //    oder Vorzeichen-Hinweis (schließt reine Laufnummern/PLZ aus).
        struct AmountCandidate {
            let index: Int
            let hasSignedValues: Bool
        }
        var amountCandidates: [AmountCandidate] = []
        for idx in headers.indices where !dateIndexSet.contains(idx) && idx != currencyIndex {
            guard !Self.notTheAmount.contains(where: { keys[idx].contains($0) }) else { continue }
            let values = columnValues(idx)
            guard !values.isEmpty else { continue }
            let separator = CSVMoneyParser.decimalSeparator(in: values)
            let parsed = values.compactMap { CSVMoneyParser.parse($0, decimalSeparator: separator) }
            guard Double(parsed.count) / Double(values.count) >= 0.8 else { continue }

            let hasSigned = parsed.contains { $0 < 0 }
            let hasMonetaryShape = values.contains { value in
                value.contains(".") || value.contains(",")
                    || value.contains("-") || value.contains("+") || value.contains("\u{2212}")
                    || CSVMoneyParser.statedCurrency(in: value) != nil
            }
            guard hasMonetaryShape else { continue }
            amountCandidates.append(AmountCandidate(index: idx, hasSignedValues: hasSigned))
        }

        // Sicherheitsgrenze: Genau eine eindeutige Betragsspalte – oder exakt
        // eine vorzeichenbehaftete Spalte neben einer rein positiven Saldo-Spalte.
        let amountIndex: Int
        if amountCandidates.count == 1 {
            amountIndex = amountCandidates[0].index
        } else {
            let signedOnly = amountCandidates.filter(\.hasSignedValues)
            guard signedOnly.count == 1 else { return nil }
            amountIndex = signedOnly[0].index
        }

        let usedIndices = dateIndexSet.union([amountIndex] + (currencyIndex.map { [$0] } ?? []))

        // 4. Optionale Referenz-/ID-Spalte (eindeutige, leerzeichenfreie IDs).
        var externalIDIndex: Int?
        if sample.count >= 2 {
            for idx in headers.indices where !usedIndices.contains(idx) {
                let values = columnValues(idx)
                guard values.count >= 2, Set(values).count == values.count else { continue }
                let idLikeCount = values.filter { value in
                    value.count >= 8
                        && !value.contains(where: \.isWhitespace)
                        && value.contains(where: \.isNumber)
                        && (value.contains(where: \.isLetter) || value.contains("-"))
                }.count
                if Double(idLikeCount) / Double(values.count) >= 0.8 {
                    externalIDIndex = idx
                    break
                }
            }
        }

        let textExcluded = usedIndices.union(externalIDIndex.map { [$0] } ?? [])

        // 5. Beschreibungsspalte: Textspalte mit der höchsten mittleren Wort-/Zeichenlänge.
        var bestDescription: (index: Int, score: Double)?
        for idx in headers.indices where !textExcluded.contains(idx) {
            let values = columnValues(idx)
            guard !values.isEmpty else { continue }
            let letterBearing = values.filter { $0.contains(where: \.isLetter) }
            guard Double(letterBearing.count) / Double(values.count) >= 0.6 else { continue }
            let avgLength = Double(letterBearing.map(\.count).reduce(0, +)) / Double(letterBearing.count)
            guard avgLength >= 2 else { continue }
            if bestDescription == nil || avgLength > bestDescription!.score {
                bestDescription = (idx, avgLength)
            }
        }

        // Ungewöhnliche Hauptspalten können neben bekannten Pflichtfeldern
        // stehen. Einen vorhandenen Status oder ein Soll/Haben nie verlieren.
        var labeled = headers
        labeled[dateIndex] = "Date"
        labeled[amountIndex] = "Amount"
        guard var enriched = detect(in: CSVDocument(headers: labeled, records: [])) else { return nil }
        enriched.dateColumn = headers[dateIndex]
        enriched.amountColumn = headers[amountIndex]
        enriched.debitColumn = nil
        enriched.creditColumn = nil
        enriched.currencyColumn = enriched.currencyColumn ?? currencyIndex.map { headers[$0] }
        enriched.externalIDColumn = enriched.externalIDColumn ?? externalIDIndex.map { headers[$0] }
        if enriched.descriptionColumn == nil, let index = bestDescription?.index,
           ![enriched.statusColumn, enriched.signColumn, enriched.typeColumn, enriched.merchantColumn].contains(headers[index]) {
            enriched.descriptionColumn = headers[index]
        }
        return enriched
    }
}

/// Liest beliebige Kontoexporte als Tabelle: Spalten werden an ihren
/// Überschriften erkannt, nicht an der Bank.
struct GenericCSVProvider: ImportProvider {
    static let providerIdentifier = "generic_csv"

    private(set) var forcedMapping: GenericCSVMapping?
    /// Vom Nutzer festgelegte Bedeutung unbekannter Buchungsarten
    /// (Schlüssel: `TransactionTypeVocabulary.normalizedKey`). Hat Vorrang
    /// vor dem Wörterbuch (#22).
    private var typeMeanings: [String: TransactionTypeMeaning]
    /// Vom Nutzer bestätigter Dezimaltrenner, wenn die Datei ihn nicht verrät.
    private var decimalSeparatorChoice: Character?
    private var monthFirstChoice: Bool?
    /// Vom Nutzer bestätigte Sicht der Beträge, wenn die Datei sie nicht verrät.
    private var amountConventionChoice: AmountConvention?

    let identifier: String = GenericCSVProvider.providerIdentifier
    var displayName: String { String(localized: "Tabelle mit Transaktionen") }
    let transactionSource: TransactionSource = .genericCSV
    private(set) var fallbackCurrency: CurrencyCode

    init(
        fallbackCurrency: CurrencyCode = .eur,
        forcedMapping: GenericCSVMapping? = nil,
        typeMeanings: [String: TransactionTypeMeaning] = [:],
        decimalSeparatorChoice: Character? = nil
    ) {
        self.fallbackCurrency = fallbackCurrency
        self.forcedMapping = forcedMapping
        self.typeMeanings = typeMeanings
        self.decimalSeparatorChoice = decimalSeparatorChoice
    }

    func with(fallbackCurrency: CurrencyCode) -> Self {
        var copy = self
        copy.fallbackCurrency = fallbackCurrency
        return copy
    }

    func with(typeMeanings: [String: TransactionTypeMeaning]) -> Self {
        var copy = self
        copy.typeMeanings = typeMeanings
        return copy
    }

    func with(decimalSeparatorChoice: Character?) -> Self {
        var copy = self
        copy.decimalSeparatorChoice = decimalSeparatorChoice
        return copy
    }

    func with(monthFirst: Bool?) -> Self {
        var copy = self
        copy.monthFirstChoice = monthFirst
        return copy
    }

    func with(amountConvention: AmountConvention?) -> Self {
        var copy = self
        copy.amountConventionChoice = amountConvention
        return copy
    }

    func canHandle(_ file: ImportFile) async throws -> Bool {
        try forcedMapping != nil || StatementSource(file).table?.mapping != nil
    }

    /// Ob die ersten Zeilen für sich genommen eine Kopfzeile mit Datum und
    /// Betrag ergeben.
    static func looksLikeTable(_ data: Data) -> Bool {
        let rows = CSVReader.text(from: data)
            .split(whereSeparator: \.isNewline)
            .prefix(40)
            .compactMap { try? CSVReader.parseRows(String($0)).first }
        return StatementTable.locate(in: rows)?.mapping != nil
    }

    static func unterminatedQuoteError(record: Int) -> ImportError {
        .unsupportedFormat(reason: String(localized: "Ab Datenzeile \(record) beginnt ein Anführungszeichen, das bis zum Dateiende nicht geschlossen wird. Die Datei ist unvollständig oder beschädigt."))
    }

    func parse(_ file: ImportFile) async throws -> ProviderParseResult {
        do {
            let rows = try CSVReader.parseRows(file.data)
            if let table = StatementTable.locate(in: rows) { return try parse(table) }
            if forcedMapping != nil, let names = rows.first {
                let document = CSVDocument(headers: names, records: Array(rows.dropFirst()))
                return try parse(StatementTable(document: document, mapping: nil, headerless: false))
            }
            throw ImportError.missingColumns(missing: ["Datum-Spalte", "Betrag-Spalte"])
        } catch CSVReadError.unterminatedQuote(let record) {
            throw Self.unterminatedQuoteError(record: record)
        }
    }

    func parse(_ table: StatementTable, verifiedSigns: Bool = false) throws -> ProviderParseResult {
        guard !table.mixedAccounts else { throw ImportAccountMatcher.multipleAccountsError }
        let document = table.document
        guard let mapping = forcedMapping ?? table.mapping else {
            throw ImportError.missingColumns(missing: ["Datum-Spalte", "Betrag-Spalte"])
        }
        var transactions: [ImportedTransaction] = []
        var issues: [ImportRowIssue] = []

        // Zahl- und Datumsformat gelten für die ganze Datei: „2.000" ist in
        // einer Datei mit „-12,30" zweitausend, „10/15/2026" heißt Oktober.
        let amountSamples = [mapping.amountColumn, mapping.debitColumn, mapping.creditColumn, mapping.balanceColumn]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .flatMap { column in document.records.compactMap { document.value(column, in: $0) } }
        let detectedSeparator = CSVMoneyParser.decimalSeparator(in: amountSamples)
        // Verrät die Datei den Trenner nicht und gibt es Beträge wie „1.000",
        // gilt die Wahl des Nutzers, sonst vorläufig die Systemsprache; die
        // Vorschau fragt dann nach, statt still zu raten (#17).
        let isAmbiguous = detectedSeparator == nil && amountSamples.contains(where: CSVMoneyParser.isAmbiguous)
        let assumedSeparator: Character? = isAmbiguous && decimalSeparatorChoice == nil
            ? (Locale.current.decimalSeparator?.first ?? ",")
            : nil
        let decimalSeparator = detectedSeparator ?? (isAmbiguous ? (decimalSeparatorChoice ?? assumedSeparator) : nil)
        let order = CSVDateParser.order(in: document.records.compactMap { row in
            clean(document.value(mapping.dateColumn, in: row))
                ?? mapping.fallbackDateColumn.flatMap { document.value($0, in: row) }
        })
        guard !order.conflict else {
            throw ImportError.unsupportedFormat(reason: String(localized: "Die Datei mischt Tag/Monat und Monat/Tag. Bitte prüfe die Datumsangaben."))
        }
        let fileOrder = order.isMonthFirst ?? (order.ambiguousExample == nil ? nil : monthFirstChoice)
        let monthFirst = fileOrder ?? false
        let headerCodes = CSVMoneyParser.currencyCodes(in: mapping.amountColumn, context: fallbackCurrency)
        let headerCurrency = headerCodes.first.map(CurrencyCode.init)
        guard headerCodes.count <= 1 else {
            throw ImportError.unsupportedFormat(reason: String(localized: "Die Betragsspalte enthält mehrere Währungen."))
        }
        let repeatedReferences = Self.repeatedReferences(in: document, mapping: mapping)
        let valueDateColumn = mapping.fallbackIsValueDate ? mapping.fallbackDateColumn : nil
        let hasStartDate = mapping.fallbackDateColumn.map(CSVDetection.comparisonKey) == "started date"
        let hasStableIDs = mapping.externalIDColumn.map { column in
            let key = CSVDetection.comparisonKey(column)
            return GenericCSVMapping.transactionIDHeaders.contains(key)
                || (forcedMapping != nil && !GenericCSVMapping.referenceHeaders.contains(key))
        } ?? false
        var versions = StatementRowVersions()
        let merchantAccountLike = mapping.merchantColumn.map { CSVDetection.comparisonKey($0) == "counterparty" } == true
            && document.headers.contains(where: { CSVDetection.comparisonKey($0) == "name" })
        let merchantColumn = merchantAccountLike ? document.headers.first { CSVDetection.comparisonKey($0) == "name" } : mapping.merchantColumn
        let detailsTypeColumn = document.headers.first { CSVDetection.comparisonKey($0) == "transaction details type" }
        let direction = amountDirection(
            in: document, mapping: mapping, detailsTypeColumn: detailsTypeColumn, merchantColumn: merchantColumn,
            decimalSeparator: decimalSeparator, verifiedSigns: verifiedSigns
        )
        let convention = direction.isUncertain ? amountConventionChoice ?? direction.convention : direction.convention
        let needsDirectionChoice = direction.isUncertain && amountConventionChoice == nil
        let cardColumn = table.cardSuffixColumn
        var unknownTypes: [String: (label: String, count: Int)] = [:]
        // Zeile und Position der zuletzt gelesenen Buchung, an die eine
        // Detailzeile direkt darunter anschließen darf.
        var lastBooking: (rowIndex: Int, transactionIndex: Int)?

        for (index, record) in document.records.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            let rowIndex = index + 1
            func value(_ column: String?) -> String? {
                column.flatMap { $0.isEmpty ? nil : document.value($0, in: record) }
            }

            if record.count > document.headers.count,
               record.dropFirst(document.headers.count).contains(where: { clean($0) != nil }) {
                issues.append(ImportRowIssue(rowIndex: rowIndex, reason: String(localized: "Zusätzliche Felder außerhalb der Spalten. Bitte prüfe die Trennzeichen.")))
                continue
            }
            // Detailzeile ohne Datum und Betrag direkt unter einer Buchung
            // (PDF-Auszüge setzen „Location: …" oder die Kartennummer in
            // eine eigene Zeile): Sie gehört zur Buchung darüber und ist
            // keine Fehlzeile (#18 zählt nur echte Ausfälle).
            if clean(value(mapping.dateColumn)) == nil,
               let previous = lastBooking, previous.rowIndex == rowIndex - 1,
               let detail = Self.detailText(in: record, document: document, mapping: mapping) {
                var booking = transactions[previous.transactionIndex]
                booking.rawDescription = [booking.rawDescription, detail].compactMap { $0 }.joined(separator: " ")
                transactions[previous.transactionIndex] = booking
                lastBooking = (rowIndex, previous.transactionIndex)
                continue
            }

            let money: Money
            switch amount(in: record, document: document, mapping: mapping, headerCurrency: headerCurrency,
                          decimalSeparator: decimalSeparator, convention: convention) {
            case .success(let parsed): money = parsed
            case .failure(let issue):
                issues.append(ImportRowIssue(rowIndex: rowIndex, reason: issue.reason))
                continue
            }

            let primary = clean(value(mapping.dateColumn)) ?? clean(value(mapping.fallbackDateColumn))
            let dateText = [primary, clean(value(mapping.timeColumn))]
                .compactMap { $0 }
                .joined(separator: " ")
            guard let bookedDate = CSVDateParser.parse(dateText.isEmpty ? nil : dateText, monthFirst: monthFirst)
                    ?? CSVDateParser.parse(primary, monthFirst: monthFirst) else {
                issues.append(ImportRowIssue(rowIndex: rowIndex, reason: String(localized: "Datum konnte nicht erkannt werden")))
                continue
            }

            let secondary = clean(value(mapping.fallbackDateColumn))
            let separateDate = (valueDateColumn != nil || hasStartDate) ? secondary : nil
            let otherDate = separateDate.flatMap { CSVDateParser.parse($0, monthFirst: monthFirst) }
            if separateDate != nil && otherDate == nil {
                issues.append(ImportRowIssue(rowIndex: rowIndex, reason: String(localized: "Wertstellung oder Beginn der Zahlung ist kein gültiges Datum.")))
                continue
            }
            let pendingSection = table.pendingRows.contains(index)
                || Self.hasPendingMarker(clean(value(mapping.descriptionColumn)))
                || Self.hasPendingMarker(clean(value(merchantColumn)))
            let statusRaw = clean(value(mapping.statusColumn)) ?? (pendingSection && mapping.statusColumn == nil ? "pending" : nil)
            guard mapping.statusColumn == nil || statusRaw != nil else {
                issues.append(ImportRowIssue(rowIndex: rowIndex, reason: String(localized: "In der Statusspalte fehlt der Buchungsstatus.")))
                continue
            }
            guard let status = Self.status(from: statusRaw) else {
                issues.append(ImportRowIssue(rowIndex: rowIndex, reason: String(localized: "Status „\(statusRaw ?? "")“ ist unbekannt")))
                continue
            }
            if pendingSection && status != .pending {
                issues.append(ImportRowIssue(rowIndex: rowIndex, reason: String(localized: "Der Buchungsstatus widerspricht dem Abschnitt für Vormerkungen.")))
                continue
            }

            let rawMerchant = clean(value(merchantColumn))
            let rawDescription = clean(value(mapping.descriptionColumn))
            let rawType = clean(value(mapping.typeColumn))
            let detailsType = clean(value(detailsTypeColumn))

            // Art der Buchung: Nutzerentscheidung vor Wörterbuch; Unbekanntes
            // bleibt beim Vorzeichen und wird der Vorschau gemeldet.
            var meaning: TransactionTypeMeaning?
            if let typeKey = TransactionTypeVocabulary.normalizedKey(rawType) {
                meaning = typeMeanings[typeKey] ?? TransactionTypeVocabulary.meaning(of: detailsType)
                    ?? Self.verifiedCredit(typeKey, description: rawDescription, amount: money, verifiedSigns: verifiedSigns)
                    ?? Self.cardSettlement(typeKey, amount: money, convention: convention)
                    ?? TransactionTypeVocabulary.meaning(of: rawType)
                if meaning == nil, !Self.isSecuritiesTrade(rawType) && !["DEBIT", "CREDIT"].contains(typeKey) {
                    // Wertpapierhandel ist erkannt (Kategorie Geldanlage),
                    // die Richtung gibt das Vorzeichen: keine Rückfrage.
                    let known = unknownTypes[typeKey]
                    unknownTypes[typeKey] = (known?.label ?? rawType ?? typeKey, (known?.count ?? 0) + 1)
                }
            } else if mapping.typeColumn == nil {
                // Ohne Spalte für die Art: Ist die Beschreibung als Ganzes
                // eine bekannte Art („Swap", „Top-up"), gilt sie.
                meaning = TransactionTypeVocabulary.exactMeaning(of: rawDescription ?? rawMerchant)
            }
            let (kind, signedMoney) = meaning?.applied(to: money, fileHasSigns: convention != .unsigned) ?? (.unknown, money)

            // Auch Nebenbeträge sind Finanzdaten. Defekte Zusätze werden
            // einmal pro betroffener Zeile gemeldet.
            let originalRaw = clean(value(mapping.originalAmountColumn))
            let cashbackRaw = clean(value(mapping.cashbackColumn))
            let cryptoRaw = clean(value(mapping.cryptoAmountColumn))
            let balanceRaw = clean(value(mapping.balanceColumn))
            let originalCode = clean(value(mapping.originalCurrencyColumn))
            let cashbackCode = clean(value(mapping.cashbackCurrencyColumn))
            let columnOriginalCurrency = originalCode.flatMap(CSVMoneyParser.columnCurrency)
                ?? originalRaw.flatMap(CSVMoneyParser.statedCurrency)
            let cashbackCurrency = cashbackCode.flatMap(CSVMoneyParser.columnCurrency)
                ?? cashbackRaw.flatMap(CSVMoneyParser.statedCurrency)
            let columnOriginalAmount = CSVMoneyParser.parse(originalRaw, decimalSeparator: decimalSeparator).map { abs($0) }
            let cashback = CSVMoneyParser.parse(cashbackRaw, decimalSeparator: decimalSeparator)
            let crypto = CSVMoneyParser.parse(cryptoRaw, decimalSeparator: decimalSeparator)
            let balance = CSVMoneyParser.parse(balanceRaw, decimalSeparator: decimalSeparator)
                .map { direction.balanceIsDebt && convention == .card ? -$0 : $0 }
            let invalidExtra = (originalRaw != nil && columnOriginalAmount == nil)
                || (cashbackRaw != nil && cashback == nil) || (cryptoRaw != nil && crypto == nil)
                || (balanceRaw != nil && balance == nil)
                || CSVMoneyParser.resolveCurrency(originalRaw, currencyRaw: originalCode, headerCurrency: nil, fallback: money.currency) == nil
                || CSVMoneyParser.resolveCurrency(cashbackRaw, currencyRaw: cashbackCode, headerCurrency: nil, fallback: money.currency) == nil
                || CSVMoneyParser.resolveCurrency(balanceRaw, currencyRaw: nil, headerCurrency: money.currency, fallback: money.currency) == nil
            if invalidExtra {
                issues.append(ImportRowIssue(rowIndex: rowIndex, reason: String(localized: "Originalbetrag, Cashback, Kryptomenge, Saldo oder Zusatzwährung ist ungültig. Bitte prüfe diese Zeile.")))
                continue
            }
            let embeddedOriginal = (columnOriginalAmount == nil && columnOriginalCurrency == nil)
                ? Self.embeddedOriginalMoney(in: rawDescription, decimalSeparator: decimalSeparator)
                : nil
            let originalCurrency = columnOriginalCurrency ?? embeddedOriginal?.currency
            let originalAmount = columnOriginalAmount ?? embeddedOriginal?.amount
            let merchantCategoryID = MerchantCategoryMapper.categoryID(for: clean(value(mapping.merchantCategoryColumn)))
            let externalID = Self.validReference(clean(value(mapping.externalIDColumn)))
                .flatMap { repeatedReferences.contains($0) ? nil : $0 }

            let startIndex = transactions.count
            defer {
                if hasStableIDs, let externalID, transactions.count > startIndex {
                    versions.record(id: externalID, currency: signedMoney.currency, number: rowIndex,
                                    range: startIndex..<transactions.count)
                }
            }
            lastBooking = (rowIndex, startIndex)
            transactions.append(
                ImportedTransaction(
                    externalID: externalID,
                    status: status,
                    kind: kind,
                    amount: signedMoney,
                    bookedAt: status == .pending ? nil : bookedDate,
                    authorizedAt: status == .pending ? bookedDate : (hasStartDate ? otherDate : nil),
                    valueDate: valueDateColumn == nil ? nil : otherDate,
                    rawDescription: rawDescription,
                    rawMerchantName: rawMerchant,
                    merchantDisplayName: rawMerchant ?? rawDescription,
                    cryptoAsset: clean(value(mapping.cryptoAssetColumn)),
                    cryptoAmount: crypto,
                    cashbackAmount: cashback
                        .flatMap { $0 == 0 ? nil : abs($0) },
                    cashbackCurrency: cashbackCurrency,
                    originalAmount: originalAmount,
                    originalCurrency: originalCurrency,
                    suggestedCategoryID: Self.isSecuritiesTrade(rawType) ? Category.investments.id : merchantCategoryID,
                    balanceAfter: balance
                )
            )

            // Pro Buchung auslesen. Ein Export kann mehrere Karten enthalten.
            if kind == .purchase || kind == .refund, let card = clean(value(cardColumn)),
               let suffix = card.wholeMatch(of: #/[•*xX ·-]*([0-9]{4})/#) {
                transactions[startIndex].cardEnding = String(suffix.1)
            }

            // Gebühr in eigener Spalte: eigene Gebührenbuchung, damit sie in
            // Ausgaben und Saldo auftaucht. Unlesbar heißt Zeilenhinweis (#17).
            if let feeRaw = clean(value(mapping.feeColumn)) {
                guard let fee = CSVMoneyParser.parse(feeRaw, decimalSeparator: decimalSeparator),
                      let feeCurrency = CSVMoneyParser.resolveCurrency(feeRaw, currencyRaw: value(mapping.feeCurrencyColumn),
                                                                      headerCurrency: nil, fallback: money.currency) else {
                    issues.append(ImportRowIssue(rowIndex: rowIndex, reason: String(localized: "Gebühr konnte nicht erkannt werden")))
                    transactions.removeLast()
                    lastBooking = nil
                    continue
                }
                if fee != 0 {
                    let label = [String(localized: "Gebühr"), rawMerchant ?? rawDescription].compactMap { $0 }.joined(separator: ": ")
                    transactions.append(
                        ImportedTransaction(
                            externalID: externalID.map { $0 + "-fee" },
                            status: status,
                            kind: .fee,
                            amount: Money(amount: -abs(fee), currency: feeCurrency),
                            bookedAt: status == .pending ? nil : bookedDate,
                            authorizedAt: status == .pending ? bookedDate : (hasStartDate ? otherDate : nil),
                            valueDate: valueDateColumn == nil ? nil : otherDate,
                            rawDescription: label,
                            rawMerchantName: label,
                            merchantDisplayName: label
                        )
                    )
                    transactions[transactions.count - 1].isSeparateFee = feeCurrency == money.currency
                }
            }
        }
        let resolved = try versions.resolve(in: &transactions, issues: &issues)
        if mapping.feeColumn != nil, mapping.balanceColumn != nil {
            StatementReconciliation.resolveFees(in: &transactions)
        }
        return ProviderParseResult(
            totalRows: document.recordCount,
            transactions: transactions,
            issues: issues,
            unknownTypes: unknownTypes
                .map { UnknownTransactionType(key: $0.key, label: $0.value.label, count: $0.value.count) }
                .sorted { $0.count > $1.count },
            assumedDecimalSeparator: assumedSeparator,
            ambiguousAmountExample: assumedSeparator == nil
                ? nil
                : amountSamples.first(where: CSVMoneyParser.isAmbiguous)?.trimmingCharacters(in: .whitespaces),
            ambiguousDateExample: monthFirstChoice == nil ? order.ambiguousExample : nil,
            ambiguousDirectionExample: needsDirectionChoice ? Self.directionExample(in: transactions) : nil,
            monthFirst: fileOrder,
            usedSavedFormat: (monthFirstChoice != nil && order.ambiguousExample != nil)
                || (decimalSeparatorChoice != nil && isAmbiguous)
                || (amountConventionChoice != nil && direction.isUncertain),
            hasStableTransactionIDs: hasStableIDs,
            resolvedPendingCount: resolved.pending,
            repeatedRowCount: resolved.duplicates
        )
    }

    /// Manche Kontoauszüge setzen den Status direkt hinter den Händlernamen.
    /// Ein Wort im Verwendungszweck allein ändert den Status nicht.
    private static func hasPendingMarker(_ text: String?) -> Bool {
        guard let text, text.last == ")" || text.last == "]" else { return false }
        let tail = text.suffix(20).lowercased()
        return ["(pending)", "[pending]", "(vorgemerkt)", "[vorgemerkt]"].contains { tail.hasSuffix($0) }
    }

    private static func validReference(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let key = raw.uppercased().filter { $0.isLetter || $0.isNumber }
        guard !key.isEmpty, !key.allSatisfy({ $0 == "0" }),
              !["NOTPROVIDED", "NOTAVAILABLE", "NOTSPECIFIED", "NONE", "NULL", "NA", "KEINE", "OHNE"].contains(key)
        else { return nil }
        return raw
    }

    private static func repeatedReferences(in document: CSVDocument, mapping: GenericCSVMapping) -> Set<String> {
        guard let column = mapping.externalIDColumn,
              GenericCSVMapping.referenceHeaders.contains(CSVDetection.comparisonKey(column)) else { return [] }
        var seen = Set<String>()
        var repeated = Set<String>()
        for row in document.records {
            guard let id = document.value(column, in: row)?.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
            if !seen.insert(id).inserted { repeated.insert(id) }
        }
        return repeated
    }

    // MARK: - Betrag

    private struct AmountIssue: Error {
        let reason: String
    }

    /// Text einer reinen Detailzeile: Datum, Betrag, Saldo und alle anderen
    /// Felder leer, nur Beschreibung und/oder Händler gefüllt. Sonst `nil`.
    static func detailText(in record: [String], document: CSVDocument, mapping: GenericCSVMapping) -> String? {
        func normalized(_ header: String) -> String { header.trimmingCharacters(in: .whitespaces).lowercased() }
        let textColumns = Set([mapping.descriptionColumn, mapping.merchantColumn].compactMap { $0 }.map(normalized))
        var detail: [String] = []
        for (column, header) in zip(record, document.headers) {
            let text = column.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            guard textColumns.contains(normalized(header)) else { return nil }
            detail.append(text)
        }
        return detail.isEmpty ? nil : detail.joined(separator: " ")
    }

    private struct AmountDirection {
        var convention: AmountConvention
        var isUncertain = false
        /// Der Kontostand einer Kartendatei nennt die Schulden: Er steigt
        /// mit jedem Kauf.
        var balanceIsDebt = true
    }

    /// Sicht, aus der die Datei ihre Beträge schreibt. Getrennte Spalten für
    /// Soll und Haben sagen die Richtung selbst.
    private func amountDirection(
        in document: CSVDocument,
        mapping: GenericCSVMapping,
        detailsTypeColumn: String?,
        merchantColumn: String?,
        decimalSeparator: Character?,
        verifiedSigns: Bool
    ) -> AmountDirection {
        if verifiedSigns || mapping.debitColumn != nil || mapping.creditColumn != nil || mapping.signColumn != nil {
            return AmountDirection(convention: .account)
        }
        var outflowByType: [String: Bool?] = [:]
        func isOutflow(_ record: [String]) -> Bool? {
            func value(_ column: String?) -> String? { column.flatMap { clean(document.value($0, in: record)) } }
            let type = value(mapping.typeColumn)
            let details = value(detailsTypeColumn)
            let text = mapping.typeColumn == nil ? value(mapping.descriptionColumn) ?? value(merchantColumn) : nil
            let cacheKey = [type, details, text].map { $0 ?? "" }.joined(separator: "\u{1F}")
            if let known = outflowByType[cacheKey] { return known }
            let key = TransactionTypeVocabulary.normalizedKey(type ?? text)
            let result: Bool? = switch key {
            case nil: nil
            case "DEBIT", "DBIT": true
            case "CREDIT", "CRDT": false
            case let key? where typeMeanings[key] == nil && TransactionTypeVocabulary.cardSettlements.contains(key): nil
            case let key?:
                (mapping.typeColumn == nil
                    ? TransactionTypeVocabulary.exactMeaning(of: text)
                    : typeMeanings[key] ?? TransactionTypeVocabulary.meaning(of: details)
                        ?? TransactionTypeVocabulary.meaning(of: type))?.isOutflow
            }
            outflowByType[cacheKey] = .some(result)
            return result
        }
        let rows = document.records.compactMap { record -> AmountConvention.Evidence? in
            guard let raw = document.value(mapping.amountColumn, in: record),
                  let amount = CSVMoneyParser.parse(raw, decimalSeparator: decimalSeparator) else { return nil }
            return AmountConvention.Evidence(
                amount: amount,
                hasPlus: raw.contains("+"),
                isMarked: CSVMoneyParser.hasDirectionMarker(raw),
                isOutflow: isOutflow(record),
                balance: mapping.balanceColumn.flatMap {
                    CSVMoneyParser.parse(document.value($0, in: record), decimalSeparator: decimalSeparator)
                }
            )
        }
        let finding = AmountConvention.detect(in: rows)
        return AmountDirection(
            convention: finding.convention,
            isUncertain: finding.isUncertain,
            balanceIsDebt: AmountConvention.balanceFollowsAmounts(in: rows) ?? true
        )
    }

    /// Eine Zeile, an der sich die Richtung gut erkennen lässt: positiver
    /// Betrag mit Text.
    private static func directionExample(in transactions: [ImportedTransaction]) -> ImportedDirectionExample? {
        let positive = transactions.filter { $0.amount.amount > 0 }
        return (positive.first { $0.merchantDisplayName != nil } ?? positive.first).map {
            ImportedDirectionExample(label: $0.merchantDisplayName ?? "", amount: $0.amount)
        }
    }

    /// „Payment" auf einer Kartenabrechnung ist die Zahlung an die Karte,
    /// auf einem Kontoauszug eine Ausgabe.
    private static func cardSettlement(
        _ key: String, amount: Money, convention: AmountConvention
    ) -> TransactionTypeMeaning? {
        guard convention == .card, amount.amount > 0,
              TransactionTypeVocabulary.cardSettlements.contains(key) else { return nil }
        return .transfer
    }

    private func amount(
        in record: [String],
        document: CSVDocument,
        mapping: GenericCSVMapping,
        headerCurrency: CurrencyCode?,
        decimalSeparator: Character?,
        convention: AmountConvention
    ) -> Result<Money, AmountIssue> {
        let currencyRaw = mapping.currencyColumn.flatMap { document.value($0, in: record) }

        if mapping.debitColumn != nil || mapping.creditColumn != nil {
            let debitRaw = mapping.debitColumn.flatMap { clean(document.value($0, in: record)) }
            let creditRaw = mapping.creditColumn.flatMap { clean(document.value($0, in: record)) }
            let debit = debitRaw.flatMap { CSVMoneyParser.parse($0, decimalSeparator: decimalSeparator) }
            let credit = creditRaw.flatMap { CSVMoneyParser.parse($0, decimalSeparator: decimalSeparator) }
            // Ein gefülltes, aber unlesbares Feld ist ein Fehler, nie 0 (#17).
            if (debitRaw != nil && debit == nil) || (creditRaw != nil && credit == nil) {
                return .failure(AmountIssue(reason: String(localized: "Betrag konnte nicht erkannt werden")))
            }
            let signed: Decimal
            switch (debit ?? 0, credit ?? 0) {
            case (0, 0) where debitRaw == nil && creditRaw == nil:
                return .failure(AmountIssue(reason: String(localized: "Betrag konnte nicht erkannt werden")))
            case (let out, 0): signed = -abs(out)
            case (0, let incoming): signed = abs(incoming)
            default:
                return .failure(AmountIssue(reason: String(localized: "Soll und Haben sind beide gefüllt")))
            }
            let isCredit = (credit ?? 0) != 0 || debitRaw == nil
            let raw = isCredit ? creditRaw : debitRaw
            let column = isCredit ? mapping.creditColumn : mapping.debitColumn
            guard (credit ?? 0) >= 0, !Self.conflicts(raw, debit: !isCredit) else {
                return .failure(AmountIssue(reason: String(localized: "Vorzeichen und Soll/Haben widersprechen sich.")))
            }
            let codes = CSVMoneyParser.currencyCodes(in: column ?? "", context: fallbackCurrency)
            guard codes.count <= 1, let currency = CSVMoneyParser.resolveCurrency(raw, currencyRaw: currencyRaw,
                          headerCurrency: codes.first.map(CurrencyCode.init), fallback: fallbackCurrency) else {
                return .failure(AmountIssue(reason: String(localized: "Die Währung ist ungültig oder widersprüchlich.")))
            }
            let money = Money(amount: signed, currency: currency)
            if let column = mapping.controlAmountColumn, let amount = clean(document.value(column, in: record)) {
                let control = CSVMoneyParser.parseMoney(amount, currencyRaw: currencyRaw, fallback: fallbackCurrency,
                    headerCurrency: CSVMoneyParser.statedCurrency(in: column), decimalSeparator: decimalSeparator)
                guard control == money else {
                    return .failure(AmountIssue(reason: String(localized: "Betrag und Soll/Haben-Spalten stimmen nicht überein.")))
                }
            }
            return .success(money)
        }

        let raw = document.value(mapping.amountColumn, in: record)
        guard let stated = CSVMoneyParser.parse(raw, decimalSeparator: decimalSeparator) else {
            return .failure(AmountIssue(reason: String(localized: "Betrag konnte nicht erkannt werden")))
        }
        // Ab hier gilt die Sicht des Kontos. Soll/Haben am Betrag selbst
        // steht schon in ihr.
        let isFromCard = convention == .card && !CSVMoneyParser.hasDirectionMarker(raw ?? "")
        let number = isFromCard ? -stated : stated
        guard let currency = CSVMoneyParser.resolveCurrency(raw, currencyRaw: currencyRaw,
                                                            headerCurrency: headerCurrency, fallback: fallbackCurrency) else {
            return .failure(AmountIssue(reason: String(localized: "Die Währung ist ungültig oder widersprüchlich.")))
        }
        var money = Money(amount: number, currency: currency)
        // Einige Exporte nennen die Richtung „Type“ (DEBIT / CREDIT).
        // Nur diese eindeutigen Kennzeichen als Soll/Haben interpretieren.
        let type = mapping.typeColumn.flatMap { clean(document.value($0, in: record)) }?.uppercased()
        let marker = mapping.signColumn.map { clean(document.value($0, in: record)) ?? "" }
            ?? type.flatMap { ["DEBIT", "CREDIT", "DBIT", "CRDT"].contains($0) ? $0 : nil }
        if let marker {
            let debit: Bool
            switch marker == "-" ? "S" : marker == "+" ? "H" : CategoryRuleEngine.normalizedKey(marker) {
            case "S", "SOLL", "D", "DR", "DEBIT", "DBIT", "AF", "OUT", "DEBE", "DEBITO", "AUSGANG": debit = true
            case "H", "HABEN", "C", "CR", "CREDIT", "CRDT", "BIJ", "IN", "HABER", "CREDITO", "EINGANG": debit = false
            default:
                return .failure(AmountIssue(reason: String(localized: "Soll/Haben-Kennzeichen „\(marker)“ ist unbekannt")))
            }
            guard isFromCard ? (number < 0) == debit || number == 0
                    : !Self.conflicts(raw, debit: debit) && (debit || number >= 0) else {
                return .failure(AmountIssue(reason: String(localized: "Vorzeichen und Soll/Haben widersprechen sich.")))
            }
            money = Money(amount: debit ? -abs(number) : abs(number), currency: currency)
        }
        return .success(money)
    }

    private static func conflicts(_ raw: String?, debit: Bool) -> Bool {
        guard let raw, debit else { return false }
        let tokens = raw.uppercased().split { !$0.isLetter }
        return raw.contains("+") || tokens.contains { ["H", "C", "CR", "HABEN", "CREDIT", "CRDT", "BIJ", "IN"].contains(String($0)) }
    }

    // MARK: - Status und Art

    private static let bookedStatuses: Set<String> = [
        "BOOKED", "GEBUCHT", "VERBUCHT", "EXECUTED", "AUSGEFUHRT", "AUSGEFUEHRT", "SETTLED", "COMPLETED",
        "COMPLETE", "ABGESCHLOSSEN", "CLEARED", "POSTED", "DONE", "SUCCESS", "SUCCESSFUL", "ERFOLGREICH",
        "OK", "PAID", "BEZAHLT", "FINAL", "COMPTABILISE", "COMPTABILISEE", "CONTABILIZADO", "CONTABILIZZATO",
        "GEBOEKT", "ZAKSIEGOWANA", "REALIZADA", "ESEGUITO"
    ]
    private static let pendingStatuses: Set<String> = [
        "PENDING", "VORGEMERKT", "RESERVED", "RESERVIERT", "OPEN", "OFFEN", "PROCESSING", "IN BEARBEITUNG",
        "AUTHORIZED", "AUTHORISED", "AUSSTEHEND", "EN ATTENTE", "PENDIENTE", "IN ATTESA", "IN BEHANDELING"
    ]
    private static let cancelledStatuses: Set<String> = [
        "CANCELLED", "CANCELED", "STORNIERT", "REJECTED", "ABGELEHNT", "DECLINED", "FAILED",
        "FEHLGESCHLAGEN", "EXPIRED", "ABGELAUFEN", "ANNULE", "ANNULEE", "CANCELADO", "ANNULLATO"
    ]
    private static let reversedStatuses: Set<String> = ["REVERSED", "REVERTED", "RUCKGEBUCHT", "RUECKGEBUCHT"]

    /// Ohne Statusspalte gilt die Zeile als gebucht. Ein vorhandener, aber
    /// unbekannter Status ergibt `nil`: er wird nicht geraten (#17).
    static func status(from raw: String?) -> TransactionStatus? {
        guard let raw else { return .booked }
        let key = CategoryRuleEngine.normalizedKey(raw)
        if key.isEmpty || bookedStatuses.contains(key) { return .booked }
        if pendingStatuses.contains(key) { return .pending }
        if cancelledStatuses.contains(key) { return .cancelled }
        if reversedStatuses.contains(key) { return .reversed }
        return nil
    }

    /// Wertpapierkäufe und -verkäufe: Das Geld verlässt das Konto bzw. kommt
    /// zurück, also zählen sie als Ausgabe/Einnahme: in der eigenen
    /// Kategorie „Geldanlage", damit sie sich vom Alltag trennen lassen
    /// (Nutzer-Entscheid 13.10.2026).
    static func isSecuritiesTrade(_ rawType: String?) -> Bool {
        guard let rawType else { return false }
        let key = CategoryRuleEngine.normalizedKey(rawType)
        let tokens = Set(key.split(separator: " ").map(String.init))
        let tradeWords: Set<String> = [
            "BUY", "SELL", "KAUF", "VERKAUF", "SPARPLAN", "HANDEL", "TRADE", "TRADING", "WERTPAPIERKAUF", "WERTPAPIERVERKAUF",
            "WERTPAPIERORDER"
        ]
        return !tokens.isDisjoint(with: tradeWords) || CategoryRuleEngine.containsTokenSequence(key, "SAVINGS PLAN")
    }

    /// Nur bei einer durch Salden belegten Gutschrift. In vorzeichenlosen
    /// Kartenexporten kann derselbe positive Zahlenwert eine Ausgabe sein.
    private static func verifiedCredit(
        _ key: String, description: String?, amount: Money, verifiedSigns: Bool
    ) -> TransactionTypeMeaning? {
        guard verifiedSigns, amount.amount > 0 else { return nil }
        if key == "KARTENTRANSAKTION" || key == "CARD TRANSACTION" { return .refund }
        if key == "BONUS", let text = TransactionTypeVocabulary.normalizedKey(description),
           ["SAVEBACK", "CASHBACK"].contains(where: { CategoryRuleEngine.containsTokenSequence(text, $0) }) {
            return .cashback
        }
        return nil
    }

    private static let embeddedOriginalRegex = try! NSRegularExpression(
        pattern: #"(?i)\bOriginal:\s*([A-Z]{3})\s+([0-9][0-9.,']*)"#
    )

    /// Liest „Original: EUR 11.12 (1 EUR = …)" aus PDF-Kartenauszügen,
    /// wenn keine eigenen Spalten für Originalbetrag/-währung existieren.
    static func embeddedOriginalMoney(in description: String?, decimalSeparator: Character?) -> (amount: Decimal, currency: CurrencyCode)? {
        guard let description, !description.isEmpty else { return nil }
        let range = NSRange(description.startIndex..., in: description)
        guard let match = embeddedOriginalRegex.firstMatch(in: description, range: range),
              let ccyRange = Range(match.range(at: 1), in: description),
              let amountRange = Range(match.range(at: 2), in: description),
              let amount = CSVMoneyParser.parse(String(description[amountRange]), decimalSeparator: decimalSeparator) else {
            return nil
        }
        return (abs(amount), CurrencyCode(String(description[ccyRange]).uppercased()))
    }

    private func clean(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
