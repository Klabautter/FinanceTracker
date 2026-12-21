import Foundation

/// Geld-Ströme eines Zeitraums: was gebucht ist und was laut bestätigten
/// Zahlungsplänen noch aussteht. Reine Daten, aus dem injizierten `now`
/// berechnet. Der Plan (`SpendingPlan`) stellt ihnen den Betrag gegenüber.
struct ForecastSnapshot: Sendable, Equatable {
    let period: DateInterval

    let realizedIncome: Decimal
    /// Im Zeitraum fällige, noch nicht eingegangene Einnahmen.
    let expectedIncome: Decimal

    /// Gebuchte Ausgaben bis Ende des heutigen Tages, Erstattungen abgezogen.
    let realizedSpending: Decimal
    /// Im Zeitraum fällige, noch nicht bezahlte Ausgaben. Budgets mindern
    /// sie nicht: Der Betrag im Plan umfasst die Budgets bereits.
    let openFixedCosts: Decimal

    /// Rest-Tage inklusive heute, mindestens 1.
    let daysRemaining: Int

    /// Währungen aus Transaktionen oder Zahlungsplänen, deren Beträge nicht
    /// in den Summen stecken.
    let foreignCurrenciesExcluded: [CurrencyCode]

    /// Zahlungspläne mit offenem Termin im Zeitraum (beide Richtungen).
    let openCommitmentIDs: Set<UUID>

    /// Beiträge je Händler bzw. Zahlungsplan, in der Basiswährung. Einnahmen
    /// positiv, Ausgaben negativ; Einnahmen enthalten auch die erwarteten.
    struct Breakdown: Sendable, Equatable {
        var income: [String: Decimal] = [:]
        var spending: [String: Decimal] = [:]
        var fixedCosts: [String: Decimal] = [:]
    }

    let breakdown: Breakdown

    /// Eingegangene und im Zeitraum noch erwartete Einnahmen.
    var totalIncome: Decimal { realizedIncome + expectedIncome }
}

/// Deterministische Berechnung der Ströme eines Zeitraums (WP7).
///
/// Jede Zahlung zählt genau einmal: bezahlte Termine als gebuchte Ausgabe,
/// unbezahlte als offene. Jährliche und quartalsweise Zahlungspläne zählen
/// nur in Zeiträumen, in denen wirklich ein Termin liegt.
///
/// Currency Safety: Nur Zahlungspläne in `baseCurrency` fließen in die
/// Summen; Fremdwährungen werden gemeldet (`foreignCurrenciesExcluded`).
struct ForecastService: Sendable {
    private let scheduleService = RecurringScheduleService()
    private let occurrenceResolver = RecurringOccurrenceResolver()

    /// - Parameters:
    ///   - transactions: Buchungen mindestens des Zeitraums; ältere dürfen
    ///     dabei sein und zählen nur für explizit zugeordnete Zahlungen.
    ///   - incomeStartingPeriod: Zahlungsplan, dessen Eingang den Zeitraum
    ///     eröffnet hat. Sein nächster Termin beendet ihn und gehört auch
    ///     verspätet zum Folgezeitraum, zählt hier also nicht als erwartet.
    ///   - amounts: Testweise geänderte Beträge offener Termine („Was wäre,
    ///     wenn"); der Abgleich mit Zahlungen nutzt weiter den Betrag des Plans.
    func forecast(
        period: DateInterval,
        transactions: [Transaction],
        commitments: [RecurringCommitment],
        explicitOccurrences: [RecurringOccurrence] = [],
        latestOccurrences: [UUID: Date] = [:],
        incomeStartingPeriod: UUID? = nil,
        amounts: [UUID: Decimal] = [:],
        baseCurrency: CurrencyCode,
        calendar: Calendar = .current,
        now: Date = Date(),
        currencyConverter: CurrencyConverter = CurrencyConverter()
    ) -> ForecastSnapshot {
        PerfSignpost.measure("ForecastCompute") {
            forecastBody(
                period: period,
                transactions: transactions,
                commitments: commitments,
                explicitOccurrences: explicitOccurrences,
                latestOccurrences: latestOccurrences,
                incomeStartingPeriod: incomeStartingPeriod,
                amounts: amounts,
                baseCurrency: baseCurrency,
                calendar: calendar,
                now: now,
                currencyConverter: currencyConverter
            )
        }
    }

