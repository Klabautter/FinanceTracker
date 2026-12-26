import Foundation
import Testing

@testable import FinanceTracker

@Suite("TransactionDaySection")
struct TransactionDaySectionTests {
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Vienna") ?? .gmt
        return calendar
    }

    private static func date(_ day: Int, hour: Int = 12, month: Int = 11, year: Int = 2026) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)) ?? .distantPast
    }

    private static func transaction(on date: Date) -> Transaction {
        Transaction(
            accountID: UUID(),
            source: .manual,
            amount: Money(amount: -10, currency: .eur),
            bookedAt: date
        )
    }

    @Test("Aufeinanderfolgende Buchungen eines Tages bilden einen Abschnitt, die Reihenfolge bleibt")
    func groupsConsecutiveDays() {
        let transactions = [
            Self.transaction(on: Self.date(25, hour: 18)),
            Self.transaction(on: Self.date(25, hour: 9)),
            Self.transaction(on: Self.date(24)),
            Self.transaction(on: Self.date(22, hour: 23)),
            Self.transaction(on: Self.date(22, hour: 1))
        ]

        let sections = TransactionDaySection.sections(transactions, calendar: Self.calendar)

        #expect(sections.map(\.transactions.count) == [2, 1, 2])
        #expect(sections.map(\.day) == [25, 24, 22].map { Self.calendar.startOfDay(for: Self.date($0)) })
        #expect(sections.flatMap(\.transactions).map(\.id) == transactions.map(\.id))
    }

    @Test("Kehrt ein Tag in anderer Sortierung wieder, bleiben die Abschnitts-IDs eindeutig")
    func keepsIdentifiersUniqueForRepeatedDays() {
        let transactions = [
            Self.transaction(on: Self.date(25)),
            Self.transaction(on: Self.date(24)),
            Self.transaction(on: Self.date(25))
        ]

        let sections = TransactionDaySection.sections(transactions, calendar: Self.calendar)

        #expect(sections.count == 3)
        #expect(Set(sections.map(\.id)).count == 3)
    }

    @Test("Tagessumme addiert Buchungen derselben Währung mit Vorzeichen")
    func netTotalSameCurrency() {
        let day = Self.date(25)
        let section = TransactionDaySection(day: day, index: 0, transactions: [
            Transaction(accountID: UUID(), source: .manual, amount: Money(amount: Decimal(string: "-12.40")!, currency: .eur), bookedAt: day),
            Transaction(accountID: UUID(), source: .manual, amount: Money(amount: 100, currency: .eur), bookedAt: day)
        ])
        #expect(section.totals == [Money(amount: Decimal(string: "87.60")!, currency: .eur)])
    }

    @Test("Gemischte Währungen ergeben getrennte Tagessummen")
    func netTotalMixedCurrencies() {
        let day = Self.date(25)
        let section = TransactionDaySection(day: day, index: 0, transactions: [
            Transaction(accountID: UUID(), source: .manual, amount: Money(amount: -5, currency: .eur), bookedAt: day),
            Transaction(accountID: UUID(), source: .manual, amount: Money(amount: -5, currency: .usd), bookedAt: day)
        ])
        #expect(section.totals == [Money(amount: -5, currency: .eur), Money(amount: -5, currency: .usd)])
    }

    @Test("Tageskopf zeigt keine doppelte oder unvollständige Summe, aber eine echte Null")
    func headerTotalsRespectPagination() {
        let day = Self.date(25)
        let first = Self.transaction(on: Self.date(26))
        let purchase = Transaction(accountID: UUID(), source: .manual, amount: Money(amount: -12, currency: .eur), bookedAt: day)
        let refund = Transaction(accountID: UUID(), source: .manual, amount: Money(amount: 12, currency: .eur), bookedAt: day)
        let rows = [first, purchase, refund]
        let page = TransactionDaySection.sections(rows, calendar: Self.calendar, hasMore: true)
        #expect(page[0].isComplete)
        #expect(page[0].headerTotals.isEmpty)
        #expect(!page[1].isComplete)
        #expect(page[1].headerTotals.isEmpty)
        let complete = TransactionDaySection.sections(rows, calendar: Self.calendar)
        #expect(complete[1].headerTotals == [Money(amount: 0, currency: .eur)])
        let next = TransactionDaySection.sections(rows + [Self.transaction(on: Self.date(24))], calendar: Self.calendar, hasMore: true)
        #expect(next[1].headerTotals == complete[1].headerTotals)
    }

    @Test("Ohne Buchungen gibt es keine Abschnitte")
    func emptyInput() {
        #expect(TransactionDaySection.sections([], calendar: Self.calendar).isEmpty)
    }

    @Test("Titel: heute, gestern, sonst Datum; fremdes Jahr mit Jahreszahl")
    func titles() {
        let now = Self.date(25, hour: 15)
        let locale = Locale(identifier: "de_AT")
        func title(_ day: Date) -> String {
            TransactionDaySection.title(for: Self.calendar.startOfDay(for: day), relativeTo: now, calendar: Self.calendar, locale: locale)
        }

        #expect(title(Self.date(25)) == String(localized: "Heute"))
        #expect(title(Self.date(24)) == String(localized: "Gestern"))
        #expect(title(Self.date(20)).contains("20"))
        #expect(!title(Self.date(20)).contains("2026"))
        #expect(title(Self.date(20, year: 2025)).contains("2025"))
    }
}

@Suite("Suchvorschläge")
struct SearchSuggestionRankingTests {
    private static func transaction(_ merchant: String, category: UUID? = nil) -> Transaction {
        var transaction = Transaction(accountID: UUID(), source: .manual, amount: Money(amount: -1, currency: .eur), bookedAt: Date())
        transaction.merchantDisplayName = merchant
        transaction.categoryID = category
        return transaction
    }

    @Test("Häufigste Händler zuerst, bei Gleichstand in Reihenfolge des Auftretens")
    func ranksMerchants() {
        let names = TransactionsModel.frequentMerchantNames(in: [
            Self.transaction("Uber"), Self.transaction("REWE"), Self.transaction("REWE"), Self.transaction("SPAR")
        ], limit: 2)
        #expect(names == ["REWE", "Uber"])
    }

    @Test("Ein Händler trägt die Kategorie, die bei ihm überwiegt")
    func merchantTakesDominantCategory() {
        let food = UUID(), taxi = UUID()
        let transactions = [
            Self.transaction("HOFER", category: food), Self.transaction("HOFER", category: food),
            Self.transaction("HOFER", category: taxi), Self.transaction("Uber", category: taxi), Self.transaction("Neu")
        ]
        #expect(TransactionsModel.merchantCategoryID("HOFER", in: transactions) == food)
        #expect(TransactionsModel.merchantCategoryID("Uber", in: transactions) == taxi)
        #expect(TransactionsModel.merchantCategoryID("Neu", in: transactions) == nil)
    }

    @Test("Kategorien nach Nutzung, Buchungen ohne Kategorie zählen nicht")
    func ranksCategories() {
        let food = UUID(), taxi = UUID()
        let ids = TransactionsModel.frequentCategoryIDs(in: [
            Self.transaction("A", category: taxi), Self.transaction("B", category: food),
            Self.transaction("C", category: food), Self.transaction("D")
        ])
        #expect(ids == [food, taxi])
    }
}
