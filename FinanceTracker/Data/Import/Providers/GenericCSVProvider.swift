import Foundation

/// Welche Spalte einer Tabelle welche Bedeutung hat. Die Namen sind die
/// Überschriften, wie sie in der Datei stehen.
struct GenericCSVMapping: Sendable, Equatable {
    let dateColumn: String
    /// Vorzeichenbehafteter Betrag. Leer, wenn die Datei stattdessen
    /// getrennte Soll-/Haben-Spalten führt.
    let amountColumn: String
    var descriptionColumn: String?
    var merchantColumn: String?
    var currencyColumn: String?
    var externalIDColumn: String?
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

    private enum Match {
        /// Nur die exakte Überschrift.
        case exact
        /// Exakt, sonst als Wortanfang, sonst irgendwo enthalten.
        case loose
    }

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

        // Nebenbeträge dürfen nicht als Buchungsbetrag durchgehen.
        let notTheAmount = [
            "original", "fremd", "saldo", "balance", "fee", "gebuhr", "tax", "steuer",
            "price", "preis", "kurs", "shares", "stuck", "rate", "datum", "date",
            "local", "lokal", "cashback", "crypto", "currency", "wahrung"
        ]
        // Währungsspalten von Nebenbeträgen sind nicht die Kontowährung.
        let notTheCurrency = ["original", "fremd", "local", "lokal", "fee", "gebuhr", "cashback", "crypto"]

        guard let date = find([
            "buchungstag", "buchungsdatum", "datum", "date", "booking date", "transaction date",
            "datetime", "timestamp", "completed date", "started date", "posted", "settled",
            "valuta", "valutadatum", "wertstellung", "value date", "fecha"
        ]) else {
            return nil
        }

        // Mehrdeutige Wörter gelten nur als ganze Überschrift („Wert" steckt
        // sonst auch in „Wertstellung"). Bei Kartenexporten mit zwei Beträgen
        // hat der Abrechnungsbetrag („Transaction currency amount") Vorrang vor
        // dem Fremdwährungs-/Kartenbetrag („Card currency amount").
        let amount = find([
            "transaction currency amount", "billing currency amount", "billing amount",
            "settlement currency amount", "settlement amount", "account currency amount"
        ], .exact)
            ?? find(["betrag", "amount", "umsatz", "importe", "montant", "bedrag"], excluding: notTheAmount)
            ?? find(["value", "wert", "summe", "total", "net", "net amount", "movement"], .exact)
        let currency = find([
            "transaction currency", "billing currency", "settlement currency", "account currency"
        ], .exact)
            ?? find(["wahrung", "waehrung", "currency", "ccy", "cur"], excluding: notTheCurrency)
                .flatMap { $0 == amount ? nil : $0 }
        let debit = find(
            ["soll", "debit", "belastung", "ausgang", "abgang", "zahlungsausgang", "ausgaben", "auszahlung",
             "soll eur", "soll betrag", "debit amount", "betrag soll", "money out", "money out eur",
             "paid out", "outflow", "withdrawal"],
            .exact
        )
        let credit = find(
            ["haben", "credit", "gutschrift", "eingang", "zugang", "zahlungseingang", "einnahmen", "einzahlung",
             "haben eur", "haben betrag", "credit amount", "betrag haben", "money in", "money in eur",
             "paid in", "inflow", "deposit"],
            .exact
        )
        let hasSplitAmounts = debit != nil && credit != nil
        guard amount != nil || hasSplitAmounts else { return nil }

