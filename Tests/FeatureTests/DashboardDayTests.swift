import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

@MainActor
@Suite("Tagesauswahl der Übersicht")
struct DashboardDayTests {
    private struct Rates: FXRateProvider {
        func snapshot() async -> FXRateSnapshot {
            FXRateSnapshot(eurPerUnit: [.usd: Decimal(9) / 10], source: .live)
        }
    }

    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Vienna")!
        return calendar
    }()

    private func date(_ month: Int, _ day: Int, hour: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
    }

    private func makeModel(_ now: Date) throws -> (DashboardModel, AppDependencies) {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur, fxRateProvider: Rates())
        return (DashboardModel(dependencies: dependencies, calendar: calendar, now: { now }), dependencies)
    }

    @Test("Buchungen zum Kurvenpunkt folgen Zeitraum, Splits, Vormerkung, Erstattung, Kurs und Ausschluss")
    func selectedDayMatchesCurve() async throws {
        let (model, dependencies) = try makeModel(date(3, 30, hour: 12))
        let account = Account(name: "Test", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let evening = date(3, 29, hour: 23) // Umstellung auf Sommerzeit
        func row(_ value: Int, _ kind: TransactionKind = .purchase, _ currency: CurrencyCode = .eur,
                 status: TransactionStatus = .booked, at: Date? = nil) -> Transaction {
            Transaction(accountID: account.id, source: .manual, status: status, kind: kind,
                        amount: Money(amount: Decimal(value), currency: currency), bookedAt: at ?? evening)
        }
        let split = row(-20)
        let purchase = row(-10, .purchase, .usd, status: .pending)
        let refund = row(35, .refund)
        let excluded = row(-50)
        let transfer = row(-60)
        let missing = row(-70, .purchase, .gbp)
        let income = row(101, .income)
        let cancelled = row(-80, status: .cancelled)
        let earlier = row(-12, at: date(3, 28, hour: 23))
        let next = row(-17, at: date(3, 30))
        try await dependencies.transactionRepository.upsert([
            split, purchase, refund, excluded, transfer, missing, income, cancelled, earlier, next
        ])
        try await dependencies.transactionSplitRepository.upsert([
            TransactionSplitLine(parentTransactionID: split.id, amount: 12),
            TransactionSplitLine(parentTransactionID: split.id, amount: 8)
        ])
        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: excluded.id, excludedFromAnalytics: true),
            TransactionAnnotation(transactionID: transfer.id, manualKindOverride: .transfer)
        ])

        await model.load()
        model.selectPaceDay(29)
        let day = try #require(model.selectedDay)
        #expect(day.date == date(3, 29))
        #expect(day.point.daily == -6)
        #expect(day.point.cumulative == 6)
        #expect(day.bookings.count == 8)
        #expect(Set(day.bookings.spending.map(\.id)) == [split.id, purchase.id, refund.id])
        #expect(Set(day.bookings.other.map(\.id)) == [excluded.id, transfer.id, missing.id, income.id, cancelled.id])
        #expect(day.bookings.missingRate == [missing.id])
        #expect(day.reasonForExclusion(missing) == String(localized: "Wechselkurs fehlt"))
        let overridden = try #require(day.bookings.other.first { $0.id == transfer.id })
        #expect(day.reasonForExclusion(overridden) == TransactionKind.transfer.displayName)
        #expect(day.bookings.converted[purchase.id] == Money(amount: -9, currency: .eur))
        #expect(day.bookings.spending.first { $0.id == purchase.id }?.amount.currency == .usd)
        #expect(model.spendingPace?.currentTotal == 23)
        let privacy = PrivacyPresentationState(defaults: dependencies.userDefaults, forcedHidesAmounts: true)
        #expect(day.spendingText(privacy: privacy) == String(localized: "Beträge verborgen"))

        // Eine Bearbeitung im Detail aktualisiert den Tag, ohne den Fokus zu verschieben.
        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: refund.id, excludedFromAnalytics: true)
        ])
        dependencies.changeTracker.markChanged()
        await model.load()
        #expect(model.selectedDay?.date == day.date)
        #expect(model.selectedDay?.point.daily == 29)
        #expect(model.selectedDay?.bookings.spending.count == 2)
        model.selectPaceDay(30)
        #expect(model.selectedDay?.bookings.spending.map(\.id) == [next.id])
    }

    @Test("Der exakte Gegenwert gilt vor dem Referenzkurs, Cashback mindert den Tagesbetrag")
    func originalAmountAndCashback() throws {
        let day = date(3, 10)
        let calculator = AnalyticsCalculator(
            baseCurrency: .eur, converter: CurrencyConverter(eurPerUnit: [.usd: Decimal(9) / 10])
        )
        let transaction = Transaction(
            accountID: UUID(), source: .manual, kind: .purchase,
            amount: Money(amount: -10, currency: .usd), bookedAt: day,
            originalCurrency: .eur, originalAmount: Decimal(876) / 100
        )
        let reward = Transaction(accountID: transaction.accountID, source: .manual, kind: .cashback,
                                 amount: Money(amount: 2, currency: .eur), bookedAt: day)
        let rows = [transaction, reward]
        let bookings = try #require(calculator.bookingsByDay(rows, calendar: calendar)[day])
        #expect(bookings.spending.map(\.id) == rows.map(\.id))
        #expect(bookings.converted[transaction.id] == Money(amount: Decimal(-876) / 100, currency: .eur))
        let snapshot = calculator.snapshot(transactions: rows, categories: [], calendar: calendar)
        #expect(snapshot.dailySpending == [DailyTotal(day: day, amount: Decimal(676) / 100)])
    }

    @Test("Bei gleichem Kurvenstand bleiben leere Tage von ausgeglichenen Tagen unterscheidbar")
    func emptyAndOffsettingDays() async throws {
        let (model, dependencies) = try makeModel(date(3, 4))
        let account = Account(name: "Test", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let purchase = Transaction(accountID: account.id, source: .manual, kind: .purchase,
                                   amount: Money(amount: -10, currency: .eur), bookedAt: date(3, 2))
        let refund = Transaction(accountID: account.id, source: .manual, kind: .refund,
                                 amount: Money(amount: 10, currency: .eur), bookedAt: date(3, 2))
        try await dependencies.transactionRepository.upsert([purchase, refund])
        await model.load()
        model.selectPaceDay(5)
        #expect(model.selectedDay == nil)
        model.selectPaceDay(1)
        #expect(model.selectedDay?.point.daily == 0)
        #expect(model.selectedDay?.bookings.count == 0)
        model.selectPaceDay(2)
        #expect(model.selectedDay?.point.daily == 0)
        #expect(model.selectedDay?.bookings.count == 2)
        model.selectPaceDay(31)
        #expect(model.selectedDay == nil)
        model.selectPaceDay(3)
        model.selectPaceDay(nil)
        #expect(model.selectedDay == nil)
    }

    @Test("Februar vergleicht den ganzen Januar, die Tagesauswahl nur bis zum gleichen Tag")
    func completedMonthDoesNotLoseLastDays() async throws {
        let (model, dependencies) = try makeModel(date(3, 4))
        let account = Account(name: "Test", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.transactionRepository.upsert([1, 2].map { month in
            Transaction(accountID: account.id, source: .manual, kind: .purchase,
                        amount: Money(amount: -11, currency: .eur), bookedAt: date(month, month == 1 ? 31 : 28))
        })
        await model.load()
        #expect(model.comparisonSpending == 0)
        model.selectPaceDay(4)
        await model.showPreviousMonth()
        #expect(model.selectedDay == nil)
        #expect(model.comparisonSpending == 11)
        #expect(model.paceDate(0) == nil)
        #expect(model.paceDate(29) == nil)
        #expect(model.paceDate(31) == nil)
        model.selectPaceDay(28)
        await model.load()
        #expect(model.monthOffset == -1)
        #expect(model.selectedDay?.date == date(2, 28))
        #expect(model.selectedDay?.previous == 0)
        #expect(model.selectedDay?.bookings.count == 1)
        await model.showNextMonth()
        #expect(model.selectedDay == nil)
    }
}

#if DEBUG
/// Derselbe Zustand für die beiden rein lokalen Ansichten der Testgalerie.
@MainActor
func selectedDayPreview() async throws -> (AppDependencies, DashboardModel, Date) {
    let dependencies = PreviewDependencies.dependencies()
    let model = DashboardModel(dependencies: dependencies)
    await model.load()
    let month = try #require(model.dashboardInterval)
    let rows = model.recentTransactions.filter { month.containsHalfOpen($0.displayDate) }
    let transaction = try #require(rows.first { $0.amount.currency != model.currency } ?? rows.first)
    model.selectPaceDay(Calendar.current.component(.day, from: transaction.displayDate))
    let selected = try #require(model.selectedDay)
    try #require(selected.bookings.count > 0)
    return (dependencies, model, selected.date)
}
#endif