    private func forecastBody(
        period: DateInterval,
        transactions: [Transaction],
        commitments: [RecurringCommitment],
        explicitOccurrences: [RecurringOccurrence],
        latestOccurrences: [UUID: Date],
        incomeStartingPeriod: UUID?,
        amounts: [UUID: Decimal],
        baseCurrency: CurrencyCode,
        calendar: Calendar,
        now: Date,
        currencyConverter: CurrencyConverter
    ) -> ForecastSnapshot {
        let policy = CashflowPolicy.shared

        // „Realisiert" heißt: bis Ende des heutigen Tages, wie im
        // Ausgabenverlauf der Übersicht. Spätere Buchungen zählen erst, wenn
        // sie fällig sind; bis dahin gilt der geplante Termin.
        let startOfToday = calendar.startOfDay(for: now)
        let startOfTomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? now
        let assignedIDs = Set(explicitOccurrences.map(\.transactionID))
        let effective = transactions.filter { txn in
            txn.status.isEffective
                && txn.displayDate < startOfTomorrow
                && (period.containsHalfOpen(txn.displayDate) || assignedIDs.contains(txn.id))
        }

        // 1) Realisierte Ströme
        var breakdown = ForecastSnapshot.Breakdown()
        var realizedIncome: Decimal = 0
        var realizedSpending: Decimal = 0
        var excludedCurrencies = Set<CurrencyCode>()
        for txn in effective where period.containsHalfOpen(txn.displayDate) {
            guard !policy.isExcluded(txn) else { continue }
            switch policy.contribution(for: txn) {
            case .income(let delta):
                if let rate = currencyConverter.rate(for: txn, to: baseCurrency) {
                    let amount = delta * rate
                    realizedIncome += amount
                    breakdown.income[txn.effectiveMerchantName, default: 0] += amount
                } else {
                    excludedCurrencies.insert(txn.amount.currency)
                }
            case .spending(let delta):
                if let rate = currencyConverter.rate(for: txn, to: baseCurrency) {
                    let amount = delta * rate
                    realizedSpending += amount
                    breakdown.spending[txn.effectiveMerchantName, default: 0] -= amount
                } else {
                    excludedCurrencies.insert(txn.amount.currency)
                }
            case .neutral:
                break
            }
        }

        // 2) Offene Termine der Zahlungspläne in der Basiswährung
        let occurrencesByCommitment = Dictionary(grouping: explicitOccurrences, by: \.commitmentID)
        let active = commitments.filter { $0.status == .active }
        var openFixedCosts: Decimal = 0
        var expectedIncome: Decimal = 0
        var openCommitmentIDs = Set<UUID>()
        for commitment in active where commitment.currency == baseCurrency && commitment.id != incomeStartingPeriod {
            let openCount = openOccurrenceCount(
                of: commitment,
                explicitOccurrences: occurrencesByCommitment[commitment.id] ?? [],
                latestOccurrence: latestOccurrences[commitment.id],
                transactions: effective,
                period: period,
                calendar: calendar
            )
            guard openCount > 0 else { continue }
            let open = Decimal(openCount) * (amounts[commitment.id] ?? commitment.expectedAmount)
            openCommitmentIDs.insert(commitment.id)
            switch commitment.direction {
            case .expense:
                openFixedCosts += open
                breakdown.fixedCosts[commitment.name, default: 0] -= open
            case .income:
                expectedIncome += open
                breakdown.income[commitment.name, default: 0] += open
            }
        }

        // 3) Fremdwährungs-Pläne werden gemeldet, nie still ausgelassen.
        excludedCurrencies.formUnion(active.filter { $0.currency != baseCurrency }.map(\.currency))

        let daysLeft = calendar.dateComponents(
            [.day], from: startOfToday, to: calendar.startOfDay(for: period.end)
        ).day ?? 1

        return ForecastSnapshot(
            period: period,
            realizedIncome: realizedIncome,
            expectedIncome: expectedIncome,
            realizedSpending: realizedSpending,
            openFixedCosts: openFixedCosts,
            daysRemaining: max(1, daysLeft),
            foreignCurrenciesExcluded: excludedCurrencies.sorted { $0.rawValue < $1.rawValue },
            openCommitmentIDs: openCommitmentIDs,
            breakdown: breakdown
        )
    }