        return GenericCSVMapping(
            dateColumn: date,
            amountColumn: amount ?? "",
            descriptionColumn: find([
                "verwendungszweck", "buchungstext", "buchungsinformation", "umsatztext", "beschreibung",
                "description", "memo", "purpose", "details", "payment reference", "zahlungsreferenz",
                "vorgang", "text", "notiz", "note", "comment", "remark", "title", "titel", "narration"
            ]),
            merchantColumn: find(
                [
                    "empfanger", "empfaenger", "begunstigter", "beguenstigter", "zahlungsempfanger",
                    "auftraggeber", "name zahlungsbeteiligter", "counterparty name", "counterparty",
                    "merchant", "handler", "haendler", "handelspartner", "geschaftspartner",
                    "geschaeftspartner", "payee", "recipient", "partner name", "partnername",
                    "vendor", "shop", "store", "gegenkonto", "gegenseite", "name"
                ],
                excluding: ["account", "konto", "bank", "user", "holder", "inhaber", "iban", "bic"]
            ),
            currencyColumn: currency,
            // Nur eindeutige Überschriften: Eine falsch erkannte ID-Spalte
            // (z. B. Gläubiger-ID) ließe verschiedene Buchungen als Duplikate
            // zusammenfallen.
            externalIDColumn: find([
                "id", "transaction id", "transaktions id", "transaktionsnummer", "umsatz id",
                "reference", "referenz", "buchungsreferenz", "kundenreferenz"
            ], .exact),
            debitColumn: amount == nil ? debit : nil,
            creditColumn: amount == nil ? credit : nil,
            statusColumn: find(["status", "state", "buchungsstatus", "transaction status", "payment status", "settlement status"], .exact),
            typeColumn: find(
                ["type", "typ", "transaction type", "transaktionstyp", "umsatzart", "buchungsart", "art",
                 "merchant type", "payment type", "zahlungsart"],
                .exact
            ),
            balanceColumn: find(["saldo", "kontostand", "balance", "saldo nach buchung"]),
            signColumn: find(
                ["s h", "soll haben", "soll oder haben", "sh", "debit credit", "credit debit", "dr cr", "cr dr",
                 "credit debit indicator", "debit credit indicator", "cd indicator"],
                .exact
            ),
            fallbackDateColumn: find(
                ["started date", "transaction date", "buchungsdatum", "buchungstag", "datum", "date",
                 "valuta", "valutadatum", "wertstellung", "value date", "post date", "posting date"],
                .exact,
                excluding: []
            ).flatMap { $0 == date ? nil : $0 },
            timeColumn: find(["time", "uhrzeit", "zeit", "buchungszeit", "transaction time"], .exact),
            feeColumn: find(["fee", "fees", "gebuhr", "gebuhren", "entgelt", "fee amount", "gebuhrenbetrag"], .exact),
            feeCurrencyColumn: find(["fee currency", "gebuhr wahrung", "gebuhrenwahrung"], .exact),
            originalAmountColumn: find([
                "original amount", "originalbetrag", "betrag original", "amount local", "local amount",
                "foreign amount", "fremdwahrungsbetrag", "betrag in fremdwahrung", "fiat amount local",
                "card currency amount"
            ], .exact).flatMap { $0 == amount ? nil : $0 },
            originalCurrencyColumn: find([
                "original currency", "originalwahrung", "amount local currency", "local currency",
                "foreign currency", "fremdwahrung", "card currency"
            ], .exact).flatMap { $0 == currency ? nil : $0 },
            cashbackColumn: find(["cashback earned", "cashback", "cashback amount", "cashback betrag"], .exact),
            cashbackCurrencyColumn: find(["cashback currency", "cashback wahrung"], .exact),
            merchantCategoryColumn: find(["category", "merchant category", "mcc", "branche", "kategorie"], .exact),
            cryptoAssetColumn: find(["crypto asset"], .exact),
            cryptoAmountColumn: find(["crypto amount"], .exact)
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

    /// Sucht die Überschriftenzeile: zuerst über Spaltennamen, sonst über
    /// eindeutige Inhaltsmuster (Datum, genau eine eindeutige Betragsspalte).
    /// Bei Mehrdeutigkeit wird nicht geraten (#17).
    static func locate(in rows: [[String]]) -> (document: CSVDocument, mapping: GenericCSVMapping)? {
        for index in rows.indices.prefix(30) {
            let document = CSVDocument(
                headers: rows[index].map { $0.trimmingCharacters(in: .whitespaces) },
                records: Array(rows[(index + 1)...])
            )
            if let mapping = detect(in: document), mapping.matchesData(in: document) {
                return (document, mapping)
            }
        }
        for index in rows.indices.prefix(30) {
            let headers = rows[index].map { $0.trimmingCharacters(in: .whitespaces) }
            guard headers.count >= 2,
                  headers.allSatisfy({ !$0.isEmpty }),
                  Set(headers.map { $0.lowercased() }).count == headers.count else { continue }
            let document = CSVDocument(headers: headers, records: Array(rows[(index + 1)...]))
            if let mapping = inferFromContent(in: document), mapping.matchesData(in: document) {
                return (document, mapping)
            }
        }
        return nil
    }

    /// Stufe 2 (inhaltsbasierter Auto-Mapper): Erkennt Datum, Betrag, Währung,
    /// Referenz und Beschreibung direkt aus den Datenzeilen, wenn eine Bank
    /// unübliche oder fremdsprachige Überschriften nutzt. Bricht bei
    /// Mehrdeutigkeit (z. B. zwei unbenannte Betragsspalten) strikt ab (#17).
    static func inferFromContent(in document: CSVDocument) -> GenericCSVMapping? {
        let headers = document.headers
        guard headers.count >= 2 else { return nil }
        let sample = Array(
            document.records
                .filter { $0.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
                .prefix(25)
        )
        guard !sample.isEmpty else { return nil }

        let keys = headers.map(CSVDetection.comparisonKey)
        let excludedAmountHints = [
            "original", "fremd", "saldo", "balance", "fee", "gebuhr", "tax", "steuer",
            "price", "preis", "kurs", "shares", "stuck", "rate", "datum", "date",
            "local", "lokal", "cashback", "crypto", "currency", "wahrung"
        ]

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
        guard let dateIndex = dateIndices.first else { return nil }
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
            let hasMonetaryShape: Bool
        }
        var amountCandidates: [AmountCandidate] = []
        for idx in headers.indices where !dateIndexSet.contains(idx) && idx != currencyIndex {
            guard !excludedAmountHints.contains(where: { keys[idx].contains($0) }) else { continue }
            let values = columnValues(idx)
            guard !values.isEmpty else { continue }
            let separator = CSVMoneyParser.decimalSeparator(in: values)
            let parsed = values.compactMap { CSVMoneyParser.parse($0, decimalSeparator: separator) }
            guard Double(parsed.count) / Double(values.count) >= 0.8 else { continue }

            let hasSigned = parsed.contains { $0 < 0 } && parsed.contains { $0 > 0 } || parsed.contains { $0 < 0 }
            let hasMonetaryShape = values.contains { value in
                value.contains(".") || value.contains(",")
                    || value.contains("-") || value.contains("+") || value.contains("\u{2212}")
                    || CSVMoneyParser.statedCurrency(in: value) != nil
            }
            guard hasMonetaryShape else { continue }
            amountCandidates.append(AmountCandidate(index: idx, hasSignedValues: hasSigned, hasMonetaryShape: hasMonetaryShape))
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

        return GenericCSVMapping(
            dateColumn: headers[dateIndex],
            amountColumn: headers[amountIndex],
            descriptionColumn: bestDescription.map { headers[$0.index] },
            merchantColumn: nil,
            currencyColumn: currencyIndex.map { headers[$0] },
            externalIDColumn: externalIDIndex.map { headers[$0] }
        )
    }
}

/// Liest beliebige Kontoexporte als Tabelle: Spalten werden an ihren
/// Überschriften erkannt, nicht an der Bank.
struct GenericCSVProvider: ImportProvider {
    static let providerIdentifier = "generic_csv"

    private let forcedMapping: GenericCSVMapping?
    /// Vom Nutzer festgelegte Bedeutung unbekannter Buchungsarten
    /// (Schlüssel: `TransactionTypeVocabulary.normalizedKey`). Hat Vorrang
    /// vor dem Wörterbuch (#22).
    private let typeMeanings: [String: TransactionTypeMeaning]
    /// Vom Nutzer bestätigter Dezimaltrenner, wenn die Datei ihn nicht verrät.
    private let decimalSeparatorChoice: Character?

    let identifier: String = GenericCSVProvider.providerIdentifier
    var displayName: String { String(localized: "Tabelle mit Transaktionen") }
    let transactionSource: TransactionSource = .genericCSV
    let fallbackCurrency: CurrencyCode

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

    func with(fallbackCurrency: CurrencyCode) -> GenericCSVProvider {
        GenericCSVProvider(fallbackCurrency: fallbackCurrency, forcedMapping: forcedMapping, typeMeanings: typeMeanings, decimalSeparatorChoice: decimalSeparatorChoice)
    }

    func with(typeMeanings: [String: TransactionTypeMeaning]) -> GenericCSVProvider {
        GenericCSVProvider(fallbackCurrency: fallbackCurrency, forcedMapping: forcedMapping, typeMeanings: typeMeanings, decimalSeparatorChoice: decimalSeparatorChoice)
    }

    func with(decimalSeparatorChoice: Character?) -> GenericCSVProvider {
        GenericCSVProvider(fallbackCurrency: fallbackCurrency, forcedMapping: forcedMapping, typeMeanings: typeMeanings, decimalSeparatorChoice: decimalSeparatorChoice)
    }

    func canHandle(_ file: ImportFile) async throws -> Bool {
        if forcedMapping != nil { return true }
        do {
            return GenericCSVMapping.locate(in: try CSVReader.parseRows(file.data)) != nil
        } catch CSVReadError.unterminatedQuote(let record) {
            // Eine Tabelle dieser Art, aber beschädigt: Das wird gemeldet,
            // statt als „kein passendes Format" zu enden (#18). Was gar keine
            // solche Tabelle ist (ein Bild, ein Archiv), bleibt bei `false`.
            guard Self.looksLikeTable(file.data) else { return false }
            throw Self.unterminatedQuoteError(record: record)
        } catch {
            return false
        }
    }

    /// Ob die ersten Zeilen für sich genommen eine Kopfzeile mit Datum und
    /// Betrag ergeben.
    static func looksLikeTable(_ data: Data) -> Bool {
        let rows = CSVReader.text(from: data)
            .split(whereSeparator: \.isNewline)
            .prefix(40)
            .compactMap { try? CSVReader.parseRows(String($0)).first }
        return GenericCSVMapping.locate(in: rows) != nil
    }

    static func unterminatedQuoteError(record: Int) -> ImportError {
        .unsupportedFormat(reason: String(localized: "Ab Datenzeile \(record) beginnt ein Anführungszeichen, das bis zum Dateiende nicht geschlossen wird. Die Datei ist unvollständig oder beschädigt."))
    }

    func resolveMapping(in document: CSVDocument) -> GenericCSVMapping? {
        forcedMapping ?? GenericCSVMapping.detect(in: document)
    }

    func parse(_ file: ImportFile) async throws -> ProviderParseResult {
        let document: CSVDocument
        let mapping: GenericCSVMapping
        do {
            if let forcedMapping {
                // Manuelle Zuordnung bezieht sich auf die erste Zeile der Datei.
                document = try CSVReader.parse(file.data)
                mapping = forcedMapping
            } else {
                guard let located = GenericCSVMapping.locate(in: try CSVReader.parseRows(file.data)) else {
                    throw ImportError.missingColumns(missing: ["Datum-Spalte", "Betrag-Spalte"])
                }
                (document, mapping) = located
            }
        } catch CSVReadError.unterminatedQuote(let record) {
            throw Self.unterminatedQuoteError(record: record)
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
        let monthFirst = CSVDateParser.prefersMonthFirst(
            in: document.records.compactMap { document.value(mapping.dateColumn, in: $0) }
        )
        // Führt die Datei Vorzeichen (mindestens ein negativer Betrag oder
        // Soll/Haben getrennt), bestimmt das Vorzeichen die Richtung. Sonst
        // sind alle Beträge positiv und die Art sagt, wohin das Geld geht.
        let amountsAreSigned = mapping.debitColumn != nil || mapping.signColumn != nil
            || document.records.contains { record in
                guard !mapping.amountColumn.isEmpty,
                      let parsed = CSVMoneyParser.parse(
                          document.value(mapping.amountColumn, in: record),
                          decimalSeparator: decimalSeparator
                      ) else { return false }
                return parsed < 0
            }
        var unknownTypes: [String: (label: String, count: Int)] = [:]
        // Zeile und Position der zuletzt gelesenen Buchung, an die eine
        // Detailzeile direkt darunter anschließen darf.
        var lastBooking: (rowIndex: Int, transactionIndex: Int)?

        for (index, record) in document.records.enumerated() {
            let rowIndex = index + 1
            func value(_ column: String?) -> String? {
                column.flatMap { $0.isEmpty ? nil : document.value($0, in: record) }
            }

            // Detailzeile ohne Datum und Betrag direkt unter einer Buchung
            // (PDF-Auszüge setzen „Location: …" oder die Kartennummer in
            // eine eigene Zeile): Sie gehört zur Buchung darüber und ist
            // keine Fehlzeile (#18 zählt nur echte Ausfälle).
            if let previous = lastBooking, previous.rowIndex == rowIndex - 1,
               let detail = Self.detailText(in: record, document: document, mapping: mapping) {
                var booking = transactions[previous.transactionIndex]
                booking.rawDescription = [booking.rawDescription, detail].compactMap { $0 }.joined(separator: " ")
                transactions[previous.transactionIndex] = booking
                lastBooking = (rowIndex, previous.transactionIndex)
                continue
            }

            let money: Money
            switch amount(in: record, document: document, mapping: mapping, decimalSeparator: decimalSeparator) {
            case .success(let parsed): money = parsed
            case .failure(let issue):
                issues.append(ImportRowIssue(rowIndex: rowIndex, reason: issue.reason))
                continue
            }

            let dateText = [clean(value(mapping.dateColumn)), clean(value(mapping.timeColumn))]
                .compactMap { $0 }
                .joined(separator: " ")
            guard let bookedDate = CSVDateParser.parse(dateText.isEmpty ? nil : dateText, monthFirst: monthFirst)
                    ?? CSVDateParser.parse(value(mapping.dateColumn), monthFirst: monthFirst)
                    ?? CSVDateParser.parse(value(mapping.fallbackDateColumn), monthFirst: monthFirst) else {
                issues.append(ImportRowIssue(rowIndex: rowIndex, reason: String(localized: "Datum konnte nicht erkannt werden")))
                continue
            }

            let statusRaw = clean(value(mapping.statusColumn))
            guard let status = Self.status(from: statusRaw) else {
                issues.append(ImportRowIssue(rowIndex: rowIndex, reason: String(localized: "Status „\(statusRaw ?? "")“ ist unbekannt")))
                continue
            }

            let rawMerchant = clean(value(mapping.merchantColumn))
            let rawDescription = clean(value(mapping.descriptionColumn))
            let rawType = clean(value(mapping.typeColumn))

            // Art der Buchung: Nutzerentscheidung vor Wörterbuch; Unbekanntes
            // bleibt beim Vorzeichen und wird der Vorschau gemeldet.
            var kind = TransactionKind.unknown
            var signedMoney = money
            if let typeKey = TransactionTypeVocabulary.normalizedKey(rawType) {
                if let meaning = typeMeanings[typeKey] ?? TransactionTypeVocabulary.meaning(of: rawType) {
                    if !amountsAreSigned {
                        signedMoney = meaning.signed(money)
                        kind = meaning.kind
                    } else if meaning.agrees(withSignOf: money) {
                        kind = meaning.kind
                    }
                } else if !Self.isSecuritiesTrade(rawType) {
                    // Wertpapierhandel ist erkannt (Kategorie Geldanlage),
                    // die Richtung gibt das Vorzeichen: keine Rückfrage.
                    let known = unknownTypes[typeKey]
                    unknownTypes[typeKey] = (known?.label ?? rawType ?? typeKey, (known?.count ?? 0) + 1)
                }
            }
            // Ohne Spalte für die Art: Ist die Beschreibung als Ganzes eine
            // bekannte Art („Swap", „Top-up"), gilt sie, sofern das
            // Vorzeichen passt.
            if mapping.typeColumn == nil,
               let meaning = TransactionTypeVocabulary.exactMeaning(of: rawDescription ?? rawMerchant),
               !amountsAreSigned || meaning.agrees(withSignOf: money) {
                kind = meaning.kind
            }

            let columnOriginalCurrency = clean(value(mapping.originalCurrencyColumn)).map(CurrencyCode.init)
            let columnOriginalAmount = clean(value(mapping.originalAmountColumn))
                .flatMap { CSVMoneyParser.parse($0, decimalSeparator: decimalSeparator) }
                .map { abs($0) }
            let embeddedOriginal = (columnOriginalAmount == nil && columnOriginalCurrency == nil)
                ? Self.embeddedOriginalMoney(in: rawDescription)
                : nil
            let originalCurrency = columnOriginalCurrency ?? embeddedOriginal?.currency
            let originalAmount = columnOriginalAmount ?? embeddedOriginal?.amount
            let cashbackCurrency = clean(value(mapping.cashbackCurrencyColumn)).map(CurrencyCode.init)
            let merchantCategoryID = MerchantCategoryMapper.categoryID(for: clean(value(mapping.merchantCategoryColumn)))
            let externalID = clean(value(mapping.externalIDColumn))

            lastBooking = (rowIndex, transactions.count)
            transactions.append(
                ImportedTransaction(
                    externalID: externalID,
                    status: status,
                    kind: kind,
                    amount: signedMoney,
                    bookedAt: status == .pending ? nil : bookedDate,
                    authorizedAt: status == .pending ? bookedDate : nil,
                    rawDescription: rawDescription,
                    rawMerchantName: rawMerchant,
                    merchantDisplayName: rawMerchant ?? rawDescription,
                    cryptoAsset: clean(value(mapping.cryptoAssetColumn)),
                    cryptoAmount: clean(value(mapping.cryptoAmountColumn)).flatMap { CSVMoneyParser.parse($0) },
                    cashbackAmount: clean(value(mapping.cashbackColumn))
                        .flatMap { CSVMoneyParser.parse($0, decimalSeparator: decimalSeparator) }
                        .flatMap { $0 == 0 ? nil : abs($0) },
                    cashbackCurrency: cashbackCurrency,
                    originalAmount: originalAmount,
                    originalCurrency: originalCurrency,
                    suggestedCategoryID: Self.isSecuritiesTrade(rawType) ? Category.investments.id : merchantCategoryID,
                    balanceAfter: clean(value(mapping.balanceColumn)).flatMap {
                        CSVMoneyParser.parse($0, decimalSeparator: decimalSeparator)
                    }
                )
            )

            // Gebühr in eigener Spalte: eigene Gebührenbuchung, damit sie in
            // Ausgaben und Saldo auftaucht. Unlesbar heißt Zeilenhinweis (#17).
            if let feeRaw = clean(value(mapping.feeColumn)) {
                guard let fee = CSVMoneyParser.parse(feeRaw, decimalSeparator: decimalSeparator) else {
                    issues.append(ImportRowIssue(rowIndex: rowIndex, reason: String(localized: "Gebühr konnte nicht erkannt werden")))
                    continue
                }
                if fee != 0 {
                    let feeCurrency = clean(value(mapping.feeCurrencyColumn)).map(CurrencyCode.init) ?? money.currency
                    let label = [String(localized: "Gebühr"), rawMerchant ?? rawDescription].compactMap { $0 }.joined(separator: ": ")
                    transactions.append(
                        ImportedTransaction(
                            externalID: externalID.map { $0 + "-fee" },
                            status: status,
                            kind: .fee,
                            amount: Money(amount: -abs(fee), currency: feeCurrency),
                            bookedAt: status == .pending ? nil : bookedDate,
                            authorizedAt: status == .pending ? bookedDate : nil,
                            rawDescription: label,
                            rawMerchantName: label,
                            merchantDisplayName: label
                        )
                    )
                }
            }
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
                : amountSamples.first(where: CSVMoneyParser.isAmbiguous)?.trimmingCharacters(in: .whitespaces)
        )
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

    private func amount(
        in record: [String],
        document: CSVDocument,
        mapping: GenericCSVMapping,
        decimalSeparator: Character?
    ) -> Result<Money, AmountIssue> {
        let currencyRaw = mapping.currencyColumn.flatMap { document.value($0, in: record) }

        if let debitColumn = mapping.debitColumn, let creditColumn = mapping.creditColumn {
            let debitRaw = clean(document.value(debitColumn, in: record))
            let creditRaw = clean(document.value(creditColumn, in: record))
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
            // Zeichen oder Code im Feld („-12,30 $") oder in der Überschrift.
            let statedCurrency = [debitRaw, creditRaw].compactMap { $0 }.lazy
                .compactMap(CSVMoneyParser.statedCurrency(in:)).first
                ?? CSVMoneyParser.statedCurrency(in: debitColumn + " " + creditColumn)
            guard let money = CSVMoneyParser.parseMoney(
                NSDecimalNumber(decimal: signed).stringValue,
                currencyRaw: currencyRaw,
                fallback: fallbackCurrency,
                headerCurrency: statedCurrency
            ) else {
                return .failure(AmountIssue(reason: String(localized: "Betrag konnte nicht erkannt werden")))
            }
            return .success(money)
        }

        guard var money = CSVMoneyParser.parseMoney(
            document.value(mapping.amountColumn, in: record),
            currencyRaw: currencyRaw,
            fallback: fallbackCurrency,
            headerCurrency: CSVMoneyParser.statedCurrency(in: mapping.amountColumn),
            decimalSeparator: decimalSeparator
        ) else {
            return .failure(AmountIssue(reason: String(localized: "Betrag konnte nicht erkannt werden")))
        }
        // Vorzeichenloser Betrag mit eigener Soll/Haben-Spalte.
        if let signColumn = mapping.signColumn, let marker = clean(document.value(signColumn, in: record)) {
            switch marker == "-" ? "S" : marker == "+" ? "H" : CategoryRuleEngine.normalizedKey(marker) {
            case "S", "SOLL", "D", "DR", "DEBIT", "DBIT":
                money = Money(amount: -abs(money.amount), currency: money.currency)
            case "H", "HABEN", "C", "CR", "CREDIT", "CRDT":
                money = Money(amount: abs(money.amount), currency: money.currency)
            default:
                return .failure(AmountIssue(reason: String(localized: "Soll/Haben-Kennzeichen „\(marker)“ ist unbekannt")))
            }
        }
        return .success(money)
    }

    // MARK: - Status und Art

    private static let bookedStatuses: Set<String> = [
        "BOOKED", "GEBUCHT", "VERBUCHT", "EXECUTED", "AUSGEFUHRT", "AUSGEFUEHRT", "SETTLED", "COMPLETED",
        "COMPLETE", "ABGESCHLOSSEN", "CLEARED", "POSTED", "DONE", "SUCCESS", "SUCCESSFUL", "ERFOLGREICH",
        "OK", "PAID", "BEZAHLT", "FINAL"
    ]
    private static let pendingStatuses: Set<String> = [
        "PENDING", "VORGEMERKT", "RESERVED", "RESERVIERT", "OPEN", "OFFEN", "PROCESSING", "IN BEARBEITUNG",
        "AUTHORIZED", "AUTHORISED", "AUSSTEHEND"
    ]
    private static let cancelledStatuses: Set<String> = [
        "CANCELLED", "CANCELED", "STORNIERT", "REJECTED", "ABGELEHNT", "DECLINED", "FAILED",
        "FEHLGESCHLAGEN", "EXPIRED", "ABGELAUFEN"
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

    private static let embeddedOriginalRegex = try! NSRegularExpression(
        pattern: #"(?i)\bOriginal:\s*([A-Z]{3})\s+([0-9][0-9.,']*)"#
    )

    /// Liest „Original: EUR 11.12 (1 EUR = …)" aus PDF-Kartenauszügen,
    /// wenn keine eigenen Spalten für Originalbetrag/-währung existieren.
    static func embeddedOriginalMoney(in description: String?) -> (amount: Decimal, currency: CurrencyCode)? {
        guard let description, !description.isEmpty else { return nil }
        let range = NSRange(description.startIndex..., in: description)
        guard let match = embeddedOriginalRegex.firstMatch(in: description, range: range),
              let ccyRange = Range(match.range(at: 1), in: description),
              let amountRange = Range(match.range(at: 2), in: description),
              let amount = CSVMoneyParser.parse(String(description[amountRange])) else {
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
