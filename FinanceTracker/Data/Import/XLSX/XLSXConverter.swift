import Foundation

enum XLSXConverterError: Error, Equatable {
    case fileTooLarge(size: Int)
    case missingWorksheet
    case malformedXML
}

enum XLSXConverter {
    static let zipMagic: [UInt8] = [0x50, 0x4B, 0x03, 0x04]

    static func isZipArchive(_ data: Data) -> Bool {
        data.count > 4 && Array(data.prefix(4)) == zipMagic
    }

    /// - Parameter roundsNumbers: `false` liefert die Zahlen, wie sie in der
    ///   Datei stehen, samt dem Rest der binären Speicherung.
    static func csvText(from xlsxData: Data, roundsNumbers: Bool = true) throws -> String {
        guard xlsxData.count <= ImportLimits.maxFileSizeBytes else {
            throw XLSXConverterError.fileTooLarge(size: xlsxData.count)
        }

        let archive = try ZipArchiveReader(data: xlsxData)

        let sharedStrings = try loadSharedStrings(in: archive)
        let workbook = try loadWorkbook(in: archive)
        var numberFormats = try loadNumberFormats(in: archive, uses1904Dates: workbook.uses1904Dates)
        numberFormats.roundsNumbers = roundsNumbers

        var expandedTotal = 0
        for name in ["xl/workbook.xml", "xl/_rels/workbook.xml.rels", "xl/sharedStrings.xml", "xl/styles.xml", workbook.worksheetPath] {
            expandedTotal += archive.uncompressedSize(ofEntry: name) ?? 0
        }
        guard expandedTotal <= ImportLimits.maxTotalExpandedBytes else {
            throw ZipArchiveError.totalExpandedSizeExceeded(limit: ImportLimits.maxTotalExpandedBytes)
        }

        let sheetData = try archive.extractEntry(workbook.worksheetPath)
        let rows = try WorksheetRowParser(sharedStrings: sharedStrings, numberFormats: numberFormats).parse(sheetData)

        guard let headerRowIndex = rows.firstIndex(where: { $0.nonEmptyCellCount >= 3 }) else {
            throw XLSXConverterError.missingWorksheet
        }

        var lines: [String] = []
        for row in rows[headerRowIndex...] {
            lines.append(row.cells.map(Self.quote).joined(separator: ","))
        }
        return lines.joined(separator: "\n")
    }

    static func quote(_ field: String) -> String {
        if field.contains(",") || field.contains("\"") || field.contains("\n") || field.contains("\r") {
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return field
    }

    /// Ohne Datei gibt es keine geteilten Texte; eine vorhandene, aber
    /// unlesbare Datei ist ein Fehler (sonst fehlten Händlernamen still).
    private static func loadSharedStrings(in archive: ZipArchiveReader) throws -> [String] {
        guard archive.containsEntry(named: "xl/sharedStrings.xml") else { return [] }
        let data = try archive.extractEntry("xl/sharedStrings.xml")
        return try SharedStringsParser().parse(data)
    }

    /// Ohne Formate sind alle Zahlen Zahlen; eine unlesbare Datei ist wie
    /// oben ein Fehler (sonst blieben Datumszellen still Tageszahlen).
    private static func loadNumberFormats(in archive: ZipArchiveReader, uses1904Dates: Bool) throws -> XLSXNumberFormats {
        guard archive.containsEntry(named: "xl/styles.xml") else { return XLSXNumberFormats() }
        let data = try archive.extractEntry("xl/styles.xml")
        return try XLSXNumberFormats(cellFormats: StylesParser().parse(data), uses1904Dates: uses1904Dates)
    }

    private static func loadWorkbook(in archive: ZipArchiveReader) throws -> (worksheetPath: String, uses1904Dates: Bool) {
        guard let workbookData = try? archive.extractEntry("xl/workbook.xml"),
              let relsData = try? archive.extractEntry("xl/_rels/workbook.xml.rels") else {
            throw XLSXConverterError.missingWorksheet
        }

        let workbook = try WorkbookSheetsParser().parse(workbookData)
        guard let relationshipID = workbook.firstSheetRelationshipID else {
            throw XLSXConverterError.missingWorksheet
        }

        let relationships = try WorkbookRelationshipsParser().parse(relsData)
        guard let target = relationships[relationshipID] else {
            throw XLSXConverterError.missingWorksheet
        }

        let path = target.hasPrefix("/") ? String(target.dropFirst()) : "xl/" + target
        return (path, workbook.uses1904Dates)
    }
}

private final class SharedStringsParser: NSObject, XMLParserDelegate {
    private var strings: [String] = []
    private var currentItem = ""
    private var isInsideTextElement = false
    private var isInsidePhoneticText = false
    private var textBuffer = ""

    func parse(_ data: Data) throws -> [String] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse() else { throw XLSXConverterError.malformedXML }
        return strings
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        switch elementName {
        case "si":
            currentItem.removeAll(keepingCapacity: true)
        case "rPh":
            isInsidePhoneticText = true
        case "t":
            isInsideTextElement = !isInsidePhoneticText
            textBuffer.removeAll(keepingCapacity: true)
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if isInsideTextElement {
            textBuffer += string
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        switch elementName {
        case "t":
            currentItem += textBuffer
            isInsideTextElement = false
        case "rPh":
            isInsidePhoneticText = false
        case "si":
            strings.append(currentItem)
        default:
            break
        }
    }
}

private final class WorkbookSheetsParser: NSObject, XMLParserDelegate {
    private var firstSheetRelationshipID: String?
    private var uses1904Dates = false

