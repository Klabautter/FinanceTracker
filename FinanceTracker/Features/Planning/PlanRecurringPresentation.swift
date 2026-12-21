import Foundation

/// „Wiederkehrend“ im Plan-Tab (iPhone): was in diesem Monat noch offen ist
/// und was schon erledigt wurde. Gezählt werden einzelne Termine, nicht
/// Zahlungspläne: Ein wöchentlicher Plan hat mehrere pro Monat.
///
/// Reine Aufbereitung des geladenen `FixkostenModel`; Zuordnung und
/// Fälligkeit stammen unverändert aus dessen Resolutions.
struct PlanRecurringPresentation {
    /// Eine erledigte Zahlung mit ihrem tatsächlichen Umsatz (Betrag,
    /// Buchungsdatum und Währung der Buchung, nicht die des Plans).
    struct SettledItem: Identifiable, Sendable {
        let commitment: RecurringCommitment
        let transaction: Transaction
        var id: String { commitment.id.uuidString + "|" + transaction.id.uuidString }
    }

    /// Erledigte Zahlungen eines Buchungstags.
    struct SettledDay: Identifiable, Sendable {
        /// Tagesbeginn des Buchungstags.
        let date: Date
        let items: [SettledItem]
        var id: Date { date }
    }

    /// Überfälliges zuerst, dann nach Tag, zuletzt Offenes ohne Termin.
    /// Termine des Folgemonats nur, wenn in diesem Monat nichts mehr offen ist.
    let upcoming: [FixkostenPresentation.UpcomingSection]
    /// Neuester Buchungstag zuerst.
    let settledDays: [SettledDay]
    /// Anzahl der Einträge in `settledDays`.
    let paidCount: Int
    /// Erledigte plus noch offene Termine dieses Monats, einschließlich
    /// überfälliger aus dem Vormonat. Gleich `paidCount` nur, wenn nichts
    /// mehr offen ist.
    let dueCount: Int

