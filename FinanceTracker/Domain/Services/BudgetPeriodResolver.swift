import Foundation

/// EINZIGE Periodenquelle für Budgets (Übersicht, Detail, Projektion).
///
/// Ein Salary-Cycle-Budget ohne auffindbares Income-Commitment oder ohne
/// Zahlung wirft einen kontrollierten Domain-Error, kein stiller Fallback im
/// Resolver. `LoadBudgetProgresses` rechnet solche Budgets im Kalendermonat
/// weiter und meldet sie über `salaryCycleFallbackBudgetIDs`.
enum BudgetPeriodResolverError: Error, Equatable {
    case missingSalaryCommitment(incomeID: UUID)
    case insufficientSalaryHistory(incomeID: UUID)
}

/// Ein Zeitraum von Gehalt zu Gehalt, Tag genau.
struct SalaryCycle: Sendable, Equatable {
    let interval: DateInterval
    /// Geplanter Gehaltstag, an dem noch kein neues Gehalt da war; der Zyklus
    /// bleibt seitdem offen. `nil`, solange er planmäßig läuft oder die
    /// nächste Zahlung ihn schließt.
    let overdueSince: Date?
}

struct BudgetPeriodResolver: Sendable {
    /// Intervall, das `date` enthält.
    ///
    /// - Parameters:
    ///   - recurringCommitments: Für Salary-Cycle-Budgets das Income-
    ///     Commitment (wird per ID gesucht).
    ///   - transactions: Historie für die Salary-Cycle-Matching-Basis.
    ///   - explicitOccurrences: Vom Nutzer zugeordnete Zahlungen. Ohne
    ///     Vorgabewert: Fehlen sie, entstehen je Bereich andere Zyklen.
    func interval(
        for budget: Budget,
        containing date: Date,
        calendar: Calendar,
        recurringCommitments: [RecurringCommitment] = [],
        transactions: [Transaction] = [],
        explicitOccurrences: [RecurringOccurrence]
    ) throws -> DateInterval {
        switch budget.periodPolicy {
        case .calendarMonth(let startDay):
            return calendarMonthInterval(startDay: startDay, containing: date, calendar: calendar)
        case .salaryCycle(let incomeID):
            return try salaryCycle(
                incomeID: incomeID,
                containing: date,
                calendar: calendar,
                recurringCommitments: recurringCommitments,
                transactions: transactions,
                explicitOccurrences: explicitOccurrences
            ).interval
        }
    }

