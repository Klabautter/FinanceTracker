import Foundation

extension GenericCSVMapping {
    /// Semantische Felder bleiben auch bei umbenannten oder umgestellten
    /// Spalten derselben PDF-Datei zusammen.
    var roles: [(column: String, role: String)] {
        let pairs: [(String?, String)] = [
            (dateColumn, "Date"), (amountColumn, "Amount"), (controlAmountColumn, "Amount"), (debitColumn, "Debit"), (creditColumn, "Credit"),
            (descriptionColumn, "Description"), (merchantColumn, "Merchant"), (currencyColumn, "Currency"),
            (statusColumn, "Status"), (signColumn, "Debit Credit Indicator"),
            (externalIDColumn, externalIDColumn.map { Self.referenceHeaders.contains(CSVDetection.comparisonKey($0)) } == true ? "Reference" : "Transaction ID"),
            (typeColumn, "Type"), (balanceColumn, "Balance"), (timeColumn, "Time"),
            (fallbackDateColumn, fallbackIsValueDate ? "Value Date" : "Started Date"),
            (feeColumn, "Fee"), (feeCurrencyColumn, "Fee Currency"), (originalAmountColumn, "Original Amount"),
            (originalCurrencyColumn, "Original Currency"), (cashbackColumn, "Cashback"),
            (cashbackCurrencyColumn, "Cashback Currency"), (merchantCategoryColumn, "Merchant Category"),
            (cryptoAssetColumn, "Crypto Asset"), (cryptoAmountColumn, "Crypto Amount")
        ]
        return pairs.compactMap { name, role in
            guard let name, !name.isEmpty else { return nil }
            return (name, role)
        }
    }

    var usedNames: Set<String> { Set(roles.map(\.column)) }
}

struct StatementGrid {
    private var names: [String] = []
    private var records: [[String]] = []
    private var previousHeaders: [String] = []
    private var indices: [(source: Int, destination: Int, code: String?)] = []
    var count: Int { records.count }
    var rows: [[String]] { [names] + records }

    mutating func append(_ cells: [String], headers: [String], mapping: GenericCSVMapping, pending: Bool) throws {
        let hadStatus = names.contains("Status")
        if previousHeaders != headers {
            previousHeaders = headers
            indices = []
            let roles = Dictionary(mapping.roles.map { ($0.column, $0.role) }, uniquingKeysWith: { first, _ in first })
            for (index, column) in headers.enumerated() {
                let name = roles[column] ?? column
                let isMoney = ["Amount", "Debit", "Credit"].contains(name)
                let code = isMoney ? CSVMoneyParser.statedCurrency(in: column)?.rawValue : nil
                let symbolOnly = column.contains("$") && CSVMoneyParser.statedCurrency(in: column.replacingOccurrences(of: "$", with: "")) == nil
                    && !column.uppercased().contains("US$")
                let destination = names.firstIndex(of: name) ?? names.count
                if destination == names.count { names.append(name) }
                indices.append((index, destination, symbolOnly && code == "USD" ? "$" : code))
            }
        }
        if pending && !names.contains("Status") { names.append("Status") }
        if !hadStatus, let status = names.firstIndex(of: "Status") {
            for i in records.indices {
                while records[i].count <= status { records[i].append("") }
                records[i][status] = "booked"
            }
        }
        var record = Array(repeating: "", count: names.count)
        if let status = names.firstIndex(of: "Status"), mapping.statusColumn == nil {
            record[status] = pending ? "pending" : "booked"
        }
        for (index, destination, code) in indices {
            let raw = cells[index]
            record[destination] = raw.isEmpty ? "" : raw + (code.map { " " + $0 } ?? "")
        }
        if pending, let status = names.firstIndex(of: "Status"),
           GenericCSVProvider.status(from: record[status]) != .pending {
            throw ImportError.unsupportedFormat(reason: String(localized: "Der Buchungsstatus widerspricht dem Abschnitt für Vormerkungen."))
        }
        records.append(record)
    }
}

/// Eine Jahreszahl wird nur bei genau einem genannten Auszugsmonat und
/// passendem Buchungsmonat ergänzt. Kein Rückgriff auf das aktuelle Jahr.
struct StatementPeriod {
    private var months = Set<Int>()
    private var usDates = false
    var allowsGroupedDays = false

