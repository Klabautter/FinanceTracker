import Foundation
import PDFKit

enum PDFStatementError: Error, Equatable {
    case unreadable
    case noText
    case noTable
}

/// Liest die Umsatztabelle eines PDF-Kontoauszugs und gibt sie als CSV-Text
/// weiter: danach läuft derselbe Import wie für jede andere Tabelle.
///
/// Ein PDF kennt keine Tabellen, nur Wörter an Positionen. Die Spalten
/// ergeben sich aus der Überschriftenzeile (dieselbe Erkennung wie beim
/// CSV-Import), die Zeilen aus den Betragszeilen: Alles, was dicht um einen
/// Betrag steht, gehört zu dieser Buchung, so bleiben mehrzeilige
/// Beschreibungen und umbrochene Datumsangaben zusammen.
enum PDFStatementConverter {
    static let magic: [UInt8] = [0x25, 0x50, 0x44, 0x46, 0x2D] // "%PDF-"

    static func isPDF(_ data: Data) -> Bool {
        data.count > magic.count && Array(data.prefix(magic.count)) == magic
    }

    static func extract(from data: Data, progress: StatementSource.Progress = { _ in }) throws -> ExtractedStatement {
        guard let document = PDFDocument(data: data), !document.isLocked else { throw PDFStatementError.unreadable }
        var pages: [[Word]] = []
        var reports: [StatementPage] = []
        let total = document.pageCount
        for index in 0..<total {
            try Task.checkCancellation()
            var report = StatementPage(id: index + 1)
            progress(.pdf(page: index + 1, total: total, ocr: false))
            let pageWords: [Word] = try autoreleasepool {
                guard let page = document.page(at: index) else {
                    report.status = .unreadable
                    return []
                }
                var native = words(on: page)
                // PDFKit ersetzt verschachtelte PDF-Formulare (Form XObjects)
                // gelegentlich durch U+FFFC. Die Seite einmal als Vektorgrafik
                // neu zeichnen, damit CoreGraphics den Text zugänglich macht.
                let embedded = native.contains { $0.text.contains("\u{fffc}") }
                    && !native.contains { looksLikeAmount($0.text) }
                if embedded, let expanded = expandedWords(on: page) {
                    native = expanded
                    report.expandedContent = true
                }
                // Manche Scans enthalten noch eine digitale Kopf-/Fußzeile.
                guard native.isEmpty || (embedded && !report.expandedContent) || needsOCR(page, native: native) else { return native }
                progress(.pdf(page: index + 1, total: total, ocr: true))
                do {
                    let result = try StatementOCR.recognize(page)
                    if result.blank { report.status = .blank; return [] }
                    report.usedOCR = true
                    report.lowConfidence = result.uncertain
                    guard !result.words.isEmpty else { report.status = .unreadable; return native }
                    // Die Reihenfolge von Vision-Beobachtungen ist spaltenweise.
                    // Zuerst Zeilen bilden, dann von links nach rechts lesen.
                    let groups = lines(of: result.words, tolerance: max(2, medianHeight(result.words) * 0.45))
                    return groups.flatMap { line -> [Word] in
                        let y = line.map(\.midY).reduce(0, +) / Double(line.count)
                        return line.map { var word = $0; word.midY = y; return word }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    report.status = .unreadable
                    return native
                }
            }
            reports.append(report)
            pages.append(pageWords)
        }
        guard pages.contains(where: { !$0.isEmpty }) else { throw PDFStatementError.noText }
        return try extract(pages, reports: reports)
    }

    private static func expandedWords(on page: PDFPage) -> [Word]? {
        guard let source = page.pageRef else { return nil }
        var bounds = page.bounds(for: .mediaBox)
        guard bounds.width.isFinite, bounds.height.isFinite, min(bounds.width, bounds.height) > 0 else { return nil }
        let buffer = NSMutableData()
        guard let consumer = CGDataConsumer(data: buffer),
              let output = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return nil }
        output.beginPDFPage(nil)
        output.drawPDFPage(source)
        output.endPDFPage()
        output.closePDF()
        guard let document = PDFDocument(data: buffer as Data), let drawn = document.page(at: 0) else { return nil }
        let extracted = words(on: drawn)
        return extracted.contains { looksLikeAmount($0.text) } ? extracted : nil
    }

    private static func needsOCR(_ page: PDFPage, native: [Word]) -> Bool {
        guard let dict = page.pageRef?.dictionary else { return false }
        var resources: CGPDFDictionaryRef?
        var objects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(dict, "Resources", &resources), let resources,
              CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let objects,
              CGPDFDictionaryGetCount(objects) > 0 else { return false }
        // Ein Logo macht einen Auszug mit digitalem Tabelleninhalt nicht
        // zum Scan. Geometrie und Text sind in diesem Fall bereits verfügbar.
        if native.contains(where: { looksLikeAmount($0.text) }) && native.count > 8 { return false }
        var raster = false
        CGPDFDictionaryApplyBlock(objects, { _, object, _ in
            var image: CGPDFStreamRef?
            if CGPDFObjectGetValue(object, .stream, &image), let image,
               let properties = CGPDFStreamGetDictionary(image) {
                var width: CGPDFInteger = 0
                var height: CGPDFInteger = 0
                if CGPDFDictionaryGetInteger(properties, "Width", &width),
                   CGPDFDictionaryGetInteger(properties, "Height", &height), min(width, height) >= 300 {
                    raster = true
                }
            }
            return !raster
        }, nil)
        return raster
    }

