import Foundation

/// Calendar-sicheres Scheduling für wiederkehrende Zahlungen (WP3).
///
/// Source of Truth für Termine: Wochen/Monate/Quartale/Jahre als
/// Kalender-Komponenten statt approximierter Tagesanzahl (7/30/91/365).
///
/// Alle Termine werden als „Anker plus n Schritte“ gerechnet, nie vom vorigen
/// Termin aus: Der 30. wird im Februar gekürzt, im März ist er wieder der 30.
///
/// Der Anker selbst kann gekürzt sein (der 28.02. eines Plans am 30.). Ein
/// solcher letzter Monatstag mit weniger als 31 Tagen lässt offen, welcher
/// Tag gemeint ist. Bekannte Termine (`knownDates`: gespeicherter Termin und
/// Zahlungen, das Verlässlichste zuerst) entscheiden das. Sagen sie nichts,
/// gilt das Monatsende (28.02. → 31.03. → 30.04.).
///
/// Planbar ist ein Commitment nur mit Termin. Ohne Termin und ohne Zahlung,
/// aus der einer folgt, ist nichts fällig: Es gibt keine Vorkommen, und alle
/// Summen und Listen, die auf ihnen beruhen, zeigen keines.
struct RecurringScheduleService: Sendable {
    /// Nächster Termin nach `date` (exklusiv) für die gegebene Cadence.
    ///
    /// Gibt `nil` zurück, wenn der Kalender kein gültiges Datum liefern kann.
    func nextDate(
        after date: Date,
        cadence: RecurringCommitment.Cadence,
        calendar: Calendar,
        knownDates: [Date] = []
    ) -> Date? {
        occurrence(
            1, from: date, cadence: cadence,
            dayOfMonth: dayOfMonth(of: date, knownDates: knownDates, calendar: calendar),
            calendar: calendar
        )
    }

    /// Alle Termine eines Commitments innerhalb des Intervalls.
    ///
    /// Anker ist `nextExpectedDate`; ohne ihn gibt es keine Termine.
    /// Sicherheit: max. 1.000 Schritte gegen endlose Schleifen bei kaputten
    /// Eingaben.
    func occurrences(
        for commitment: RecurringCommitment,
        in interval: DateInterval,
        calendar: Calendar,
        knownDates: [Date] = []
    ) -> [Date] {
        guard let anchor = commitment.nextExpectedDate else { return [] }
        let day = dayOfMonth(of: anchor, knownDates: knownDates, calendar: calendar)
        var result: [Date] = []
        for step in 0 ..< 1_000 {
            // DateInterval wird im gesamten Finanzmodell als halb-offen
            // [start, end) verwendet. Ein Termin exakt am Periodenende
            // gehört bereits zur Folgeperiode (z. B. 1. Oktober nicht mehr
            // zum September).
            guard let candidate = occurrence(
                step, from: anchor, cadence: commitment.cadence, dayOfMonth: day, calendar: calendar
            ), candidate < interval.end else { break }
            if candidate >= interval.start {
                result.append(candidate)
            }
        }
        return result
    }

    /// Frühere Termine desselben Turnus vor `date`, bis höchstens `earliest`.
    func occurrences(
        before date: Date,
        notBefore earliest: Date,
        cadence: RecurringCommitment.Cadence,
        calendar: Calendar,
        knownDates: [Date] = []
    ) -> [Date] {
        let day = dayOfMonth(of: date, knownDates: knownDates, calendar: calendar)
        var result: [Date] = []
        for step in 1 ..< 1_000 {
            guard let previous = occurrence(
                -step, from: date, cadence: cadence, dayOfMonth: day, calendar: calendar
            ), previous >= earliest else { break }
            result.append(previous)
        }
        return result.reversed()
    }

    /// Ob `date` höchstens fünf Tage vor oder nach irgendeinem Termin liegt
    /// (wöchentlich zwei, sonst wäre jeder Tag nah). Ohne geplanten Termin
    /// gibt es nichts zu vergleichen: dann immer.
    func isNearOccurrence(_ date: Date, of commitment: RecurringCommitment, calendar: Calendar) -> Bool {
        guard let anchor = commitment.nextExpectedDate else { return true }
        let day = calendar.startOfDay(for: date)
        func distance(to occurrence: Date?) -> Int {
            occurrence
                .flatMap { calendar.dateComponents([.day], from: calendar.startOfDay(for: $0), to: day).day }
                .map(abs) ?? .max
        }
        let period: Int
        switch commitment.cadence {
        case .weekly:
            let days = distance(to: anchor)
            return days != .max && min(days % 7, 7 - days % 7) <= 2
        case .monthly: period = 1
        case .quarterly: period = 3
        case .yearly: period = 12
        }
        let months = calendar.dateComponents([.month], from: anchor, to: date).month ?? 0
        let nearest = months / period
        let dayOfAnchor = dayOfMonth(of: anchor, knownDates: [], calendar: calendar)
        return (nearest - 1 ... nearest + 1).contains { step in
            distance(to: occurrence(
                step, from: anchor, cadence: commitment.cadence, dayOfMonth: dayOfAnchor, calendar: calendar
            )) <= 5
        }
    }

    /// monthlyEquivalent = amount ÷ divisor (yearly → ÷12).
    func monthlyEquivalentDivisor(cadence: RecurringCommitment.Cadence) -> Decimal {
        switch cadence {
        case .weekly: Decimal(string: "12.0")! / 52  // ×52/12 pro Monat
        case .monthly: 1
        case .quarterly: 3
        case .yearly: 12
        }
    }

    // MARK: - Private

    /// Der Termin `step` Turnusse nach (negativ: vor) `anchor`, am Tag
    /// `dayOfMonth` oder am letzten Tag eines kürzeren Monats.
    private func occurrence(
        _ step: Int,
        from anchor: Date,
        cadence: RecurringCommitment.Cadence,
        dayOfMonth: Int,
        calendar: Calendar
    ) -> Date? {
        guard step != 0 else { return anchor }
        let months: Int
        switch cadence {
        case .weekly: return calendar.date(byAdding: .weekOfYear, value: step, to: anchor)
        case .monthly: months = step
        case .quarterly: months = 3 * step
        case .yearly: months = 12 * step
        }
        guard let shifted = calendar.date(byAdding: .month, value: months, to: anchor),
              let days = calendar.range(of: .day, in: .month, for: shifted)?.count else { return nil }
        let offset = min(dayOfMonth, days) - calendar.component(.day, from: shifted)
        return calendar.date(byAdding: .day, value: offset, to: shifted)
    }

    /// Der Monatstag, den `date` meint. Eindeutig, solange `date` nicht der
    /// letzte Tag seines Monats ist; sonst entscheidet der erste bekannte
    /// Termin, der in seinem Monat nicht selbst gekürzt sein kann.
    private func dayOfMonth(of date: Date, knownDates: [Date], calendar: Calendar) -> Int {
        var day = calendar.component(.day, from: date)
        guard isLastDayOfMonth(date, calendar: calendar) else { return day }
        for known in knownDates {
            let knownDay = calendar.component(.day, from: known)
            guard knownDay >= day else { continue }
            guard isLastDayOfMonth(known, calendar: calendar) else { return knownDay }
            day = knownDay
        }
        return 31
    }

    private func isLastDayOfMonth(_ date: Date, calendar: Calendar) -> Bool {
        let day = calendar.component(.day, from: date)
        let range = calendar.range(of: .day, in: .month, for: date)
        return range.map { day == $0.count } ?? false
    }
}
