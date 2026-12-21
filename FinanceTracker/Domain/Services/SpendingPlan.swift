import Foundation

/// Zeitraum des Plans: von Gehalt zu Gehalt, sonst der Kalendermonat.
struct SpendingPlanPeriod: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case calendarMonth
        /// `payday`: nächster Gehaltstag (erster Tag nach dem Zeitraum).
        /// `nil`, sobald er heute oder überfällig ist: Dann ist der
        /// tatsächliche Eingang unbekannt und wird nicht behauptet.
        case salary(payday: Date?)
    }

    let interval: DateInterval
    let kind: Kind
    /// Einnahme, deren Eingang den Zeitraum eröffnet hat.
    let incomeID: UUID?
}

/// Bestimmt den Zeitraum des Plans. Anker ist die größte bestätigte Einnahme
/// mit wöchentlichem oder monatlichem Turnus (Quartals- und Jahreszahlungen
/// ergäben keinen Ausgabenzeitraum); den Zyklus löst derselbe
/// `BudgetPeriodResolver` auf wie bei Gehaltszyklus-Budgets.
///
/// Ausbleibendes Gehalt: Der Zyklus bleibt bis Ende des heutigen Tages
/// offen. Fehlt es länger als `overdueGraceDays`, ist der Zyklus nicht mehr
/// verlässlich und der Kalendermonat gilt.
struct SpendingPlanPeriodResolver: Sendable {
    func period(
        commitments: [RecurringCommitment],
        transactions: [Transaction],
        explicitOccurrences: [RecurringOccurrence],
        baseCurrency: CurrencyCode,
        currencyConverter: CurrencyConverter,
        calendar: Calendar,
        now: Date
    ) -> SpendingPlanPeriod {
        let month = SpendingPlanPeriod(
            interval: BudgetPeriodResolver().calendarMonthInterval(startDay: 1, containing: now, calendar: calendar),
            kind: .calendarMonth,
            incomeID: nil
        )
        let today = calendar.startOfDay(for: now)
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: today),
              let income = anchor(in: commitments, baseCurrency: baseCurrency, converter: currencyConverter) else {
            return month
        }
        // Eine kleine Zahlung desselben Arbeitgebers (Spesen) eröffnet keinen
        // Gehaltszeitraum; bei schwankendem Gehalt prüft der Abgleich keinen Betrag.
        let assignedIDs = Set(explicitOccurrences.map(\.transactionID))
        let candidates = transactions.filter {
            assignedIDs.contains($0.id) || abs($0.amount.amount) * 2 >= income.expectedAmount
        }
        // Stichtag ist das Ende des heutigen Tages, wie bei den Ausgaben.
        guard let cycle = try? BudgetPeriodResolver().salaryCycleInterval(
            incomeID: income.id,
            containing: tomorrow.addingTimeInterval(-1),
            calendar: calendar,
            recurringCommitments: [income],
            transactions: candidates,
            explicitOccurrences: explicitOccurrences
        ), let due = RecurringScheduleService().nextDate(
            after: cycle.start, cadence: income.cadence, calendar: calendar
        ) else { return month }

        let start = calendar.startOfDay(for: cycle.start)
        let end = max(calendar.startOfDay(for: cycle.end), tomorrow)
        let isDue = end == tomorrow && calendar.startOfDay(for: due) <= today
        if isDue {
            let daysLate = calendar.dateComponents([.day], from: calendar.startOfDay(for: due), to: today).day ?? .max
            guard daysLate <= RecurringOccurrenceResolver.overdueGraceDays else { return month }
        }
        return SpendingPlanPeriod(
            interval: DateInterval(start: start, end: end),
            kind: .salary(payday: isDue ? nil : end),
            incomeID: income.id
        )
    }

    /// Größter erwarteter Betrag in der Basiswährung; Einnahmen ohne Kurs
    /// sind nicht vergleichbar und kommen zuletzt.
    private func anchor(
        in commitments: [RecurringCommitment],
        baseCurrency: CurrencyCode,
        converter: CurrencyConverter
    ) -> RecurringCommitment? {
        let salaries = commitments.filter { income in
            income.status == .active && income.direction == .income && income.expectedAmount > 0
                && (income.cadence == .weekly || income.cadence == .monthly)
        }
        func size(_ income: RecurringCommitment) -> Decimal {
            converter.convert(Money(amount: income.expectedAmount, currency: income.currency), to: baseCurrency)?.amount ?? 0
        }
        return salaries.max { lhs, rhs in
            let left = size(lhs), right = size(rhs)
            return left == right ? lhs.id.uuidString > rhs.id.uuidString : left < right
        }
    }
}