    /// Kästen wie „Closing balance" mit Betrag und Datum darunter werden zu
    /// einer Zeile („Closing balance $1,375.17 at end of 31 Oct 2026"): Ein
    /// Feld ohne Ziffern sammelt, was in den zwei Zeilen darunter linksbündig
    /// unter ihm steht.
    private static func stackedLines(_ pageLines: [[Word]]) -> [String] {
        let cellLines = pageLines.map(merged)
        var result: [String] = []
        for (index, cells) in cellLines.enumerated() {
            for label in cells where !label.text.contains(where: \.isNumber) {
                let below = cellLines.dropFirst(index + 1).prefix(2).compactMap { line in
                    line.first { abs($0.minX - label.minX) <= label.height }
                }
                guard below.count == 2 || (below.count == 1 && below[0].text.contains(where: \.isNumber)) else { continue }
                result.append(([label] + below).map(\.text).joined(separator: " "))
            }
        }
        return result
    }

    // MARK: - Wörter mit Position

    struct Word: Equatable, Sendable {
        var text: String
        var minX: Double
        var maxX: Double
        /// Vertikale Mitte, von der Seitenoberkante gemessen.
        var midY: Double
        var height: Double
    }

    private static func words(on page: PDFPage) -> [Word] {
        guard let string = page.string else { return [] }
        let text = string as NSString
        let pageHeight = Double(page.bounds(for: .mediaBox).height)
        var result: [Word] = []

        // Position je Wort über eine Auswahl: Nur sie verwendet dieselbe
        // Zeichenzählung wie `page.string`.
        var location = 0
        let separators = CharacterSet.whitespacesAndNewlines
        while location < text.length {
            let rest = NSRange(location: location, length: text.length - location)
            let start = text.rangeOfCharacter(from: separators.inverted, options: [], range: rest)
            guard start.location != NSNotFound else { break }
            let tail = NSRange(location: start.location, length: text.length - start.location)
            let end = text.rangeOfCharacter(from: separators, options: [], range: tail)
            let wordEnd = end.location == NSNotFound ? text.length : end.location
            let range = NSRange(location: start.location, length: wordEnd - start.location)
            location = wordEnd

            guard let bounds = page.selection(for: range)?.bounds(for: page),
                  !bounds.isNull, bounds.width > 0, bounds.height > 0 else { continue }
            result.append(Word(
                text: text.substring(with: range),
                minX: Double(bounds.minX),
                maxX: Double(bounds.maxX),
                midY: pageHeight - Double(bounds.midY),
                height: Double(bounds.height)
            ))
        }
        return result
    }

    // MARK: - Tabelle

    private struct Column {
        let name: String
        let minX: Double
        let maxX: Double
    }

    private struct Header {
        let columns: [Column]
        let y: Double
        let mapping: GenericCSVMapping
        var compact = false
        var names: [String] { columns.map(\.name) }
    }

    /// Kern ohne PDFKit: aus positionierten Wörtern je Seite wird CSV-Text.
    static func csvText(fromPages pages: [[Word]]) throws -> String {
        try extract(pages, reports: pages.indices.map { StatementPage(id: $0 + 1) }).csvText
    }

    private struct Segment {
        let pageIndex: Int
        let words: [Word]
        let anchors: [Double]
        let header: Header
        let hasExplicitHeader: Bool
        let pendingRows: IndexSet
        let stackedValueDate: Bool
    }

    private static func cardActivity(_ segment: Segment) throws -> (headers: [String], rows: [CardActivityTable.Row])? {
        let header = segment.header
        let mapping = header.mapping
        guard let description = mapping.descriptionColumn, let reference = mapping.externalIDColumn,
              let currency = CSVMoneyParser.statedCurrency(in: mapping.amountColumn) else { return nil }
        let names = [mapping.dateColumn, description, mapping.amountColumn, reference]
        guard header.columns.count == names.count, Set(header.names) == Set(names) else { return nil }
        let order = header.names.compactMap(names.firstIndex(of:))
        let indices = Dictionary(uniqueKeysWithValues: segment.anchors.enumerated().map { ($1, $0) })
        let physicalLines = lines(of: segment.words).map { line in
            var cells = Array(repeating: [String](), count: 4)
            for word in line {
                if let column = columnIndex(for: word, in: header.columns) { cells[order[column]].append(word.text) }
            }
            let anchor = line.lazy.compactMap { indices[$0.midY] }.first
            return CardActivityTable.Line(date: cells[0].joined(separator: " "),
                                          description: cells[1].joined(separator: " "),
                                          amount: cells[2].joined(separator: " "),
                                          reference: cells[3].joined(separator: " "),
                                          section: anchor.map { segment.pendingRows.contains($0) ? .pending : .activity })
        }
        guard let rows = try CardActivityTable.rows(physicalLines, currency: currency) else { return nil }
        return (names + CardActivityTable.extraColumns, rows)
    }