    @MainActor
    init(
        model: FixkostenModel,
        limit: Int = 6,
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        guard let month = calendar.dateInterval(of: .month, for: now) else {
            upcoming = []
            settledDays = []
            paidCount = 0
            dueCount = 0
            return
        }

        var settled: [SettledItem] = []
        var settledKeys: Set<RecurringOccurrenceKey> = []
        var open: [RecurringOccurrenceKey: OpenItem] = [:]
        var undated: [RecurringCommitment] = []
        var undatedCount = 0

        for commitment in model.commitments where commitment.status == .active {
            guard let resolution = model.currentPeriodResolutions[commitment.id] else { continue }
            let transactions = Dictionary(
                resolution.paidTransactions.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            // Ohne geplanten Termin und ohne Zahlung ist nur bekannt, dass
            // etwas offen ist, nicht wann: kein erfundenes Datum zeigen.
            let hasKnownDate = commitment.nextExpectedDate != nil
                || model.latestOccurrenceDates[commitment.id] != nil
            var openWithoutDate = 0

            for occurrence in resolution.scheduled where month.containsHalfOpen(occurrence.scheduledDate) {
                let key = Self.key(commitment, occurrence.scheduledDate, calendar)
                if let id = occurrence.matchedTransactionID, let transaction = transactions[id] {
                    settled.append(SettledItem(commitment: commitment, transaction: transaction))
                    settledKeys.insert(key)
                } else if hasKnownDate {
                    open[key] = OpenItem(commitment: commitment, date: occurrence.scheduledDate)
                } else {
                    openWithoutDate += 1
                }
            }
            if openWithoutDate > 0 {
                undated.append(commitment)
                undatedCount += openWithoutDate
            }
        }

        // Überfälliges aus dem Vormonat und Termine des Folgemonats kennt nur
        // die 30-Tage-Vorschau. Gleiche Termine fallen über den Key zusammen.
        for entry in model.upcomingWithin30Days {
            let key = Self.key(entry.commitment, entry.scheduledDate, calendar)
            guard !settledKeys.contains(key), open[key] == nil else { continue }
            open[key] = OpenItem(commitment: entry.commitment, date: entry.scheduledDate)
        }

        let openUntilMonthEnd = open.values.filter { $0.date < month.end }
        let isMonthOpen = !undated.isEmpty || openUntilMonthEnd.contains { $0.date >= month.start }
        let visible = (isMonthOpen ? openUntilMonthEnd : Array(open.values)).sorted(by: Self.isBefore)

        upcoming = Self.sections(
            dated: visible,
            undated: undated,
            limit: limit,
            today: calendar.startOfDay(for: now),
            calendar: calendar,
            nextDate: { model.nextExpectedDates[$0.id] ?? $0.nextExpectedDate },
            resolution: { model.currentPeriodResolutions[$0.id] }
        )
        settledDays = Self.days(for: settled, calendar: calendar)
        paidCount = settled.count
        dueCount = settled.count + openUntilMonthEnd.count + undatedCount
    }

    // MARK: - Private

    private struct OpenItem {
        let commitment: RecurringCommitment
        let date: Date
    }

    private static func key(
        _ commitment: RecurringCommitment,
        _ date: Date,
        _ calendar: Calendar
    ) -> RecurringOccurrenceKey {
        RecurringOccurrenceKey(commitmentID: commitment.id, scheduledDate: date, calendar: calendar)
    }

    private static func isBefore(_ lhs: OpenItem, _ rhs: OpenItem) -> Bool {
        if lhs.date != rhs.date { return lhs.date < rhs.date }
        return isOrdered(lhs.commitment, rhs.commitment)
    }

    /// Name, bei gleichem Namen die ID: gleiche Daten, gleiche Reihenfolge.
    private static func isOrdered(_ lhs: RecurringCommitment, _ rhs: RecurringCommitment) -> Bool {
        let order = lhs.name.localizedStandardCompare(rhs.name)
        return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
    }

    private static func sections(
        dated: [OpenItem],
        undated: [RecurringCommitment],
        limit: Int,
        today: Date,
        calendar: Calendar,
        nextDate: (RecurringCommitment) -> Date?,
        resolution: (RecurringCommitment) -> RecurringOccurrenceResolution?
    ) -> [FixkostenPresentation.UpcomingSection] {
        func item(_ commitment: RecurringCommitment, date: Date?) -> FixkostenPresentation.MobileItem {
            FixkostenPresentation.MobileItem(
                row: FixkostenOverviewRow(
                    commitment: commitment,
                    resolution: resolution(commitment),
                    nextDate: nextDate(commitment)
                ),
                date: date
            )
        }

        // `MobileItem` trägt die ID des Plans. Mehrere überfällige Termine
        // desselben Plans stehen deshalb als eine Zeile mit dem ältesten
        // Datum; `dueCount` zählt sie alle.
        var overdueIDs: Set<RecurringCommitment.ID> = []
        let overdue = dated
            .filter { $0.date < today && overdueIDs.insert($0.commitment.id).inserted }
            .map { item($0.commitment, date: $0.date) }
        let scheduled = dated
            .filter { $0.date >= today }
            .map { item($0.commitment, date: $0.date) }
        let withoutDate = undated.sorted(by: isOrdered).map { item($0, date: nil) }

        let visibleLimit = max(0, limit)
        let visibleOverdue = Array(overdue.prefix(visibleLimit))
        let visibleRest = Array((scheduled + withoutDate).prefix(visibleLimit - visibleOverdue.count))

        var sections: [FixkostenPresentation.UpcomingSection] = []
        if !visibleOverdue.isEmpty {
            sections.append(.init(kind: .overdue, items: visibleOverdue))
        }
        sections += FixkostenPresentation.daySections(for: visibleRest, calendar: calendar)
        return sections
    }

    private static func days(for items: [SettledItem], calendar: Calendar) -> [SettledDay] {
        Dictionary(grouping: items) { calendar.startOfDay(for: $0.transaction.displayDate) }
            .map { date, items in
                SettledDay(date: date, items: items.sorted { lhs, rhs in
                    if lhs.commitment.id != rhs.commitment.id { return isOrdered(lhs.commitment, rhs.commitment) }
                    return lhs.id < rhs.id
                })
            }
            .sorted { $0.date > $1.date }
    }
}
