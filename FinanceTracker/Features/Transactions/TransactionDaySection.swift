import Foundation

/// Buchungen eines Kalendertags als Abschnitt einer Liste.
///
/// Reine Darstellungshilfe: Die Reihenfolge der Buchungen bleibt unverändert,
/// aufeinanderfolgende Buchungen desselben Tags werden zusammengefasst. Bei
/// einer Sortierung nach Datum ergibt das genau einen Abschnitt pro Tag.
struct TransactionDaySection: Identifiable {
    /// Beginn des Tages in der verwendeten Zeitzone.
    let day: Date
    /// Laufende Nummer, damit die ID auch dann eindeutig bleibt, wenn ein Tag
    /// bei anderer Sortierung mehrfach vorkommt.
    let index: Int
    var transactions: [Transaction]
    private(set) var isComplete = true

    var id: String { "\(index)-\(day.timeIntervalSinceReferenceDate)" }

    /// Summe der Buchungen des Abschnitts (mit Vorzeichen) je Währung, in
    /// der Reihenfolge des ersten Auftretens. Währungen werden nie ohne
    /// Umrechnung addiert; gemischte Tage zeigen mehrere Summen.
    var totals: [Money] { Self.totals(of: transactions) }

    /// Eine Einzelbuchung braucht keine zweite Betragszeile. Am Seitenende
    /// könnte die nächste Buchung noch zum selben Tag gehören.
    var headerTotals: [Money] {
        isComplete && transactions.count > 1 ? totals : []
    }

    /// Summen je Währung einer beliebigen Buchungsmenge (z. B. Suchtreffer).
    static func totals(of transactions: [Transaction]) -> [Money] {
        var order: [CurrencyCode] = []
        var sums: [CurrencyCode: Decimal] = [:]
        for transaction in transactions where transaction.status.isEffective {
            let currency = transaction.amount.currency
            if sums[currency] == nil { order.append(currency) }
            sums[currency, default: 0] += transaction.amount.amount
        }
        return order.map { Money(amount: sums[$0] ?? 0, currency: $0) }
    }

    static func sections(
        _ transactions: [Transaction], calendar: Calendar = .current, hasMore: Bool = false
    ) -> [TransactionDaySection] {
        var sections: [TransactionDaySection] = []
        for transaction in transactions {
            let day = calendar.startOfDay(for: transaction.displayDate)
            if let last = sections.indices.last, sections[last].day == day {
                sections[last].transactions.append(transaction)
            } else {
                sections.append(TransactionDaySection(day: day, index: sections.count, transactions: [transaction]))
            }
        }
        if hasMore, let last = sections.indices.last { sections[last].isComplete = false }
        return sections
    }

    /// „Heute“, „Gestern“, sonst Wochentag und Datum; außerhalb des laufenden
    /// Jahres mit Jahreszahl.
    static func title(
        for day: Date,
        relativeTo now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current,
        compact: Bool = false
    ) -> String {
        if calendar.isDate(day, inSameDayAs: now) {
            return String(localized: "Heute", comment: "Abschnittstitel der Transaktionsliste: Buchungen von heute")
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) {
            return String(localized: "Gestern", comment: "Abschnittstitel der Transaktionsliste: Buchungen von gestern")
        }
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        if calendar.isDate(day, equalTo: now, toGranularity: .year) {
            // Kompakt (iPhone): „Fr., 27. Nov.“ statt „Freitag, 27. November“.
            return compact
                ? day.formatted(style.weekday(.abbreviated).day().month(.abbreviated))
                : day.formatted(style.weekday(.wide).day().month(.wide))
        }
        return day.formatted(style.weekday(.abbreviated).day().month().year())
    }
}