    /// In schmalen Datumsspalten stehen Tag, Monat und Jahr teils auf drei
    /// Grundlinien. Dazwischen können schon Art, Text und Betrag beginnen.
    /// Nur die eindeutig abgegrenzten Zellen umordnen. Belege, Vorzeichen und
    /// Zeilennummern bleiben für die anschließende Saldenprüfung erhalten.
    private static func alignedBalanceLines(_ lines: [[Word]], text: [String]) -> [String] {
        guard let header = lines.indices.first(where: { index in
            let row = lines[index]
            return row.count >= 6 && ["date", "datum"].contains(row[0].text.lowercased())
                && ["type", "typ", "art"].contains(row[1].text.lowercased())
                && ["description", "beschreibung"].contains(row[2].text.lowercased())
                && BalanceStatementText.hasTypedHeader(text[index])
        }) else { return text }
        let columns = lines[header]
        let dateEnd = columns[1].minX - 2
        let typeEnd = columns[2].minX - 2
        let textEnd = columns[3].minX - 2
        var result = text
        for start in lines.indices.dropFirst(header + 1) {
            guard let first = lines[start].first, first.minX < dateEnd,
                  let day = Int(first.text.trimmingCharacters(in: CharacterSet(charactersIn: "."))),
                  (1...31).contains(day) else { continue }
            var date: [String] = []
            for index in start..<min(start + 5, lines.count) {
                let row = lines[index]
                date += row.prefix { $0.minX < dateEnd }.map(\.text)
                guard date.count >= 3 else { continue }
                guard index > start, BalanceStatementText.isCompleteDateCell(date) else { break }
                let words = lines[start...index].flatMap { $0 }
                let type = words.filter { $0.minX >= dateEnd && $0.minX < typeEnd }
                let money = words.filter { $0.minX >= textEnd }
                guard let anchor = money.first, money.allSatisfy({ abs($0.midY - anchor.midY) <= 2 }),
                      BalanceStatementText.hasAmountAndBalance(money.map(\.text).joined(separator: " ")) else { break }
                // PDFKit vereinigt dicht stehende Textzeilen bisweilen zu
                // einer Zeile. Innerhalb der Beschreibung zuerst y beachten.
                var description = words.filter { $0.minX >= typeEnd && $0.minX < textEnd }
                func continuation(_ line: Int) -> Bool {
                    lines.indices.contains(line) && !result[line].isEmpty && lines[line].allSatisfy {
                        $0.minX >= typeEnd && $0.minX < textEnd && abs($0.midY - anchor.midY) <= 1.15 * anchor.height
                    }
                }
                // Bei einer zentrierten, dreizeiligen Beschreibung reichen
                // beide Außenzeilen über die zweizeilige Datumszelle hinaus.
                if continuation(start - 1), continuation(index + 1) {
                    description += lines[start - 1] + lines[index + 1]
                    result[start - 1] = ""
                    result[index + 1] = ""
                }
                description.sort { a, b in a.midY == b.midY ? a.minX < b.minX : a.midY < b.midY }
                result[start] = (date + (type + description + money).map(\.text)).joined(separator: " ")
                for line in (start + 1)...index { result[line] = "" }
                break
            }
        }
        return result
    }

    /// Auch ein korrekt erkannter Kopf kann enger gesetzt sein als die
    /// Buchungen. Bei zwei Datumsfeldern und Währungsangabe ist die Zeile
    /// dann eindeutiger als die x-Position. Kein anderer Abschnitt und
    /// keine bereits erkannte Buchung einer Seite dürfen dabei wegfallen.
    private static func pairedDateTable(
        _ lines: [String], pageByLine: [Int], segments: [Segment]
    ) throws -> BalanceStatementText.Projection? {
        guard segments.contains(where: { $0.header.compact }), segments.allSatisfy({
            !$0.stackedValueDate && BookingValueText.hasPairedDateHeading($0.header.names.joined(separator: " "))
        }), let projection = try BookingValueText.adjacentDates(lines) else { return nil }
        var counts: [Int: Int] = [:]
        for line in projection.firstLines {
            counts[pageByLine[line - 1], default: 0] += 1
        }
        for segment in segments {
            counts[segment.pageIndex, default: 0] -= segment.anchors.count
            guard counts[segment.pageIndex, default: 0] >= 0 else { return nil }
        }
        return projection
    }