    func parse(_ data: Data) throws -> (firstSheetRelationshipID: String?, uses1904Dates: Bool) {
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse() else { throw XLSXConverterError.malformedXML }
        return (firstSheetRelationshipID, uses1904Dates)
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if elementName == "sheet", firstSheetRelationshipID == nil {
            firstSheetRelationshipID = attributeDict["r:id"] ?? attributeDict["id"]
        } else if elementName == "workbookPr" {
            uses1904Dates = ["1", "true"].contains(attributeDict["date1904"])
        }
    }
}

private final class WorkbookRelationshipsParser: NSObject, XMLParserDelegate {
    private var relationships: [String: String] = [:]

    func parse(_ data: Data) throws -> [String: String] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse() else { throw XLSXConverterError.malformedXML }
        return relationships
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if elementName == "Relationship",
           let id = attributeDict["Id"],
           let target = attributeDict["Target"] {
            relationships[id] = target
        }
    }
}

/// Zahlenformat jeder Zellvorlage (`cellXfs`), auf die Zellen mit `s` zeigen.
private final class StylesParser: NSObject, XMLParserDelegate {
    private var customCodes: [Int: String] = [:]
    private var formatIDs: [Int] = []
    /// `numFmt` und `xf` kommen auch in anderen Abschnitten vor.
    private var section = ""

    func parse(_ data: Data) throws -> [XLSXNumberFormats.Kind] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse() else { throw XLSXConverterError.malformedXML }
        return formatIDs.map { id in
            customCodes[id].map(XLSXNumberFormats.Kind.init(code:)) ?? XLSXNumberFormats.Kind(builtInID: id)
        }
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        switch elementName {
        case "numFmts", "cellXfs":
            section = elementName
        case "numFmt" where section == "numFmts":
            if let id = attributeDict["numFmtId"].flatMap(Int.init), let code = attributeDict["formatCode"] {
                customCodes[id] = code
            }
        case "xf" where section == "cellXfs":
            formatIDs.append(attributeDict["numFmtId"].flatMap(Int.init) ?? 0)
        default:
            break
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if elementName == section { section = "" }
    }
}

final class WorksheetRowParser: NSObject, XMLParserDelegate {
    struct ParsedRow {
        let cells: [String]
        var nonEmptyCellCount: Int { cells.filter { !$0.isEmpty }.count }
    }

    private let sharedStrings: [String]
    private let numberFormats: XLSXNumberFormats
    private(set) var rows: [ParsedRow] = []

    private var rowCells: [Int: String] = [:]
    private var currentColumnIndex = -1
    private var currentType = ""
    private var currentStyle = 0
    private var valueBuffer = ""
    private var isInValueElement = false
    private var isInsidePhoneticText = false

    init(sharedStrings: [String], numberFormats: XLSXNumberFormats = XLSXNumberFormats()) {
        self.sharedStrings = sharedStrings
        self.numberFormats = numberFormats
    }

    func parse(_ data: Data) throws -> [ParsedRow] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse() else { throw XLSXConverterError.malformedXML }
        return rows
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        switch elementName {
        case "row":
            rowCells.removeAll(keepingCapacity: true)
            currentColumnIndex = -1
        case "c":
            // Ohne Zellbezug steht die Zelle rechts neben der vorigen.
            currentColumnIndex = attributeDict["r"].map(Self.columnIndex) ?? currentColumnIndex + 1
            guard (0..<Self.maxColumns).contains(currentColumnIndex) else { return parser.abortParsing() }
            currentType = attributeDict["t"] ?? "n"
            currentStyle = attributeDict["s"].flatMap(Int.init) ?? 0
            valueBuffer.removeAll(keepingCapacity: true)
        case "rPh":
            isInsidePhoneticText = true
        case "v", "t":
            // Ein Text kann aus mehreren Abschnitten bestehen: anhängen.
            isInValueElement = !isInsidePhoneticText
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if isInValueElement {
            valueBuffer += string
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        switch elementName {
        case "v", "t":
            isInValueElement = false
        case "rPh":
            isInsidePhoneticText = false
        case "c":
            finalizeCell()
        case "row":
            finalizeRow()
        default:
            break
        }
    }

    private func finalizeCell() {
        let resolved: String
        switch currentType {
        case "s":
            let index = Int(valueBuffer.trimmingCharacters(in: .whitespaces)) ?? -1
            resolved = index >= 0 && index < sharedStrings.count ? sharedStrings[index] : ""
        case "n":
            resolved = numberFormats.text(forNumber: valueBuffer, style: currentStyle)
        default:
            resolved = valueBuffer
        }
        rowCells[currentColumnIndex] = resolved
    }

    private func finalizeRow() {
        guard !rowCells.isEmpty else { return }
        let maxIndex = rowCells.keys.max() ?? 0
        var cells: [String] = []
        cells.reserveCapacity(maxIndex + 1)
        for index in 0...maxIndex {
            cells.append(rowCells[index] ?? "")
        }
        rows.append(ParsedRow(cells: cells))
    }

    /// Spalten eines Tabellenblatts laut Format (bis „XFD").
    private static let maxColumns = 16_384

    /// „C7" → 2; -1 ohne Spaltenbuchstaben.
    private static func columnIndex(forReference reference: String) -> Int {
        var index = 0
        for scalar in reference.unicodeScalars.prefix(4) where scalar.value >= 65 && scalar.value <= 90 {
            index = index * 26 + Int(scalar.value - 64)
        }
        return index - 1
    }
}
