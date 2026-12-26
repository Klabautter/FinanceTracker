import Foundation

/// WP7 (§54-58): Occurrence-Level-Resolution für wiederkehrende Zahlungen.
///
/// Statt eines groben Commitment-Level-Paid-Flags wird jedes geplante
/// Vorkommen einzeln aufgelöst:
///
///     Scheduled Occurrences ↔ Explicit User Assignments ↔ Heuristic Matches
///
/// Zuordnungsreihenfolge (§57): 1. explizite Nutzerzuordnung, 2. starke
/// Heuristik innerhalb des Toleranzfensters, 3. offen. Eine echte
/// Transaktion darf nie zwei Occurrences bezahlen (§56).

/// WP7 (§55): Deterministischer Key (commitmentID + tag-normalisiertes
/// Planungsdatum) statt zufälliger UUID.
struct RecurringOccurrenceKey: Hashable, Sendable, Codable {
    let commitmentID: UUID
    let scheduledDate: Date

    init(commitmentID: UUID, scheduledDate: Date, calendar: Calendar = .current) {
        self.commitmentID = commitmentID
        self.scheduledDate = calendar.startOfDay(for: scheduledDate)
    }
}

struct ScheduledRecurringOccurrence: Identifiable, Sendable, Equatable {
    enum MatchOrigin: Sendable, Equatable {
        /// Explizite Nutzerzuordnung: authoritative (§57).
        case explicitUserAssignment
        /// Heuristischer Match im Toleranzfenster.
        case heuristicMatch
        /// Fällig, aber nicht bezahlt.
        case open
    }

    let id: RecurringOccurrenceKey
    let commitmentID: UUID
    let scheduledDate: Date
    let expectedAmount: Decimal
    let currency: CurrencyCode
    let matchedTransactionID: UUID?
    let matchOrigin: MatchOrigin

    /// Fälligkeitstag liegt vor heute und der Termin ist nicht bezahlt.
    func isOverdue(now: Date, calendar: Calendar = .current) -> Bool {
        !isPaid && scheduledDate < calendar.startOfDay(for: now)
    }

    var isPaid: Bool { matchedTransactionID != nil }
}

/// Resolution eines Commitments für einen Zeitraum. Alle Beträge in der
/// Commitment-Währung: Währungstrennung passiert bei der Aggregation.
struct RecurringOccurrenceResolution: Sendable, Equatable {
    let scheduled: [ScheduledRecurringOccurrence]

    /// Fällig im Zeitraum (alle geplanten Vorkommen).
    var dueAmount: Decimal {
        scheduled.reduce(into: Decimal(0)) { $0 += $1.expectedAmount }
    }

    /// Bezahlt im Zeitraum (Vorkommen mit zugeordneter Transaktion).
    var paidAmount: Decimal {
        scheduled.filter(\.isPaid).reduce(into: Decimal(0)) { $0 += $1.expectedAmount }
    }

    /// Noch offen im Zeitraum.
    var openAmount: Decimal {
        dueAmount - paidAmount
    }

    var paidCount: Int {
        scheduled.filter(\.isPaid).count
    }

    var explicitlyAssignedCount: Int {
        scheduled.filter { $0.matchOrigin == .explicitUserAssignment }.count
    }

    /// Transaktionen, die im Zeitraum als Zahlung gelten (nach Datum sortiert).
    var paidTransactions: [Transaction] {
        scheduled
            .compactMap { occurrence in
                guard let transactionID = occurrence.matchedTransactionID else { return nil }
                return scheduledTransactionByID[transactionID]
            }
            .sorted { $0.displayDate < $1.displayDate }
    }

    /// Interne Lookup-Tabelle (nicht Teil der Equatable-Semantik).
    private var scheduledTransactionByID: [UUID: Transaction] = [:]

    init(scheduled: [ScheduledRecurringOccurrence], transactionsByID: [UUID: Transaction] = [:]) {
        self.scheduled = scheduled
        self.scheduledTransactionByID = transactionsByID
    }

    static func == (lhs: RecurringOccurrenceResolution, rhs: RecurringOccurrenceResolution) -> Bool {
        lhs.scheduled == rhs.scheduled
    }
}

extension RecurringOccurrenceResolver {

    /// Zeitraum, in dem die letzte reale Zahlung eines Zahlungsplans gesucht
    /// wird: der Monat `month` und die fünf davor. Übersicht und
    /// „Wiederkehrend" nutzen denselben Rückblick, damit beide dieselben
    /// Termine zeigen.
    static func latestPaymentPeriod(endingWith month: DateInterval, calendar: Calendar) -> DateInterval {
        let start = calendar.date(byAdding: .month, value: -5, to: month.start) ?? month.start
        return DateInterval(start: start, end: month.end)
    }

