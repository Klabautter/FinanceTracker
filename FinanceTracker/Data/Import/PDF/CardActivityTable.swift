import Foundation

/// Mehrzeilige Karten- und Kontoumsätze. In derselben Spalte können eine
/// Buchung, ihr Gegenwert in Einheiten oder die Gegenseite eines Tauschs stehen.
enum CardActivityTable {
    struct Line {
        let date: String
        let description: String
        let amount: String
        let reference: String
        /// Nur die Ankerzeilen der Tabelle haben einen Buchungsstatus.
        let section: StatementSection?

        var isDetail: Bool { date.isEmpty && reference.isEmpty }
        var isOriginal: Bool { description.lowercased().hasPrefix("original:") }
        var isLocation: Bool {
            description.lowercased().hasPrefix("location:") || description.localizedCaseInsensitiveContains("card ending")
        }
    }

    struct Row {
        let line: Line
        var details: [String] = []
        var originalAmount = ""
        var originalCurrency = ""
        var card = false
        var units: Units?

        var cells: [String] {
            let type: String
            if card, line.amount.hasPrefix("+") {
                type = "Card refund"
            } else if card, let signed = CSVMoneyParser.parse(line.amount), signed < 0 {
                type = "Card purchase"
            } else {
                switch CSVDetection.comparisonKey(line.description) {
                case "swap", "top up", "topup", "cashback claim": type = "Internal transfer"
                case "cashback": type = "Cashback"
                default: type = ""
                }
            }
            return [line.date, ([line.description] + details).joined(separator: " "), line.amount,
                    line.reference, type, originalAmount, originalCurrency, units?.amount ?? "", units?.asset ?? ""]
        }
    }

    struct Units {
        let amount: String
        let asset: String

        init?(_ fields: ArraySlice<Substring>) {
            guard fields.count == 2, let quantity = fields.first, quantity.first?.isNumber == true,
                  CSVMoneyParser.parse(String(quantity)) != nil, let symbol = fields.last,
                  symbol.first?.isLetter == true, symbol.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
            amount = String(quantity)
            asset = String(symbol)
        }
    }

    static let extraColumns = ["Type", "Original Amount", "Original Currency", "Crypto Amount", "Crypto Asset"]

    static func rows(_ lines: [Line], currency: CurrencyCode) throws -> [Row]? {
        let tokenActivities = ["top up", "topup", "cashback", "cashback claim"]
        guard lines.indices.contains(where: { index in
            let line = lines[index]
            guard line.isDetail else { return false }
            if line.isLocation || line.isOriginal { return true }
            guard index > 0, lines[index - 1].section != nil else { return false }
            let title = CSVDetection.comparisonKey(lines[index - 1].description)
            return title == "swap" || (tokenActivities.contains(title) && !line.amount.isEmpty)
        }) else { return nil }
        var rows: [Row] = []
        for line in lines {
            if line.isDetail, let index = rows.indices.last {
                let previous = rows[index].line
                let activity = CSVDetection.comparisonKey(previous.description)
                if line.isOriginal {
                    let original = line.description.dropFirst("original:".count).prefix { $0 != "(" }
                    let values = original.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                    guard values.count == 2, rows[index].originalCurrency.isEmpty else {
                        throw ImportError.unsupportedFormat(reason: String(localized: "Der Originalbetrag der Kartenzahlung ist unvollständig oder mehrfach angegeben."))
                    }
                    rows[index].originalCurrency = String(values[0])
                    rows[index].originalAmount = values[1].trimmingCharacters(in: .whitespaces)
                }
                if line.isLocation || line.isOriginal {
                    rows[index].card = rows[index].card || line.isLocation
                    rows[index].details.append(line.description)
                    if line.amount.isEmpty { continue }
                } else if activity == "swap", !rows[index].card, !line.description.isEmpty {
                    let fields = line.description.split(whereSeparator: \.isWhitespace)
                    guard rows[index].units == nil, fields.count == 5,
                          ["to", "→", "->", "in"].contains(fields[2].lowercased()),
                          let sold = Units(fields.prefix(2)), let bought = Units(fields.suffix(2)),
                          let outflow = CSVMoneyParser.parse(previous.amount), outflow < 0,
                          line.amount.hasPrefix("+"), let inflow = CSVMoneyParser.parse(line.amount), inflow > 0 else {
                        throw ImportError.unsupportedFormat(reason: String(localized: "Der Tausch enthält keinen eindeutigen Abgang und Zugang. Bitte prüfe beide Beträge."))
                    }
                    // Die beiden ausgewiesenen Fiat-Beträge können abweichen.
                    // Die Gegenseite niemals durch Negieren des Abgangs erzeugen.
                    rows[index].units = sold
                    rows[index].details.append(line.description)
                    let incoming = Line(date: previous.date, description: previous.description, amount: line.amount,
                                        reference: previous.reference.isEmpty ? "" : previous.reference + "-credit",
                                        section: previous.section)
                    rows.append(Row(line: incoming, details: [line.description], units: bought))
                    continue
                }
                if !line.amount.isEmpty, line.isLocation || line.isOriginal || tokenActivities.contains(activity)
                    || (rows[index].card && line.description.isEmpty) {
                    guard let units = Units(line.amount.split(whereSeparator: \.isWhitespace)[...]) else {
                        throw invalidCountervalue
                    }
                    // Einige Foundation-Versionen führen auch USDC als
                    // Währung. Es ist hier eine Tokenmenge, kein USD-Betrag.
                    if units.asset.count == 3, let code = CSVMoneyParser.columnCurrency(units.asset) {
                        guard code == currency, let booked = CSVMoneyParser.parse(previous.amount),
                              CSVMoneyParser.parse(units.amount) == abs(booked) else { throw invalidCountervalue }
                    } else {
                        guard rows[index].units == nil else { throw invalidCountervalue }
                        rows[index].units = units
                    }
                    continue
                }
            }
            // Ungeklärte Beträge ohne Datum bleiben als Zeilenfehler sichtbar.
            if line.section != nil || (line.date.isEmpty && !line.amount.isEmpty && !line.reference.isEmpty) {
                rows.append(Row(line: line))
            }
        }
        return rows
    }

    private static var invalidCountervalue: ImportError {
        .unsupportedFormat(reason: String(localized: "Der Gegenwert passt nicht eindeutig zur Transaktion. Bitte prüfe Betrag und Währung."))
    }
}