    private static func extract(_ pages: [[Word]], reports: [StatementPage]) throws -> ExtractedStatement {
        var reports = reports
        var text: [String] = []
        var plainLines: [String] = []
        var pageByLine: [Int] = []
        var layout: [(page: Int, lines: [[Word]], text: [String])] = []
        for (pageIndex, pageWords) in pages.enumerated() {
            try Task.checkCancellation()
            guard !pageWords.isEmpty else { continue }
            let pageLines = lines(of: pageWords)
            let localLines = pageLines.map { $0.map(\.text).joined(separator: " ") }
            // Nur explizite Seitenverweise aus Kopf- oder Fußbereich werten.
            // Das PDF kann z. B. als „Seite 1 von 3“ einzeln verschickt sein.
            for line in localLines where line.utf8.count < 240 {
                let key = line.lowercased()
                guard key.contains("seite") || key.contains("page"),
                      let pagination = key.firstMatch(of: #/\b(?:seite|page)\s*:?\s*(\d{1,5})\s*(?:von|of|/)\s*(\d{1,5})\b/#),
                      let number = Int(pagination.1), let count = Int(pagination.2) else { continue }
                if count > pages.count || number != pageIndex + 1 || number > count {
                    reports[pageIndex].paginationMismatch = true
                }
            }
            text += localLines + stackedLines(pageLines)
            plainLines += alignedBalanceLines(pageLines, text: localLines)
            pageByLine += repeatElement(pageIndex, count: localLines.count)
            layout.append((pageIndex, pageLines, localLines))
            if localLines.prefix(10).contains(where: isNotesHeading) {
                reports[pageIndex].status = .notes
            }
        }
        // Bei getrennten Kontoabschnitten darf keine gemeinsame Tabelle
        // auf nur einem Zielkonto entstehen, auch wenn ihre Köpfe gleich sind.
        if ImportAccountMatcher.hasSeparateAccounts(plainLines) {
            throw ImportAccountMatcher.multipleAccountsError
        }
        // Eine vollständige Kontoübersicht kann auch bei verlorenen
        // Spaltenpositionen jede einzelne Richtung und beide Summen belegen.
        // Bei vorhandener, aber widersprüchlicher Übersicht nichts übergehen.
        let hasSummary = BalanceStatementText.hasSummary(in: plainLines)
        func projected(_ projection: BalanceStatementText.Projection) -> ExtractedStatement {
            for (index, line) in projection.firstLines.enumerated() {
                let page = pageByLine[line - 1]
                if reports[page].rowCount == 0 { reports[page].firstRow = index + 1 }
                reports[page].status = hasSummary ? .verifiedBalance : .inferred
                reports[page].rowCount += 1
            }
            return ExtractedStatement(rows: projection.rows, lines: text, pages: reports)
        }
        // Bei vollständigem, geprüftem Saldo entfallen die aufwendige
        // Spaltensuche und Datumserkennung in jeder einzelnen PDF-Zelle.
        if hasSummary, let balance = try BalanceStatementText.project(plainLines) {
            return projected(balance)
        }

        var lastHeader: Header?
        var anchorGaps: [Double] = []
        var pending: [Segment] = []
        var carriedSection: StatementSection?
        for (pageIndex, pageLines, localLines) in layout {
            try Task.checkCancellation()
            let pageWords = pages[pageIndex]
            let summaryWords = Set(pageLines.filter(isSummary).flatMap { $0.map(\.midY) })
            // Ein Abschnitt kann mitten in der Tabelle beginnen und auf
            // der Folgeseite auch ohne erneute Überschrift weiterlaufen.
            let headings = pageLines.indices.compactMap { index -> (y: Double, section: StatementSection)? in
                guard pageLines[index].count <= 5, let title = StatementSection(title: localLines[index]) else { return nil }
                return (pageLines[index][0].midY, title)
            }
            let headingLines = Set(headings.map(\.y))
            let previousSection = carriedSection
            if let last = headings.last { carriedSection = last.section }
            let explicit = headers(in: pageLines)
            let tol = lineTolerance(pageWords)
            var sections: [(Header, StatementPage.Status)] = explicit.map { ($0, .table) }
            let beforeHeader = pageWords.filter { $0.midY < (explicit.first?.y ?? .infinity) - tol }
            if let lastHeader, !beforeHeader.isEmpty {
                let continuation = Header(columns: lastHeader.columns, y: -.infinity, mapping: lastHeader.mapping,
                                          compact: lastHeader.compact)
                let anchors = anchorLines(in: beforeHeader, header: continuation)
                if !anchors.isEmpty, hasDateInDateColumn(beforeHeader, header: continuation, anchors: anchors) {
                    sections.insert((continuation, .continuation), at: 0)
                }
            }
            if sections.isEmpty, let inferred = inferredHeader(in: pageLines) {
                sections = [(inferred, .inferred)]
            }
            for (position, section) in sections.enumerated() {
                let (header, status) = section
                let nextHeader = position + 1 < sections.count ? sections[position + 1].0.y - tol : .infinity
                let sectionAtHeader = headings.last { $0.y < header.y }?.section ?? previousSection
                let stacked = pageLines.contains { line in
                    let dy = line[0].midY - header.y
                    return dy > tol && dy < 2.2 * line[0].height && line.count <= 2 &&
                        ["valuta", "wertstellung", "value date"].contains(CSVDetection.comparisonKey(line.map(\.text).joined(separator: " ")))
                }
                let stop = pageLines.first { line in
                    line[0].midY > header.y + tol && line[0].midY < nextHeader && isSectionEnd(line, header: header)
                }?.first?.midY ?? .infinity
                let end = min(nextHeader, stop - tol)
                let body = pageWords.filter {
                    $0.midY > header.y + tol && $0.midY < end && !summaryWords.contains($0.midY) && !headingLines.contains($0.midY)
                }
                let anchors = anchorLines(in: body, header: header, stacked: stacked)
                lastHeader = header
                guard !anchors.isEmpty else {
                    if sectionAtHeader == .pending && localLines.contains(where: { CSVDetection.comparisonKey($0).hasPrefix("no pending") }) {
                        if reports[pageIndex].rowCount == 0 { reports[pageIndex].status = .notes }
                    } else if status == .table { reports[pageIndex].lowConfidence = true }
                    continue
                }
                anchorGaps.append(contentsOf: zip(anchors.dropFirst(), anchors).map { $0 - $1 })
                var pendingRows = IndexSet()
                for (index, anchor) in anchors.enumerated() {
                    if (headings.last { $0.y < anchor }?.section ?? previousSection) == .pending {
                        pendingRows.insert(index)
                    }
                }
                pending.append(Segment(pageIndex: pageIndex, words: body, anchors: anchors,
                                       header: header, hasExplicitHeader: status == .table,
                                       pendingRows: pendingRows, stackedValueDate: stacked))
                reports[pageIndex].status = status
            }
        }
        if !hasSummary, let fallback = try pairedDateTable(plainLines, pageByLine: pageByLine, segments: pending)
            ?? BookingValueText.project(plainLines, allowFlatTables: pending.isEmpty) {
            return projected(fallback)
        }
        guard !pending.isEmpty else { throw PDFStatementError.noTable }
        let period = StatementPeriod.detect(in: text)
        var output = StatementGrid()

        // Eine Buchung reicht höchstens einen halben üblichen Zeilenabstand
        // nach oben und unten: Fußzeilen und Zwischentitel bleiben draußen.
        let sortedGaps = anchorGaps.sorted()
        let typicalGap = sortedGaps.isEmpty ? nil : sortedGaps[sortedGaps.count / 2]

        // Dokumentweite Ausrichtung bestimmen (eine Umsatztabelle wechselt nicht
        // zwischen Seiten von kopf-ausgerichtet auf zentriert):
        // Kopf-ausgerichtete Tabellen (z. B. Krypto-Kartenauszüge) haben
        // auf keiner Seite Textzeilen über dem ersten Anker (mit enger
        // Zeilentoleranz) UND tragen das Datum direkt auf derselben Zeile wie
        // den Betrag. Zentrierte Tabellen (z. B. Trade Republic mit zweizeiligem
        // Datum über/unter dem Betrag) nutzen die Mittelpunkte zwischen Ankern.
        let isTopAligned: Bool = {
            var totalAnchors = 0
            var anchorsWithDateOnSameLine = 0
            for page in pending where !page.anchors.isEmpty {
                let sameLineTol = lineTolerance(page.words)
                let firstAnchor = page.anchors[0]
                if page.hasExplicitHeader {
                    let hasTextAboveFirstAnchor = page.words.contains { word in
                        guard columnIndex(for: word, in: page.header.columns) != nil else { return false }
                        return word.midY < firstAnchor - sameLineTol
                    }
                    if hasTextAboveFirstAnchor { return false }
                }

                if let dateIndex = page.header.names.firstIndex(of: page.header.mapping.dateColumn) {
                    let dateWords = page.words.filter { columnIndex(for: $0, in: page.header.columns) == dateIndex }
                    for anchor in page.anchors {
                        totalAnchors += 1
                        if dateWords.contains(where: { abs($0.midY - anchor) <= sameLineTol }) {
                            anchorsWithDateOnSameLine += 1
                        }
                    }
                }
            }
            guard totalAnchors > 0 else { return false }
            return anchorsWithDateOnSameLine * 5 >= totalAnchors * 4
        }()

        for page in pending {
            try Task.checkCancellation()
            let table = page.header
            if reports[page.pageIndex].firstRow == 0 { reports[page.pageIndex].firstRow = output.count + 1 }
            if let activity = try cardActivity(page) {
                for row in activity.rows {
                    try output.append(row.cells, headers: activity.headers, mapping: table.mapping, pending: row.line.section == .pending)
                }
                reports[page.pageIndex].rowCount += activity.rows.count
                continue
            }
            reports[page.pageIndex].rowCount += page.anchors.count
            let amountColumnNames = Set(
                [page.header.mapping.amountColumn,
                 page.header.mapping.debitColumn,
                 page.header.mapping.creditColumn,
                 page.header.mapping.balanceColumn]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
            )
            let amountColumnIndices = Set(
                page.header.columns.indices.filter { amountColumnNames.contains(page.header.columns[$0].name) }
            )
            let sameLineTol = lineTolerance(page.words)
            let amountLineTolerance = max(sameLineTol, 0.6 * medianHeight(page.words))
            var previousDate: String?
            // In schmalen Datumsspalten liegt bei mehrzeiligem Text das
            // Kurzdatum oft oberhalb des Betrags. Nur bei einer lückenlosen,
            // positionsgetreuen Zuordnung alle Zeilen gemeinsam ausrichten.
            let shortDates: [String]? = {
                guard let dateIndex = table.names.firstIndex(of: table.mapping.dateColumn) else { return nil }
                let dates = page.words.filter {
                    isShortSlashDate($0.text) && columnIndex(for: $0, in: table.columns) == dateIndex
                }.sorted { $0.midY < $1.midY }
                guard dates.count == page.anchors.count, !dates.isEmpty else { return nil }
                var matched: [String] = []
                for (i, entry) in dates.enumerated() {
                    let distance = abs(entry.midY - page.anchors[i])
                    guard distance <= entry.height,
                          i == 0 || distance < abs(entry.midY - page.anchors[i - 1]),
                          i + 1 == dates.count || distance < abs(entry.midY - page.anchors[i + 1]),
                          let completed = period.complete(entry.text) else { return nil }
                    matched.append(completed)
                }
                return matched
            }()

            for (index, anchor) in page.anchors.enumerated() {
                let lower: Double
                let upper: Double
                if isTopAligned || page.stackedValueDate {
                    lower = anchor - sameLineTol
                    let fallbackSpan = typicalGap.map { $0 - sameLineTol } ?? (4 * medianHeight(page.words))
                    upper = index + 1 < page.anchors.count
                        ? page.anchors[index + 1] - sameLineTol
                        : anchor + fallbackSpan
                } else {
                    var bandLower = index > 0 ? (page.anchors[index - 1] + anchor) / 2 : -Double.infinity
                    var bandUpper = index + 1 < page.anchors.count ? (anchor + page.anchors[index + 1]) / 2 : Double.infinity
                    let reach = (typicalGap ?? 3 * medianHeight(page.words)) / 2 + 1
                    bandLower = max(bandLower, anchor - reach)
                    bandUpper = min(bandUpper, anchor + reach)
                    lower = bandLower
                    upper = bandUpper
                }

                var cellWords = [[Word]](repeating: [], count: table.columns.count)
                // Wörter bleiben in der Lesereihenfolge des Dokuments, bei
                // eng gesetzten Folgezeilen ist sie verlässlicher als die
                // Geometrie.
                for word in page.words where word.midY >= lower && word.midY < upper {
                    guard let column = columnIndex(for: word, in: page.header.columns) else { continue }
                    // In Betrags-/Saldospalten zählt nur die Ankerzeile selbst:
                    // Nebenangaben direkt darunter (z. B. Krypto-Gegenwert wie
                    // „10.887 liquidEUR" bei Kartenauszügen) dürfen nicht an den
                    // Fiat-Betrag geklebt werden.
                    if amountColumnIndices.contains(column), abs(word.midY - anchor) > amountLineTolerance {
                        continue
                    }
                    cellWords[column].append(word)
                }
                // Ausnahme Datum: „29 Apr." über „2025" steht klar getrennt
                // untereinander und wird von oben nach unten gelesen.
                if let dateIndex = table.names.firstIndex(of: table.mapping.dateColumn) {
                    let dates = lines(of: cellWords[dateIndex])
                    if let first = dates.first, CSVDateParser.isDate(first.map(\.text).joined(separator: " ")) {
                        cellWords[dateIndex] = first
                    } else if dates.count >= 2 && CSVDateParser.isDate(dates.prefix(2).flatMap { $0 }.map(\.text).joined(separator: " ")) {
                        cellWords[dateIndex] = dates.prefix(2).flatMap { $0 }
                    } else {
                        cellWords[dateIndex] = dates.flatMap { $0 }
                    }
                }
                // In Sammelaufträgen ragen Einzelbeträge aus Fortsetzungszeilen
                // bis in die Valutaspalte. Nur eine eindeutige Datumszeile
                // übernehmen. Mehrere Daten bleiben ein sichtbarer Zeilenfehler.
                if table.mapping.fallbackIsValueDate, let column = table.mapping.fallbackDateColumn,
                   let index = table.names.firstIndex(of: column) {
                    let candidates = lines(of: cellWords[index]).filter { CSVDateParser.isDate($0.map(\.text).joined(separator: " ")) }
                    if candidates.count == 1 { cellWords[index] = candidates[0] }
                }
                var cells = cellWords.map { withoutNullArtifact($0.map(\.text).joined(separator: " ")) }
                if let i = table.names.firstIndex(of: table.mapping.dateColumn) {
                    if let shortDates {
                        cells[i] = shortDates[index]
                    } else if let completed = period.complete(cells[i]) {
                        cells[i] = completed
                    } else if cells[i].isEmpty, let previousDate, period.allowsGroupedDays {
                        // Tagesgruppen sind bei einigen Auszügen explizit nur
                        // einmal beschriftet. Eine Übernahme bleibt prüfpflichtig.
                        cells[i] = previousDate
                        reports[page.pageIndex].lowConfidence = true
                    }
                    previousDate = CSVDateParser.isDate(cells[i]) ? cells[i] : nil
                }
                if let debit = table.mapping.debitColumn.flatMap(table.names.firstIndex(of:)),
                   let credit = table.mapping.creditColumn.flatMap(table.names.firstIndex(of:)) {
                    // Ein freistehendes Vorzeichen vor einer rechtsbündigen
                    // Zahl liegt geometrisch manchmal noch in der Nachbarspalte.
                    if ["+", "-", "−"].contains(cells[debit]), !cells[credit].isEmpty {
                        cells[credit] = cells[debit] + cells[credit]
                        cells[debit] = ""
                    }
                }
                try output.append(cells, headers: table.names, mapping: table.mapping, pending: page.pendingRows.contains(index))
            }
        }
        return ExtractedStatement(rows: output.rows, lines: text, pages: reports)
    }

    /// Manche Auszüge hängen ein leeres Feld als Wort „null" direkt an den
    /// Text („APOTHEKEnull"). Das gehört nicht zum Händlernamen.
    static func withoutNullArtifact(_ text: String) -> String {
        guard text.count > 4, text.hasSuffix("null"),
              let before = text.dropLast(4).last, !before.isWhitespace else { return text }
        return String(text.dropLast(4))
    }

    // MARK: - Zeilen und Überschrift

    private static func medianHeight(_ words: [Word]) -> Double {
        let heights = words.map(\.height).sorted()
        return heights.isEmpty ? 8 : heights[heights.count / 2]
    }

    private static func lineTolerance(_ words: [Word]) -> Double {
        // Eng genug, dass dicht gesetzte Folgezeilen getrennt bleiben.
        max(1.5, 0.2 * medianHeight(words))
    }

    private static func lines(of words: [Word], tolerance: Double? = nil) -> [[Word]] {
        let tolerance = tolerance ?? lineTolerance(words)
        var result: [[Word]] = []
        for word in words.sorted(by: { $0.midY < $1.midY }) {
            if let first = result.last?.first, word.midY - first.midY <= tolerance {
                result[result.count - 1].append(word)
            } else {
                result.append([word])
            }
        }
        return result.map { $0.sorted { $0.minX < $1.minX } }
    }

    /// Abschnittswechsel erfordern mindestens Datum und Betrag zusammen.
    /// Ein Buchungstext, der zufällig „Text“ lautet, ist keine Überschrift.
    private static func headers(in lines: [[Word]]) -> [Header] {
        var found: [Header] = []
        for line in lines where line.count >= 2 && !line.contains(where: { looksLikeAmount($0.text) }) {
            let joined = merged(line)
            for cells in [joined, line] {
                // Eng gesetzter Fließtext kann nach dem Zusammenfassen nur
                // noch eine Zelle haben, etwa „Wertstellung … Betrag“.
                guard cells.count >= 2 else { continue }
                let names = cells.map(\.text)
                guard Set(names).count == names.count,
                      var mapping = GenericCSVMapping.detect(in: CSVDocument(headers: names, records: [])) else { continue }
                // Ohne sichtbare Spaltenabstände muss der überwiegende Teil
                // einer längeren Zeile tatsächlich Feldnamen enthalten.
                if joined.count == 1, names.count > 6, mapping.usedNames.count * 2 < names.count { continue }
                if mapping.descriptionColumn == nil, mapping.merchantColumn == nil {
                    let other = names.filter { !mapping.usedNames.contains($0) }
                    if other.count == 1 { mapping.descriptionColumn = other.first }
                }
                var columns = cells.map { Column(name: $0.text, minX: $0.minX, maxX: $0.maxX) }
                // Ein unbeschrifteter Verwendungszweck zwischen Datum und
                // Betrag ist nur mit mehreren gleich ausgerichteten Zeilen
                // belegbar. Die Datumszelle selbst bleibt vollständig.
                if mapping.descriptionColumn == nil, mapping.merchantColumn == nil,
                   columns.first?.name == mapping.dateColumn, columns[1].name == mapping.amountColumn,
                   columns[1].minX - columns[0].maxX > 6 * line[0].height {
                    let starts = lines.lazy.filter { $0[0].midY > line[0].midY }.prefix(15).compactMap { row -> Double? in
                        guard row.count >= 3, abs(row[0].minX - columns[0].minX) < line[0].height,
                              CSVDateParser.isDate(row[0].text) || isShortSlashDate(row[0].text),
                              row[1].minX > row[0].maxX, row[1].minX < columns[1].minX - line[0].height * 3,
                              row[1].text.contains(where: \.isLetter) else { return nil }
                        return row[1].minX
                    }
                    if let first = starts.min(), starts.filter({ abs($0 - first) < line[0].height }).count >= 2 {
                        mapping.descriptionColumn = "Description"
                        columns.insert(Column(name: "Description", minX: first, maxX: first + line[0].height), at: 1)
                    }
                }
                // Ein einzeln gesetztes Wort kann mehr als ein normales
                // Leerzeichen Abstand haben. Fehlt selbst eine Zeilenhöhe
                // Platz zwischen allen Feldern, ist der Kopf eng gesetzt.
                let compact = zip(columns, columns.dropFirst()).allSatisfy { previous, next in
                    next.minX - previous.maxX <= line[0].height
                }
                found.append(Header(columns: columns, y: line[0].midY, mapping: mapping, compact: compact))
                break
            }
        }
        return found
    }

    /// Ohne lesbare Überschrift ist nur ein stabiles Raster mit Datum,
    /// Buchungstext und genau einer Geldspalte eindeutig. Keine Beträge aus
    /// frei fließendem Text oder einer Produkt-/Preisliste übernehmen.
    private static func inferredHeader(in lines: [[Word]]) -> Header? {
        var matches: [(date: Word, text: Word, amount: Word)] = []
        for line in lines {
            let cells = merged(line)
            guard cells.count >= 3, let first = cells.first, CSVDateParser.isDate(first.text),
                  let last = cells.last, CSVMoneyParser.parse(last.text) != nil,
                  last.text.contains(where: { "+-−.,€£$".contains($0) }),
                  !cells.dropFirst().dropLast().contains(where: { CSVMoneyParser.parse($0.text) != nil }),
                  !isSummary(line) else { continue }
            matches.append((first, cells[1], last))
        }
        guard let first = matches.first, matches.count >= 2 else { return nil }
        let tolerance = max(6, first.date.height * 1.6)
        guard matches.allSatisfy({ abs($0.date.minX - first.date.minX) <= tolerance &&
            min(abs($0.amount.minX - first.amount.minX), abs($0.amount.maxX - first.amount.maxX)) <= tolerance
        }) else { return nil }
        let start = first.date.midY - max(4, first.date.height)
        let columns = [Column(name: "Date", minX: first.date.minX, maxX: first.date.maxX),
                       Column(name: "Description", minX: first.text.minX, maxX: first.text.maxX),
                       Column(name: "Amount", minX: first.amount.minX, maxX: first.amount.maxX)]
        return Header(columns: columns, y: start, mapping: GenericCSVMapping(
            dateColumn: "Date", amountColumn: "Amount", descriptionColumn: "Description"))
    }

    /// Fasst mehrwortige Überschriften („Booking date") zu einer Zelle zusammen.
    private static func merged(_ line: [Word]) -> [Word] {
        var result: [Word] = []
        for word in line {
            if var last = result.last, word.minX - last.maxX < 0.45 * word.height {
                last.text += " " + word.text
                last.maxX = word.maxX
                result[result.count - 1] = last
            } else {
                result.append(word)
            }
        }
        return result
    }

    private static func isNotesHeading(_ text: String) -> Bool {
        let key = CSVDetection.comparisonKey(text)
        return ["hinweise zum kontoauszug", "informationen und hinweise", "wichtige hinweise", "important information",
                "terms and conditions", "important notices"].contains(key)
    }

    /// Beginnt eine Buchungszeile mit diesem Text der Datumsspalte?
    /// Vollständiges Datum in jeder Reihenfolge oder „15.10." ohne Jahr.
    private static func isRowDate(_ text: String) -> Bool {
        CSVDateParser.isDate(text) || StatementPeriod.shortDate(text) != nil
    }

    private static func isShortSlashDate(_ text: String) -> Bool {
        guard text.count <= 5, text.contains("/") else { return false }
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]) else { return false }
        return min(a, b) >= 1 && min(a, b) <= 12 && max(a, b) <= 31
    }

    /// Was in einer Summenzeile neben „Übertrag“ stehen darf.
    private static let carryOverWords: Set<String> = [
        "eur", "euro", "chf", "usd", "gbp", "s", "h", "d", "c", "dr", "cr", "soll", "haben",
        "auf", "aus", "von", "vom", "zu", "zum", "seite", "blatt", "vorseite", "folgeseite", "nr",
        "nachste", "nachstes", "neue", "neues", "letzte", "letztes", "vorherige", "vorheriges"
    ]

    private static func isSummary(_ line: [Word]) -> Bool {
        var words = line
        if let first = words.first, CSVDateParser.isDate(first.text) {
            words.removeFirst()
            // „Übertrag Sparkonto“ mit Datum ist eine Umbuchung. Summenzeile
            // ist „Übertrag“ nur, wenn sonst nichts als Betrag oder Seite folgt.
            let tokens = CSVDetection.comparisonKey(words.map(\.text).joined(separator: " ")).split(separator: " ")
            if let first = tokens.first, ["ubertrag", "gesamtbetrag"].contains(first),
               tokens.dropFirst().contains(where: { $0.contains(where: \.isLetter) && !carryOverWords.contains(String($0)) }) {
                return false
            }
        }
        let key = CSVDetection.comparisonKey(words.prefix(6).map(\.text).joined(separator: " "))
        return ["saldovortrag", "kontostand am", "kontostand in", "anfangssaldo", "endsaldo", "alter saldo", "neuer saldo",
                "ubertrag", "seitenubertrag", "zwischensumme", "summe soll", "summe haben", "gesamtbetrag",
                "verfugbarer betrag", "dispokredit", "dispositionskredit", "closing balance", "opening balance",
                "starting balance", "ending balance", "balance brought forward", "balance carried forward",
                "balance forward", "previous balance", "new balance", "total deposits", "total withdrawals",
                "totals", "total money", "total debits", "total credits", "page total"].contains {
            key == $0 || key.hasPrefix($0 + " ")
        }
    }

    private static func isSectionEnd(_ line: [Word], header: Header) -> Bool {
        guard line.count < 22, let first = line.first else { return false }
        let key = CSVDetection.comparisonKey(line.prefix(5).map(\.text).joined(separator: " "))
        func starts(with keywords: [String]) -> Bool {
            keywords.contains { key == $0 || key.hasPrefix($0 + " ") }
        }
        if starts(with: ["neuer saldo", "schluss saldo", "endsaldo", "closing balance", "ending balance",
                         "barmittelubersicht", "deposit insurance", "filialnummer",
                         "hinweise zum kontoauszug", "summary by check number", "total deposits and"]) { return true }
        guard starts(with: ["zinsabschluss", "abschluss fur zeitraum", "rechnungsabschluss", "zinsen fur",
                            "kontoabschluss"]) else { return false }
        // Diese Wörter stehen auch im Text einer Buchung („Zinsen für das
        // 3. Quartal“ unter der Zeile). Dessen Folgezeilen beginnen in der
        // Textspalte, der Abschlussteil weiter links.
        guard let column = columnIndex(for: first, in: header.columns), column > 0 else { return true }
        return header.columns[column].name != header.mapping.descriptionColumn
    }

    /// Auch ein kaputter oder leerer Betrag bleibt als Datensatz erhalten,
    /// wenn in der Datumsspalte eine vollständige Buchungszeile beginnt.
    private static func anchorLines(in body: [Word], header: Header, stacked: Bool = false) -> [Double] {
        let money = [header.mapping.amountColumn, header.mapping.debitColumn, header.mapping.creditColumn]
        let amountColumns = Set(header.columns.indices.filter { money.contains(header.columns[$0].name) })
        let dateColumn = header.names.firstIndex(of: header.mapping.dateColumn)
        var anchors: [Double] = []
        var datesWithoutAmount: [Double] = []
        let height = medianHeight(body)
        for line in lines(of: body) {
            var date: [String] = []
            var fields: [Int: [Word]] = [:]
            for word in line {
                guard let column = columnIndex(for: word, in: header.columns) else { continue }
                if column == dateColumn { date.append(word.text) }
                if amountColumns.contains(column) { fields[column, default: []].append(word) }
            }
            let dateText = date.joined(separator: " ")
            let dated = isRowDate(dateText)
            guard dated || !fields.isEmpty else { continue }
            let monetary = fields.values.first { words in
                let raw = words.map(\.text).joined(separator: " ")
                return words.contains { looksLikeAmount($0.text) } &&
                    !raw.uppercased().contains("USDC") && !raw.uppercased().contains("USDT") &&
                    CSVMoneyParser.parse(raw) != nil
            }
            if let y = monetary?.first?.midY {
                anchors.append(y)
            } else if dated {
                if fields.isEmpty {
                    datesWithoutAmount.append(line[0].midY)
                } else {
                    anchors.append(line[0].midY)
                }
            }
        }
        for y in datesWithoutAmount {
            let close = anchors.contains { abs($0 - y) < 0.7 * height }
            let valueDate = stacked && anchors.contains { y > $0 && y - $0 < height * 2.1 }
            if !close && !valueDate { anchors.append(y) }
        }
        return anchors.sorted()
    }

    /// Setzt sich die Tabelle ohne neue Überschrift fort? Es gelten dieselben
    /// Datumsformen wie für die Buchungszeilen selbst. „15.10." und „10/15"
    /// zählen nur neben einem Betrag, denn so sehen auch nummerierte Absätze
    /// und Seitenzahlen aus.
    private static func hasDateInDateColumn(_ body: [Word], header: Header, anchors: [Double]) -> Bool {
        guard let dateColumnIndex = header.names.firstIndex(of: header.mapping.dateColumn) else {
            return false
        }
        let height = medianHeight(body)
        let dateEntries: [(y: Double, first: String, text: String, hasAmount: Bool)] = lines(of: body).compactMap { line in
            let dateWords = line.filter { columnIndex(for: $0, in: header.columns) == dateColumnIndex }
            guard let first = dateWords.first else { return nil }
            let text = dateWords.map(\.text).joined(separator: " ")
            return (first.midY, first.text, text, line.contains { looksLikeAmount($0.text) })
        }
        // Buchungstag und Wertstellung können beide in dieser Spalte liegen
        // („15.10. 16.10."): Dann belegt schon das erste Wort die Zeile.
        if dateEntries.contains(where: { entry in
            CSVDateParser.isDate(entry.text) || CSVDateParser.isDate(entry.first)
                || (entry.hasAmount && (isRowDate(entry.text) || isRowDate(entry.first)))
                || (isShortSlashDate(entry.first) && anchors.contains { abs($0 - entry.y) <= height })
        }) {
            return true
        }
        // Zweizeilige Datumsangaben („10 Okt." / „2026") auf Folgeseiten zulassen.
        let maxPairGap = 3.0 * height
        for pair in zip(dateEntries, dateEntries.dropFirst()) {
            guard pair.1.y - pair.0.y <= maxPairGap else { continue }
            if CSVDateParser.isDate("\(pair.0.text) \(pair.1.text)") {
                return true
            }
        }
        return false
    }

    /// Ein Geldbetrag mit zwei Nachkommastellen („1.234,56", „-12.50", „8,04€", „(120.50)").
    /// Seitenzahlen, Registernummern und Stückzahlen in der Fußzeile sind
    /// keine Buchungen.
    static func looksLikeAmount(_ text: String) -> Bool {
        let digitsAndMarks = text.filter { $0.isNumber || ".,'’".contains($0) }
        guard digitsAndMarks.count >= 3,
              text.allSatisfy({ $0.isNumber || ".,'’+-−€$£()".contains($0) }) else { return false }
        let decimals = digitsAndMarks.suffix(3)
        return (decimals.first == "," || decimals.first == ".") && decimals.dropFirst().allSatisfy(\.isNumber)
    }

    private static func overlap(_ word: Word, _ column: Column) -> Double {
        min(word.maxX, column.maxX) - max(word.minX, column.minX)
    }

    /// Spalte eines Wortes: die Überschrift, unter der es steht (auch
    /// rechtsbündige Zahlen); sonst die nächste Überschrift links davon
    /// (linksbündiger Text, der breiter ist als seine Überschrift).
    private static func columnIndex(for word: Word, in columns: [Column]) -> Int? {
        let overlapping = columns.indices
            .map { ($0, overlap(word, columns[$0])) }
            .filter { $0.1 > 1 }
        if let best = overlapping.max(by: { $0.1 < $1.1 }) {
            return best.0
        }
        return columns.indices.last { columns[$0].minX <= word.minX + 2 }
    }
}