    /// So viele Tage bleibt ein unbezahlter Termin nach seinem Fälligkeitstag
    /// mindestens als „überfällig" in der Vorschau sichtbar, auch über den
    /// Monatswechsel hinweg.
    static let overdueGraceDays = 7

    /// Offene Vorkommen für „Anstehend": alle unbezahlten Termine bis `end`
    /// sowie überfällige des laufenden Monats und der letzten
    /// `overdueGraceDays` Tage. Ein fälliger, nicht bezahlter Termin
    /// verschwindet so nicht kommentarlos, und „Noch offen" (laufender Monat)
    /// enthält keinen Betrag, den die Liste nicht zeigt.
    ///
    /// Aufgelöst wird zusätzlich über `overdueGraceDays` Tage davor, damit
    /// eine kurz vor dem Termin eingegangene Zahlung ihn als bezahlt markiert.
    func openOccurrences(
        commitment: RecurringCommitment,
        explicitOccurrences: [RecurringOccurrence],
        allTransactions: [Transaction],
        now: Date,
        end: Date,
        calendar: Calendar = .current,
        latestPaymentDate: Date? = nil
    ) -> [ScheduledRecurringOccurrence] {
        let today = calendar.startOfDay(for: now)
        guard let graceStart = calendar.date(byAdding: .day, value: -Self.overdueGraceDays, to: today),
              let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: today)) else {
            return []
        }
        let visibleFrom = min(graceStart, monthStart)
        guard let resolveFrom = calendar.date(byAdding: .day, value: -Self.overdueGraceDays, to: visibleFrom),
              resolveFrom < end else {
            return []
        }
        return resolveOccurrences(
            commitment: commitment,
            explicitOccurrences: explicitOccurrences,
            allTransactions: allTransactions,
            period: DateInterval(start: resolveFrom, end: end),
            calendar: calendar,
            latestPaymentDate: latestPaymentDate
        )
        .scheduled
        .filter { !$0.isPaid && $0.scheduledDate >= visibleFrom }
    }

    /// Nächster offener Termin eines Zahlungsplans, wie ihn „Anstehend" in
    /// den Fixkosten zeigt: aus der letzten realen Zahlung (Rückblick: der
    /// laufende Monat und die fünf davor) fortgeschrieben statt aus der
    /// gespeicherten Planung, die nach einer Zahlung niemand weiterschaltet.
    /// Ohne kommenden Termin der zuletzt überfällige; `nil`, wenn der Plan
    /// nicht aktiv oder nicht planbar ist.
    func nextDueDate(
        commitment: RecurringCommitment,
        explicitOccurrences: [RecurringOccurrence],
        allTransactions: [Transaction],
        now: Date,
        calendar: Calendar = .current
    ) -> Date? {
        guard commitment.status == .active,
              let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now)),
              let monthEnd = calendar.date(byAdding: .month, value: 1, to: monthStart),
              let lookbackStart = calendar.date(byAdding: .month, value: -5, to: monthStart),
              let planningEnd = calendar.date(byAdding: .month, value: 13, to: now) else { return nil }
        let latestPayment = resolve(
            commitment: commitment,
            explicitOccurrences: explicitOccurrences,
            allTransactions: allTransactions,
            period: DateInterval(start: lookbackStart, end: monthEnd),
            calendar: calendar
        ).latestOccurrence
        guard commitment.nextExpectedDate != nil || latestPayment != nil else { return nil }
        let open = openOccurrences(
            commitment: commitment,
            explicitOccurrences: explicitOccurrences,
            allTransactions: allTransactions,
            now: now,
            end: planningEnd,
            calendar: calendar,
            latestPaymentDate: latestPayment
        )
        let today = calendar.startOfDay(for: now)
        return (open.first { $0.scheduledDate >= today } ?? open.first)?.scheduledDate
    }

    /// WP7 (§56-57): Occurrence-basierte Resolution eines Commitments.
    ///
    /// Heuristik-Regel: Kandidaten liegen in `period`; jede bezahlt das
    /// zeitlich nächste freie Vorkommen, höchstens einen halben Turnus
    /// entfernt. Eine Zahlung des vorigen Termins bezahlt so nie den nächsten.
    ///
    /// - Parameters:
    ///   - period: Zeitraum, für den geplante Vorkommen aufgelöst werden.
    ///   - latestPaymentDate: Datum der letzten bekannten realen Zahlung,
    ///     dient als Schedule-Seed, damit wöchentliche/monatliche Termine am
    ///     realen Rhythmus hängen (nicht an einem arbiträren Intervallstart).
    ///   - explicitOccurrences: alle manuellen Zuordnungen des Commitments.
    ///     Eine zugeordnete Buchung bezahlt nur ein Vorkommen dieses
    ///     Zeitraums, wenn sie selbst im Zeitraum liegt oder näher als einen
    ///     halben Turnus an einem seiner Termine (vorzeitige Zahlung über die
    ///     Zeitraumgrenze). Zuordnungen aus früheren Zyklen gehören zu deren
    ///     Terminen und markieren keinen aktuellen oder künftigen als bezahlt.
    func resolveOccurrences(
        commitment: RecurringCommitment,
        explicitOccurrences: [RecurringOccurrence],
        allTransactions: [Transaction],
        period: DateInterval,
        calendar: Calendar = .current,
        latestPaymentDate: Date? = nil
    ) -> RecurringOccurrenceResolution {
        // Transaktionen nach ID (keine Doppelvergabe möglich, §56), nur die
        // explizit zugeordneten; ein Index über alle Buchungen je Fixkost
        // kostete bei großen Beständen Sekunden.
        let explicitIDs = Set(explicitOccurrences.map(\.transactionID))
        let transactionsByID = explicitIDs.isEmpty ? [:] : Dictionary(
            allTransactions.lazy.filter { explicitIDs.contains($0.id) }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        // 1) Explizite Nutzerzuordnungen zuerst (authoritative, §57).
        //    Eine Transaktion zugeordnet: einmal.
        var explicitTxnIDs = Set<UUID>()
        for occurrence in explicitOccurrences {
            guard transactionsByID[occurrence.transactionID] != nil else { continue }
            explicitTxnIDs.insert(occurrence.transactionID)
        }

        // Heuristische Kandidaten: nur aus dem Zeitraum, ohne zugeordnete.
        let heuristicCandidates = RecurringPaymentMatcher.matchingTransactions(
            for: commitment,
            in: allTransactions,
            calendar: calendar
        )
        .filter { period.containsHalfOpen($0.displayDate) }
        .filter { !explicitTxnIDs.contains($0.id) }
        .sorted { $0.displayDate < $1.displayDate }

        // 2) Geplante Vorkommen im Zeitraum generieren. Seed: letzte reale
        //    Zahlung → nächster Turnus; sonst gespeicherte Planung.
        let stepWindow = Self.cadenceStepDays(for: commitment.cadence)
        let schedule = RecurringScheduleService()
        var planned = commitment
        var earlierDates: [Date] = []
        if let latestPaymentDate {
            planned.nextExpectedDate = schedule.seed(
                afterLatestPayment: latestPaymentDate,
                in: period,
                cadence: commitment.cadence,
                calendar: calendar
            ) ?? commitment.nextExpectedDate
            // Auch die früheren Termine bis zur ersten Zahlung im Zeitraum:
            // Ohne sie bezahlte deren Zahlung einen späteren Termin.
            let firstPayment = (explicitTxnIDs.compactMap { transactionsByID[$0]?.displayDate }
                .filter(period.containsHalfOpen) + heuristicCandidates.map(\.displayDate)).min()
            if period.containsHalfOpen(latestPaymentDate), let firstPayment {
                earlierDates = schedule.occurrences(
                    before: latestPaymentDate,
                    notBefore: max(period.start, firstPayment.addingTimeInterval(-stepWindow / 2)),
                    cadence: commitment.cadence,
                    calendar: calendar
                )
            }
        }
        let scheduledDates = earlierDates + schedule.occurrences(
            for: planned,
            in: period,
            calendar: calendar
        )

        // Zuordnung: jede explizite Transaktion auf das zeitlich nächste
        // FREIE geplante Vorkommen im Zeitraum. Liegt die Buchung im
        // Zeitraum, ist die Nutzer-Entscheidung authoritative, ohne
        // Toleranz-Limit (anders als bei der Heuristik). Eine Buchung
        // außerhalb des Zeitraums gehört zu einem Termin außerhalb, es sei
        // denn, ein Termin des Zeitraums liegt ihr näher als ein halber
        // Turnus: Bei genau einem Turnus Abstand ist sie die Zahlung des
        // Vortermins, nicht die des nächsten.
        var assignedExplicit: [RecurringOccurrenceKey: UUID] = [:]
        for transactionID in explicitTxnIDs.sorted(by: {
            (transactionsByID[$0]?.displayDate ?? .distantPast)
                < (transactionsByID[$1]?.displayDate ?? .distantPast)
        }) {
            guard let txn = transactionsByID[transactionID] else { continue }
            let isInPeriod = period.containsHalfOpen(txn.displayDate)
            let candidates = scheduledDates
                .filter { date in
                    assignedExplicit[RecurringOccurrenceKey(
                        commitmentID: commitment.id,
                        scheduledDate: date,
                        calendar: calendar
                    )] == nil
                }
                .filter { isInPeriod || abs($0.distance(to: txn.displayDate)) < stepWindow / 2 }
                .sorted { abs($0.distance(to: txn.displayDate)) < abs($1.distance(to: txn.displayDate)) }
            if let nearest = candidates.first {
                assignedExplicit[RecurringOccurrenceKey(
                    commitmentID: commitment.id,
                    scheduledDate: nearest,
                    calendar: calendar
                )] = transactionID
            }
        }

        // 3) Heuristik für verbleibende offene Vorkommen: das jeweils engste
        //    Paar aus Termin und Zahlung zuerst, höchstens einen halben Turnus
        //    auseinander. Bei einem ganzen Turnus Abstand ist es die Zahlung
        //    des Vortermins. Jede Transaktion nur einmal (§56).
        var assignedHeuristic: [RecurringOccurrenceKey: UUID] = [:]
        var usedTransactionIDs = Set<UUID>()
        let pairs = scheduledDates.flatMap { date in
            let key = RecurringOccurrenceKey(commitmentID: commitment.id, scheduledDate: date, calendar: calendar)
            return assignedExplicit[key] != nil ? [] : heuristicCandidates.map { txn in
                (key: key, transactionID: txn.id, distance: abs(txn.displayDate.distance(to: date)))
            }
        }
        for pair in pairs.filter({ $0.distance <= stepWindow / 2 }).sorted(by: { $0.distance < $1.distance })
        where assignedHeuristic[pair.key] == nil && usedTransactionIDs.insert(pair.transactionID).inserted {
            assignedHeuristic[pair.key] = pair.transactionID
        }

        // 4) Resultat aufbauen.
        let scheduled: [ScheduledRecurringOccurrence] = scheduledDates.map { date in
            let key = RecurringOccurrenceKey(
                commitmentID: commitment.id,
                scheduledDate: date,
                calendar: calendar
            )
            if let txnID = assignedExplicit[key] {
                return ScheduledRecurringOccurrence(
                    id: key,
                    commitmentID: commitment.id,
                    scheduledDate: date,
                    expectedAmount: commitment.expectedAmount,
                    currency: commitment.currency,
                    matchedTransactionID: txnID,
                    matchOrigin: .explicitUserAssignment
                )
            }
            if let txnID = assignedHeuristic[key] {
                return ScheduledRecurringOccurrence(
                    id: key,
                    commitmentID: commitment.id,
                    scheduledDate: date,
                    expectedAmount: commitment.expectedAmount,
                    currency: commitment.currency,
                    matchedTransactionID: txnID,
                    matchOrigin: .heuristicMatch
                )
            }
            return ScheduledRecurringOccurrence(
                id: key,
                commitmentID: commitment.id,
                scheduledDate: date,
                expectedAmount: commitment.expectedAmount,
                currency: commitment.currency,
                matchedTransactionID: nil,
                matchOrigin: .open
            )
        }

        // Lookup für `paidTransactions`: explizit zugeordnete UND heuristisch
        // erkannte Zahlungen. Fehlten die heuristischen, gälte ein Termin als
        // bezahlt, während „Letzte Zahlungen“ leer bliebe.
        var paidByID = transactionsByID
        let heuristicIDs = Set(assignedHeuristic.values)
        for txn in heuristicCandidates where heuristicIDs.contains(txn.id) {
            paidByID[txn.id] = txn
        }

        return RecurringOccurrenceResolution(
            scheduled: scheduled,
            transactionsByID: paidByID
        )
    }

    private static func cadenceStepDays(for cadence: RecurringCommitment.Cadence) -> TimeInterval {
        switch cadence {
        case .weekly: 7 * 86_400
        case .monthly: 31 * 86_400
        case .quarterly: 92 * 86_400
        case .yearly: 366 * 86_400
        }
    }
}