    /// Verstrichene Tage (inkl. heute) und Gesamtdauer des Intervalls.
    func progress(
        in interval: DateInterval,
        now: Date,
        calendar: Calendar
    ) -> (elapsedDays: Int, totalDays: Int) {
        let total = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: interval.start), to: calendar.startOfDay(for: interval.end)
        ).day ?? 1
        let reference = min(now, interval.end)
        let fullDaysBefore = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: interval.start), to: calendar.startOfDay(for: reference)
        ).day ?? 0
        // Der laufende Tag zählt mit: Die Ausgaben bis jetzt enthalten ihn
        // bereits, eine Hochrechnung über einen Tag weniger fiele zu hoch aus.
        let totalDays = max(1, total)
        return (min(max(1, fullDaysBefore + 1), totalDays), totalDays)
    }

    // MARK: - Policies

    /// Kalendermonat mit optionalem Starttag.
    ///
    /// startDay 1 → [Monatsanfang, Folgemonatsanfang).
    /// startDay 15 → z. B. [15.01., 15.02.): `date` am 10.02. liegt in der
    /// Periode, die am 15.01. beginnt.
    /// startDay > Monatstage (z. B. 31 im Februar) wird auf den letzten
    /// gültigen Tag geklemmt.
    func calendarMonthInterval(
        startDay: Int,
        containing date: Date,
        calendar: Calendar
    ) -> DateInterval {
        let clampedStartDay = max(1, startDay)
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: date))!

        if clampedStartDay <= 1 {
            let end = calendar.date(byAdding: .month, value: 1, to: monthStart)!
            return DateInterval(start: monthStart, end: end)
        }

        let day = calendar.component(.day, from: date)
        let anchorMonthStart: Date
        let daysInMonth = calendar.range(of: .day, in: .month, for: monthStart)?.count ?? 31
        if day >= min(clampedStartDay, daysInMonth) {
            anchorMonthStart = monthStart
        } else {
            anchorMonthStart = calendar.date(byAdding: .month, value: -1, to: monthStart)!
        }

        let start = clampedDate(yearMonthOf: anchorMonthStart, day: clampedStartDay, calendar: calendar)
        let end = clampedDate(yearMonthOf: anchorMonthStart, day: clampedStartDay, offsetMonths: 1, calendar: calendar)
        return DateInterval(start: start, end: end)
    }

    private func clampedDate(
        yearMonthOf reference: Date,
        day: Int,
        offsetMonths: Int = 0,
        calendar: Calendar
    ) -> Date {
        var base = reference
        if offsetMonths != 0 {
            base = calendar.date(byAdding: .month, value: offsetMonths, to: reference) ?? reference
        }
        var components = calendar.dateComponents([.year, .month], from: base)
        // Explizit auf den letzten gültigen Tag klemmen (31. im Februar →
        // 28./29.), statt Calendar den Overflow in den Folgemonat
        // normalisieren zu lassen (31.02 würde sonst 02.03.).
        if let range = calendar.range(of: .day, in: .month, for: base) {
            components.day = min(day, range.count)
        } else {
            components.day = day
        }
        return calendar.date(from: components)!
    }

    /// Salary-Cycle: der AKTIVE Gehalt-zu-Gehalt-Zeitraum. Einzige Quelle
    /// für Budgets, ihre Vorperioden und den Plan.
    ///
    /// Produktsemantik:
    ///
    ///     cycleStart = Tag der letzten Gehaltszahlung ≤ referenceDate
    ///     cycleEnd   = nächster Gehaltstermin
    ///
    /// - Existiert bereits eine nächste reale Zahlung nach cycleStart,
    ///   ist diese cycleEnd (actual wins over schedule).
    /// - Sonst prognostiziert der RecurringScheduleService den nächsten
    ///   Termin aus dem Income-Commitment.
    /// - Eine einzige Zahlung genügt (§45): start = Zahlung, end =
    ///   prognostizierter Folgetermin, kein „insufficient history".
    ///
    /// - Ist das Gehalt überfällig (referenceDate ≥ prognostizierter Termin,
    ///   noch keine reale Folgezahlung), bleibt der Zyklus offen und reicht
    ///   bis zum Ende des Referenztags. Geht das Gehalt ein, schließt die
    ///   reale Zahlung ihn; die Tage dazwischen gehören so vorher wie nachher
    ///   zu diesem Zyklus und nie zu keinem.
    ///
    /// - Keine Zahlung ≤ referenceDate oder kein planbarer Folgetermin →
    ///   `insufficientSalaryHistory`.
    /// - Income-Commitment fehlt → `missingSalaryCommitment`.
    ///
    /// - Eine kleine Zahlung desselben Arbeitgebers (Spesen) eröffnet keinen
    ///   Zyklus; bei schwankendem Gehalt prüft der Abgleich keinen Betrag.
    ///
    /// - Parameter explicitOccurrences: Vom Nutzer zugeordnete Zahlungen; sie
    ///   zählen auch bei abweichendem Händler oder Betrag als Gehalt.
    func salaryCycle(
        incomeID: UUID,
        containing date: Date,
        calendar: Calendar,
        recurringCommitments: [RecurringCommitment],
        transactions: [Transaction],
        explicitOccurrences: [RecurringOccurrence]
    ) throws -> SalaryCycle {
        guard let income = recurringCommitments.first(where: { $0.id == incomeID }) else {
            throw BudgetPeriodResolverError.missingSalaryCommitment(incomeID: incomeID)
        }

        let assignedIDs = Set(explicitOccurrences.lazy.filter { $0.commitmentID == incomeID }.map(\.transactionID))
        let recognized = RecurringPaymentMatcher.matchingTransactions(for: income, in: transactions, calendar: calendar)
            .filter { abs($0.amount.amount) * 2 >= income.expectedAmount }
        let paydays = Set(
            (recognized + transactions.filter { assignedIDs.contains($0.id) })
                .compactMap { $0.bookedAt ?? $0.authorizedAt }
                .map(calendar.startOfDay(for:))
        ).sorted()

        guard let start = paydays.last(where: { $0 <= date }) else {
            throw BudgetPeriodResolverError.insufficientSalaryHistory(incomeID: incomeID)
        }

        // Nächste REALE Zahlung schließt den Zyklus (actual wins), sonst
        // die Prognose aus dem Turnus.
        if let nextReal = paydays.first(where: { $0 > start }) {
            return SalaryCycle(interval: DateInterval(start: start, end: nextReal), overdueSince: nil)
        }
        guard let nextPayday = RecurringScheduleService().nextDate(
            after: start,
            cadence: income.cadence,
            calendar: calendar,
            knownDates: (income.nextExpectedDate.map { [$0] } ?? []) + paydays.reversed()
        ) else {
            throw BudgetPeriodResolverError.insufficientSalaryHistory(incomeID: incomeID)
        }
        guard date >= nextPayday else {
            return SalaryCycle(interval: DateInterval(start: start, end: nextPayday), overdueSince: nil)
        }
        // Gehalt überfällig: Der Zyklus läuft weiter, bis es eingeht.
        let startOfReferenceDay = calendar.startOfDay(for: date)
        let openEnd = calendar.date(byAdding: .day, value: 1, to: startOfReferenceDay)
            ?? startOfReferenceDay.addingTimeInterval(86_400)
        return SalaryCycle(interval: DateInterval(start: start, end: openEnd), overdueSince: nextPayday)
    }
}