    /// Fällige, unbezahlte Termine. Termine und Zahlungen löst
    /// derselbe `RecurringOccurrenceResolver` auf wie in „Wiederkehrend".
    /// Ohne gespeicherten Termin und ohne Zahlung ist nichts planbar → 0.
    private func openOccurrenceCount(
        of commitment: RecurringCommitment,
        explicitOccurrences: [RecurringOccurrence],
        latestOccurrence: Date?,
        transactions: [Transaction],
        period: DateInterval,
        calendar: Calendar
    ) -> Int {
        // Die erste Zahlung im Zeitraum verankert den Turnus: Vom letzten
        // Termin aus fehlten bei wöchentlichen Plänen die früheren, deren
        // Zahlungen dann spätere Termine als bezahlt markierten.
        let firstPayment = occurrenceResolver.resolve(
            commitment: commitment,
            explicitOccurrences: explicitOccurrences,
            allTransactions: transactions,
            period: period,
            calendar: calendar
        ).matchedTransactions.first?.displayDate

        var planned = commitment
        if let stored = commitment.nextExpectedDate {
            if stored >= period.start { planned.nextExpectedDate = min(stored, firstPayment ?? stored) }
        } else if let firstPayment {
            planned.nextExpectedDate = firstPayment
        } else if let latestOccurrence {
            planned.nextExpectedDate = scheduleService.seed(
                afterLatestPayment: latestOccurrence,
                in: period,
                cadence: commitment.cadence,
                calendar: calendar
            ) ?? latestOccurrence
        } else {
            return 0
        }
        let resolution = occurrenceResolver.resolveOccurrences(
            commitment: planned,
            explicitOccurrences: explicitOccurrences,
            allTransactions: transactions,
            period: period,
            calendar: calendar
        )
        return resolution.scheduled.count - resolution.paidCount
    }
}

/// Ein „Was wäre, wenn": Zahlungspläne, die testweise wegfallen, und
/// solche mit testweise geändertem Betrag. Nichts davon wird gespeichert.
struct ForecastWhatIfScenario: Sendable, Equatable {
    var paused: Set<UUID> = []
    /// Neuer Betrag je Plan (positiv; die Richtung des Plans bleibt).
    var amounts: [UUID: Decimal] = [:]

    var isEmpty: Bool { paused.isEmpty && amounts.isEmpty }

    /// Um wie viel sich die Ausgaben eines typischen Monats ändern (negativ
    /// = weniger Ausgaben), turnusbereinigt: eine jährliche Zahlung zählt
    /// mit einem Zwölftel. Nur Ausgaben-Pläne in der Basiswährung; Pläne in
    /// anderer Währung werden ohne Kurs nicht geraten (#19).
    func monthlySpendingDelta(
        commitments: [RecurringCommitment],
        baseCurrency: CurrencyCode,
        converter: CurrencyConverter
    ) -> Decimal {
        let schedule = RecurringScheduleService()
        var delta: Decimal = 0
        for commitment in commitments where commitment.direction == .expense {
            let divisor = schedule.monthlyEquivalentDivisor(cadence: commitment.cadence)
            guard divisor != 0 else { continue }
            let change: Decimal
            if paused.contains(commitment.id) {
                change = -commitment.expectedAmount
            } else if let amount = amounts[commitment.id], amount > 0 {
                change = amount - commitment.expectedAmount
            } else {
                continue
            }
            guard let converted = converter.convert(
                Money(amount: change / divisor, currency: commitment.currency), to: baseCurrency
            ) else { continue }
            delta += converted.amount
        }
        return delta
    }
}