    static func detect(in lines: [String]) -> Self {
        var period = StatementPeriod()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        for line in lines where line.count < 170 {
            let key = CSVDetection.comparisonKey(line)
            let tokens = key.split(separator: " ")
            guard tokens.count >= 2 else { continue }
            if key.hasPrefix("from "), let separator = key.range(of: " to "),
               let start = CSVDateParser.parse(String(key.dropFirst(5)[..<separator.lowerBound])),
               let end = CSVDateParser.parse(String(key[separator.upperBound...])) {
                period.addMonths(from: start, to: end, calendar: calendar)
                period.allowsGroupedDays = true
                continue
            }
            if key.contains("statement for") || key.contains("statement period") || key.contains("statement dates") {
                let dates = line.split(whereSeparator: \.isWhitespace).map(String.init).filter {
                    $0.split(separator: "/").count == 3
                }
                // Ein eindeutig geschriebenes Ausstellungsdatum kann die
                // Reihenfolge zweier mehrdeutiger Periodengrenzen klären.
                let issued = lines.filter { $0.lowercased().hasPrefix("statement date:") }
                    .compactMap { $0.split(whereSeparator: \.isWhitespace).last.map(String.init) }
                let order = CSVDateParser.order(in: dates + issued)
                if dates.count == 2, !order.conflict, order.monthFirst || order.dayFirst,
                   let start = CSVDateParser.parse(dates[0], monthFirst: order.monthFirst),
                   let end = CSVDateParser.parse(dates[1], monthFirst: order.monthFirst) {
                    period.usDates = order.monthFirst
                    period.addMonths(from: start, to: end, calendar: calendar)
                }
                continue
            }
            guard tokens.count == 2 || key.contains("kontoauszug") || key.contains("statement") || key.contains("auszugsmonat")
            else { continue }
            for (m, y) in zip(tokens, tokens.dropFirst()) {
                guard y.count == 4, let year = Int(y), (1900...2200).contains(year) else { continue }
                if let month = Int(m), (1...12).contains(month), !line.contains("/") || tokens.count <= 4 {
                    period.months.insert(year * 100 + month)
                } else if let date = CSVDateParser.parse("1 \(m) \(year)") {
                    period.months.insert(year * 100 + calendar.component(.month, from: date))
                }
            }
        }
        return period
    }

    private mutating func addMonths(from start: Date, to end: Date, calendar: Calendar) {
        guard start <= end, let distance = calendar.dateComponents([.month], from: start, to: end).month, distance < 12 else { return }
        var cursor = calendar.dateInterval(of: .month, for: start)?.start ?? start
        while cursor <= end {
            months.insert(calendar.component(.year, from: cursor) * 100 + calendar.component(.month, from: cursor))
            guard let next = calendar.date(byAdding: .month, value: 1, to: cursor) else { return }
            cursor = next
        }
    }

    static func shortDate(_ raw: String) -> (day: Int, month: Int)? {
        guard (3...6).contains(raw.count), raw.contains("."), raw.allSatisfy({ $0.isNumber || $0 == "." }) else { return nil }
        let parts = raw.split(separator: ".")
        guard parts.count == 2, let day = Int(parts[0]), let month = Int(parts[1]),
              (1...31).contains(day), (1...12).contains(month) else { return nil }
        return (day, month)
    }

    func complete(_ date: String) -> String? {
        guard !months.isEmpty, !date.isEmpty, date.count <= 12 else { return nil }
        let slash = date.split(separator: "/")
        let parts = date.split(separator: " ")
        let short = Self.shortDate(date)
        guard short != nil || slash.count == 2 || (parts.count == 2 && parts[1].first?.isLetter == true) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        var results = Set<String>()
        for key in months {
            let year = key / 100
            let month = key % 100
            if let short, month == short.month {
                results.insert("\(short.day).\(month).\(year)")
            } else if slash.count == 2, let a = Int(slash[0]), let b = Int(slash[1]), month == (usDates ? a : b) {
                results.insert("\(usDates ? b : a).\(month).\(year)")
            } else if let full = CSVDateParser.parse("\(date) \(year)"), calendar.component(.month, from: full) == month {
                results.insert("\(date) \(year)")
            }
        }
        return results.count == 1 ? results.first : nil
    }
}