/// „Wie viel von dem Betrag, den ich ausgeben möchte, ist noch übrig?"
///
///     frei = Betrag − bisherige Ausgaben − offene Zahlungen
///
/// Budgets sind Teil des Betrags und werden nicht abgezogen.
struct SpendingPlan: Sendable, Equatable {
    enum Basis: Sendable, Equatable {
        /// Vom Nutzer festgelegter Betrag.
        case ownAmount
        /// Einnahmen des Zeitraums (bestätigtes Gehalt, kein eigener Betrag).
        case income
    }

    let period: SpendingPlanPeriod
    let forecast: ForecastSnapshot
    /// `nil`: Es gibt weder Betrag noch Einnahme. Dann ist nur bekannt, was
    /// ausgegeben wurde, und es gibt kein „frei".
    let basis: Basis?
    let amount: Decimal?

    var spent: Decimal { forecast.realizedSpending }
    var open: Decimal { forecast.openFixedCosts }
    /// Negativ, wenn Ausgaben und offene Zahlungen über dem Betrag liegen.
    var free: Decimal? { amount.map { $0 - spent - open } }
    var isOverAmount: Bool { (free ?? 0) < 0 }
    var daysRemaining: Int { forecast.daysRemaining }
    var freePerDay: Decimal? { free.map { $0 / Decimal(daysRemaining) } }
}

/// Eingaben des Plans, um ihn mit Änderungen erneut zu rechnen (eigener
/// Betrag, „Was wäre, wenn …").
struct SpendingPlanInputs: Sendable {
    /// Effektive Buchungen mindestens ab dem Beginn des Gehaltszyklus.
    let transactions: [Transaction]
    let commitments: [RecurringCommitment]
    let explicitOccurrences: [RecurringOccurrence]
    let latestOccurrences: [UUID: Date]
    let baseCurrency: CurrencyCode
    let calendar: Calendar
    let now: Date
    let currencyConverter: CurrencyConverter

    /// Ein eigener Betrag gilt vor der Einnahme; in fremder Währung gilt er
    /// als nicht gesetzt. Ohne eigenen Betrag zählt, was im Zeitraum
    /// eingegangen ist, plus noch fällige Einnahmen. Das nächste Gehalt
    /// selbst gehört zum Folgezeitraum, auch wenn es sich verspätet.
    func plan(ownAmount: Money?) -> SpendingPlan {
        let period = SpendingPlanPeriodResolver().period(
            commitments: commitments,
            transactions: transactions,
            explicitOccurrences: explicitOccurrences,
            baseCurrency: baseCurrency,
            currencyConverter: currencyConverter,
            calendar: calendar,
            now: now
        )
        let forecast = forecast(for: period, scenario: ForecastWhatIfScenario())
        if let ownAmount, ownAmount.currency == baseCurrency, ownAmount.amount > 0 {
            return SpendingPlan(period: period, forecast: forecast, basis: .ownAmount, amount: ownAmount.amount)
        }
        let hasIncome = commitments.contains { $0.status == .active && $0.direction == .income }
        if hasIncome, forecast.totalIncome > 0 {
            return SpendingPlan(period: period, forecast: forecast, basis: .income, amount: forecast.totalIncome)
        }
        // Ohne Betrag bleibt „Ausgegeben" im Kalendermonat.
        guard period.kind != .calendarMonth else {
            return SpendingPlan(period: period, forecast: forecast, basis: nil, amount: nil)
        }
        let month = SpendingPlanPeriod(
            interval: BudgetPeriodResolver().calendarMonthInterval(startDay: 1, containing: now, calendar: calendar),
            kind: .calendarMonth,
            incomeID: nil
        )
        return SpendingPlan(
            period: month, forecast: self.forecast(for: month, scenario: ForecastWhatIfScenario()), basis: nil, amount: nil
        )
    }

    /// Derselbe Plan (Zeitraum, Grundlage, eigener Betrag) mit testweise
    /// geänderten Zahlungsplänen.
    func plan(_ base: SpendingPlan, applying scenario: ForecastWhatIfScenario) -> SpendingPlan {
        let forecast = forecast(for: base.period, scenario: scenario)
        return SpendingPlan(
            period: base.period,
            forecast: forecast,
            basis: base.basis,
            amount: base.basis == .income ? forecast.totalIncome : base.amount
        )
    }

    private func forecast(for period: SpendingPlanPeriod, scenario: ForecastWhatIfScenario) -> ForecastSnapshot {
        ForecastService().forecast(
            period: period.interval,
            transactions: transactions,
            commitments: commitments.filter { !scenario.paused.contains($0.id) },
            explicitOccurrences: explicitOccurrences,
            latestOccurrences: latestOccurrences,
            incomeStartingPeriod: period.incomeID,
            amounts: scenario.amounts.filter { $0.value > 0 },
            baseCurrency: baseCurrency,
            calendar: calendar,
            now: now,
            currencyConverter: currencyConverter
        )
    }
}
