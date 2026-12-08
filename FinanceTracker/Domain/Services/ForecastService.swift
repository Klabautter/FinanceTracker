import Foundation

/// Forecast / „Noch verfügbar" (Roadmap #120–127, WP7).
///
/// Der Snapshot ist pure data: `daysRemaining` wird im Service aus dem
/// injizierten `now` berechnet (kein `Date()` in computed properties).
struct ForecastSnapshot: Sendable, Equatable {
    enum Confidence: String, Sendable {
        case high
        case medium
        case low
    }

    let period: DateInterval
    let confidence: Confidence

    let realizedIncome: Decimal
    let expectedIncome: Decimal

    /// Informative Aufteilung des bereits realisierten Verbrauchs.
    let realizedFixedCosts: Decimal
    let realizedVariableSpending: Decimal

    /// Offene (noch nicht bezahlte, geplante) Fixkosten, die NICHT von
    /// einem Budget abgedeckt sind (Roadmap #124: durch Budgets gedeckte
    /// Fixkosten zählt die Budget-Reservation, keine Doppelzählung).
    /// Occurrences-basiert: jährliche/quartalsweise Commitments zählen nur
    /// in Perioden, in denen sie tatsächlich fällig sind.
    let expectedFixedCosts: Decimal
    let remainingBudgetReservation: Decimal

    let plannedSavings: Decimal

    let availableAmount: Decimal
    let availablePerDay: Decimal

    /// Deterministisch aus dem injizierten `now` berechnet (WP7).
    let daysRemaining: Int

    /// Währungen aus Transaktionen, Budgetfortschritten oder Commitments,
    /// deren Beträge mangels passendem Kurs nicht in die Summen eingehen.
    let foreignCurrenciesExcluded: [CurrencyCode]

    /// Je reservierendem Budget (aktiv, im Forecast, Periode überlappt die
    /// Prognoseperiode): welcher Teil seines Rests in diese Periode fällt.
    /// Budgets mit abweichender Periode (Gehaltszyklus, Monatsbeginn ≠ 1.)
    /// werden anteilig reserviert statt still zu entfallen.
    var budgetReservations: [ForecastBudgetReservation] = []
    /// Aktive Forecast-Budgets, deren aufgelöste Periode die Prognose-
    /// periode gar nicht berührt: Sie reservieren nichts.
    var budgetIDsOutsidePeriod: [UUID] = []

    /// Mindestens ein Budget ist nur anteilig reserviert.
    var hasProratedBudgetReservations: Bool {
        budgetReservations.contains(where: \.isProrated)
    }
}

/// Anteil eines Budget-Rests an der Prognoseperiode (Basiswährung).
struct ForecastBudgetReservation: Sendable, Equatable {
    let budgetID: UUID
    /// Rest des Budgets bis zum Ende SEINER Periode, umgerechnet.
    let remaining: Decimal
    /// Davon in der Prognoseperiode reserviert (vor der Überlappungs-
    /// bereinigung zwischen Budgets mit gemeinsamem Scope).
    let reserved: Decimal
    /// Tage des verbleibenden Budgetzeitraums innerhalb der Prognose-
    /// periode bzw. insgesamt. Beide 0 = voller Rest (identische Periode
    /// oder Budget endet in der Prognoseperiode); 0 von 1 = Budget-
    /// zeitraum bereits abgelaufen.
    let daysInPeriod: Int
    let daysRemaining: Int

    var isProrated: Bool { reserved != remaining }
}

/// Deterministischer Forecast-Service (#122–125, WP7).
///
/// Formel (ohne Doppelzählung):
///   available = realizedIncome + expectedIncome
///             − realizedSpending (alles, inkl. bezahlter Fixkosten)
///             − openScheduledFixedCostsNotCoveredByBudgets
///               (occurrences-basiert: nur tatsächlich fällige Termine)
///             − remainingBudgetReservation
///
/// P2 Sparziele: Budgets mit targetAmount fließen über
/// remainingBudgetReservation ein (ihr Rest = Gespartes). `plannedSavings`
/// bleibt bewusst 0: eine zusätzliche Spar-Reservation würde doppelt
/// zählen. Sparziele brauchen keine eigene Forecast-Zeile.
///
/// Doppelzählungs-Policy (§63): Ein wiederkehrendes Commitment, dessen
/// Kategorie von einem aktivierten Budget abgedeckt ist, wird über die
/// Budget-Reservation (remaining) abgesichert: die offene Zahlung geht
/// NICHT zusätzlich in expectedFixedCosts ein. Bereits bezahlte
/// recurring-Zahlungen fließen ausschließlich über realizedSpending.
///
/// Currency Safety: Nur Commitments in `baseCurrency` fließen in die
/// Summen; Fremdwährungen werden gemeldet (`foreignCurrenciesExcluded`).
struct ForecastService: Sendable {
    private let scheduleService = RecurringScheduleService()
    private let occurrenceResolver = RecurringOccurrenceResolver()

    func forecast(
        period: DateInterval,
        transactions: [Transaction],
        budgets: [Budget],
        budgetProgresses: [BudgetProgress],
        commitments: [RecurringCommitment],
        explicitOccurrences: [RecurringOccurrence] = [],
        latestOccurrences: [UUID: Date] = [:],
        baseCurrency: CurrencyCode,
        calendar: Calendar = .current,
        now: Date = Date(),
        currencyConverter: CurrencyConverter = CurrencyConverter()
    ) -> ForecastSnapshot {
        PerfSignpost.measure("ForecastCompute") {
            forecastBody(
                period: period,
                transactions: transactions,
                budgets: budgets,
                budgetProgresses: budgetProgresses,
                commitments: commitments,
                explicitOccurrences: explicitOccurrences,
                latestOccurrences: latestOccurrences,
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
        budgets: [Budget],
        budgetProgresses: [BudgetProgress],
        commitments: [RecurringCommitment],
        explicitOccurrences: [RecurringOccurrence],
        latestOccurrences: [UUID: Date],
        baseCurrency: CurrencyCode,
        calendar: Calendar,
        now: Date,
        currencyConverter: CurrencyConverter
    ) -> ForecastSnapshot {
        let policy = CashflowPolicy.shared

        // „Realisiert" heißt: bis heute. Zukunftsbuchungen (z. B. Gehalt am
        // Monatsende) fließen über expectedIncome/expectedFixedCosts ein.
        let monthTxns = transactions.filter { txn in
            txn.status.isEffective
                && period.containsHalfOpen(txn.displayDate)
                && txn.displayDate <= now
        }

        // 1) Realisierte Ströme
        var realizedIncome: Decimal = 0
        var realizedSpending: Decimal = 0
        var excludedCurrencies = Set<CurrencyCode>()
        for txn in monthTxns {
            guard !policy.isExcluded(txn) else { continue }
            switch policy.contribution(for: txn) {
            case .income(let delta):
                if let rate = currencyConverter.rate(for: txn, to: baseCurrency) {
                    realizedIncome += delta * rate
                } else {
                    excludedCurrencies.insert(txn.amount.currency)
                }
            case .spending(let delta):
                if let rate = currencyConverter.rate(for: txn, to: baseCurrency) {
                    realizedSpending += delta * rate
                } else {
                    excludedCurrencies.insert(txn.amount.currency)
                }
            case .neutral:
                break
            }
        }

        // 2) Scheduled Fixkosten (WP7): occurrences-basiert statt roher
        //    erwarteter Beträge. Jährliche/quartalsweise Commitments zählen
        //    nur, wenn in dieser Periode wirklich ein Termin liegt.
        let occurrencesByCommitment = Dictionary(
            grouping: explicitOccurrences,
            by: \.commitmentID
        )

        let activeExpenseCommitments = commitments.filter {
            $0.status == .active && $0.direction == .expense && $0.currency == baseCurrency
        }
        let activeIncomeCommitments = commitments.filter {
            $0.status == .active && $0.direction == .income && $0.currency == baseCurrency
        }

        // Budgets mit eigener Periode (Gehaltszyklus, Monatsbeginn ≠ 1.)
        // reservieren anteilig, statt still zu entfallen: Überlappung statt
        // Gleichheit der Perioden.
        let forecastBudgets = budgetProgresses.filter { progress in
            let budget = progress.budget
            return budget.enabled
                && budget.includeInForecast
                && budget.currency == progress.currency
        }
        let reservingProgresses = forecastBudgets.filter { progress in
            progress.period.start < period.end && progress.period.end > period.start
        }
        let budgetIDsOutsidePeriod = forecastBudgets
            .filter { progress in
                !(progress.period.start < period.end && progress.period.end > period.start)
            }
            .map(\.budget.id)
        for progress in reservingProgresses {
            excludedCurrencies.formUnion(progress.excludedCurrencies)
        }
        var budgetReservations: [ForecastBudgetReservation] = []
        let convertedReservations: [(progress: BudgetProgress, amount: Decimal)] = reservingProgresses.compactMap { progress in
            guard let converted = currencyConverter.convert(
                Money(amount: progress.remaining, currency: progress.currency),
                to: baseCurrency
            ) else {
                excludedCurrencies.insert(progress.currency)
                return nil
            }
            let share = reservationShare(
                budgetPeriod: progress.period,
                forecastPeriod: period,
                now: now,
                calendar: calendar
            )
            let reserved: Decimal
            if share.daysRemaining == 0 {
                reserved = converted.amount
            } else {
                reserved = Self.roundedMoney(
                    converted.amount * Decimal(share.daysInPeriod) / Decimal(share.daysRemaining)
                )
            }
            budgetReservations.append(ForecastBudgetReservation(
                budgetID: progress.budget.id,
                remaining: converted.amount,
                reserved: reserved,
                daysInPeriod: share.daysInPeriod,
                daysRemaining: share.daysRemaining
            ))
            return (progress, reserved)
        }

        var realizedFixed: Decimal = 0
        var openFixedNotInBudget: Decimal = 0
        // Was der Budget-Rest an offenen Fixkosten noch decken kann. Budgets
        // mit überlappendem Scope reservieren denselben Umschlag, deshalb
        // zählt je Gruppe nur der größte Rest (wie bei der Reservation).
        let reservationGroups = reservationComponents(convertedReservations)
        var coverageLeft = reservationGroups.map { group in
            group.map { convertedReservations[$0].amount }.max() ?? 0
        }

        for commitment in activeExpenseCommitments {
            let dueCount = scheduledOccurrenceCount(
                commitment: commitment,
                latestOccurrence: latestOccurrences[commitment.id],
                period: period,
                calendar: calendar
            )
            guard dueCount > 0 else { continue }

            // WP7 (§60): Dieselbe Occurrence-Resolution wie Fixkosten-UI.
            let resolution = occurrenceResolver.resolveOccurrences(
                commitment: commitment,
                explicitOccurrences: occurrencesByCommitment[commitment.id] ?? [],
                allTransactions: monthTxns,
                period: period,
                calendar: calendar,
                latestPaymentDate: latestOccurrences[commitment.id]
            )
            let paidCount = resolution.paidCount
            let paidAmount = min(Decimal(paidCount), Decimal(dueCount)) * commitment.expectedAmount
            let openAmount = max(0, Decimal(dueCount - min(dueCount, paidCount))) * commitment.expectedAmount

            // Offen + Budget-abgedeckt → durch remainingBudgetReservation
            // abgedeckt (#124: keine Doppelzählung), aber nur bis zur Höhe
            // des Rests: Was darüber liegt, bleibt eine offene Fixkost.
            var uncoveredOpen = openAmount
            if let categoryID = commitment.categoryID {
                for (groupIndex, group) in reservationGroups.enumerated() where uncoveredOpen > 0 {
                    let covers = group.contains { index in
                        let budget = convertedReservations[index].progress.budget
                        // Konto- oder Tag-Scope: Ob die Fixkosten-Buchung
                        // dort landet, ist vorab unbekannt → keine Deckung.
                        return convertedReservations[index].amount > 0
                            && budget.accountIDs.isEmpty
                            && budget.tagIDs.isEmpty
                            && (budget.categoryIDs.contains(categoryID)
                                || (budget.isSalaryCycle && budget.categoryIDs.isEmpty))
                    }
                    guard covers, coverageLeft[groupIndex] > 0 else { continue }
                    let covered = min(coverageLeft[groupIndex], uncoveredOpen)
                    coverageLeft[groupIndex] -= covered
                    uncoveredOpen -= covered
                }
            }

            realizedFixed += paidAmount
            openFixedNotInBudget += uncoveredOpen
        }

        // 3) Budget-Reservation (#123): nur der REST, nie das volle Limit.
        let remainingBudgetReservation = nonOverlappingReservationTotal(convertedReservations)

        // 4) Erwartetes Einkommen (WP7): occurrences-basiert, geplante
        //    Einkommen der Periode minus bereits realisierter Anteil.
        var incomeDueInPeriod: Decimal = 0
        var incomeRealizedFromCommitments: Decimal = 0
        for commitment in activeIncomeCommitments {
            let dueCount = scheduledOccurrenceCount(
                commitment: commitment,
                latestOccurrence: latestOccurrences[commitment.id],
                period: period,
                calendar: calendar
            )
            guard dueCount > 0 else { continue }

            incomeDueInPeriod += Decimal(dueCount) * commitment.expectedAmount

            // WP7 (§60): Dieselbe Occurrence-Resolution wie Fixkosten-UI.
            let resolution = occurrenceResolver.resolveOccurrences(
                commitment: commitment,
                explicitOccurrences: occurrencesByCommitment[commitment.id] ?? [],
                allTransactions: monthTxns,
                period: period,
                calendar: calendar,
                latestPaymentDate: latestOccurrences[commitment.id]
            )
            incomeRealizedFromCommitments += min(Decimal(resolution.paidCount), Decimal(dueCount)) * commitment.expectedAmount
        }
        let expectedIncome = max(0, incomeDueInPeriod - incomeRealizedFromCommitments)

        // 5) Verfügbar (#122)
        let available = realizedIncome
            + expectedIncome
            - realizedSpending
            - openFixedNotInBudget
            - remainingBudgetReservation

        // 6) Rest-Tage inkl. heute, einmalig aus `now` berechnet (WP7).
        let daysLeft: Int
        if let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: now),
            to: calendar.startOfDay(for: period.end)
        ).day {
            daysLeft = max(1, days)
        } else {
            daysLeft = 1
        }

        let perDay = available / Decimal(daysLeft)

        // 7) Currency Safety (WP7): Fremdwährungs-Commitments gemeldet.
        excludedCurrencies.formUnion(
            commitments
                .filter { $0.status == .active && $0.currency != baseCurrency }
                .map(\.currency)
        )
        let foreignCurrencies = excludedCurrencies.sorted { $0.rawValue < $1.rawValue }

        return ForecastSnapshot(
            period: period,
            confidence: confidence(
                hasBudgets: !budgets.isEmpty,
                realizedIncome: realizedIncome,
                commitments: commitments
            ),
            realizedIncome: realizedIncome,
            expectedIncome: expectedIncome,
            realizedFixedCosts: realizedFixed,
            realizedVariableSpending: realizedSpending - realizedFixed,
            expectedFixedCosts: openFixedNotInBudget,
            remainingBudgetReservation: remainingBudgetReservation,
            plannedSavings: 0,
            availableAmount: available,
            availablePerDay: perDay,
            daysRemaining: daysLeft,
            foreignCurrenciesExcluded: foreignCurrencies,
            budgetReservations: budgetReservations,
            budgetIDsOutsidePeriod: budgetIDsOutsidePeriod
        )
    }

    /// Welcher Teil eines Budget-Rests in die Prognoseperiode fällt.
    ///
    /// `remaining` gilt für den noch offenen Teil der Budgetperiode, also
    /// ab heute (bzw. ab Budgetbeginn, falls dieser später liegt) bis zum
    /// Budgetende. Davon zählt der Anteil der Kalendertage, die vor dem
    /// Ende der Prognoseperiode liegen: Endet das Budget vorher, der ganze
    /// Rest; reicht es darüber hinaus (Gehaltszyklus 25.–25.), anteilig.
    /// Identische Perioden (Regelfall Kalendermonat) → `daysRemaining == 0`
    /// = voller Rest, unverändert zur bisherigen Semantik.
    private func reservationShare(
        budgetPeriod: DateInterval,
        forecastPeriod: DateInterval,
        now: Date,
        calendar: Calendar
    ) -> (daysInPeriod: Int, daysRemaining: Int) {
        if budgetPeriod.start == forecastPeriod.start && budgetPeriod.end == forecastPeriod.end {
            return (0, 0)
        }
        // Budgetzeitraum bereits abgelaufen: nichts mehr zu reservieren.
        guard budgetPeriod.end > now else { return (0, 1) }
        // Budget endet innerhalb der Prognoseperiode: ganzer Rest.
        guard budgetPeriod.end > forecastPeriod.end else { return (0, 0) }
        let windowStart = calendar.startOfDay(for: max(now, budgetPeriod.start))
        let budgetEnd = calendar.startOfDay(for: budgetPeriod.end)
        let inPeriodEnd = calendar.startOfDay(for: forecastPeriod.end)
        let remainingDays = calendar.dateComponents([.day], from: windowStart, to: budgetEnd).day ?? 0
        let inPeriodDays = calendar.dateComponents([.day], from: windowStart, to: inPeriodEnd).day ?? 0
        guard remainingDays > 0 else { return (0, 0) }
        return (min(max(0, inPeriodDays), remainingDays), remainingDays)
    }

    /// Kaufmännisch auf Cent gerundet (Decimal, kein Double).
    private static func roundedMoney(_ value: Decimal) -> Decimal {
        var input = value
        var result = Decimal()
        NSDecimalRound(&result, &input, 2, .plain)
        return result
    }

    /// Budgets mit überlappenden Kategorie-/Kontoscopes reservieren
    /// denselben Ausgabenumschlag. Pro zusammenhängender Gruppe zählt daher
    /// nur der größte Rest; unabhängige Scopes werden addiert.
    private func nonOverlappingReservationTotal(
        _ reservations: [(progress: BudgetProgress, amount: Decimal)]
    ) -> Decimal {
        reservationComponents(reservations).reduce(Decimal(0)) { total, component in
            total + (component.map { reservations[$0].amount }.max() ?? 0)
        }
    }

    /// Zusammenhängende Gruppen von Budgets mit überlappendem Scope
    /// (Indizes in `reservations`, stabil sortiert).
    private func reservationComponents(
        _ reservations: [(progress: BudgetProgress, amount: Decimal)]
    ) -> [[Int]] {
        var remainingIndices = Set(reservations.indices)
        var components: [[Int]] = []

        for seed in reservations.indices where remainingIndices.contains(seed) {
            remainingIndices.remove(seed)
            var component = [seed]
            var frontier = [seed]

            while let current = frontier.popLast() {
                let overlaps = remainingIndices.filter { candidate in
                    Self.scopesOverlap(reservations[current].progress.budget, reservations[candidate].progress.budget)
                }
                for index in overlaps {
                    remainingIndices.remove(index)
                    component.append(index)
                    frontier.append(index)
                }
            }
            components.append(component.sorted())
        }
        return components
    }

    /// Können zwei Budgets dieselbe Buchung zählen? Kategorien und Konten
    /// trennen sicher (eine Buchung hat genau eine Kategorie je Position
    /// und genau ein Konto). Tags trennen NIE: Eine Buchung kann mehrere
    /// Tags tragen, also können auch Budgets mit disjunkten Tag-Mengen
    /// dieselbe Buchung zählen. Tag-Scopes bleiben deshalb bewusst ohne
    /// Einfluss auf die Überlappung (konservativ: keine Doppelreservation).
    static func scopesOverlap(_ lhs: Budget, _ rhs: Budget) -> Bool {
        let lhsAllCategories = lhs.isSalaryCycle && lhs.categoryIDs.isEmpty
        let rhsAllCategories = rhs.isSalaryCycle && rhs.categoryIDs.isEmpty
        let categoriesOverlap = lhsAllCategories || rhsAllCategories
            || !lhs.categoryIDs.isDisjoint(with: rhs.categoryIDs)

        let accountsOverlap = lhs.accountIDs.isEmpty || rhs.accountIDs.isEmpty
            || !lhs.accountIDs.isDisjoint(with: rhs.accountIDs)
        return categoriesOverlap && accountsOverlap
    }

    /// Anzahl geplanter Termine im Zeitraum. Seed: gespeicherte Planung
    /// oder der Termin nach der letzten Zahlung; ohne beides nicht
    /// planbar → 0.
    private func scheduledOccurrenceCount(
        commitment: RecurringCommitment,
        latestOccurrence: Date?,
        period: DateInterval,
        calendar: Calendar
    ) -> Int {
        var planned = commitment
        if planned.nextExpectedDate == nil {
            guard let latestOccurrence else { return 0 }
            planned.nextExpectedDate = scheduleService.seed(
                afterLatestPayment: latestOccurrence,
                in: period,
                cadence: planned.cadence,
                calendar: calendar
            ) ?? latestOccurrence
        }
        return scheduleService.occurrences(
            for: planned,
            in: period,
            calendar: calendar
        ).count
    }

    /// Roadmap #125: Keine pseudo-präzise Zahl ohne Datenbasis.
    /// Signale: (a) aktives Commitment, (b) aktives Budget, (c) realisiertes
    /// Einkommen. 3 Signale = hoch, 2 = mittel, ≤1 = niedrig.
    ///
    /// V1-Note: Die Confidence ist bewusst simpel (Datenbasis-Bewertung,
    /// keine Per-Commitment-Güte). Der Dashboard-Hero zeigt „Noch verfügbar"
    /// nur bei ausreichender Confidence.
    private func confidence(
        hasBudgets: Bool,
        realizedIncome: Decimal,
        commitments: [RecurringCommitment]
    ) -> ForecastSnapshot.Confidence {
        var signals = 0
        if commitments.contains(where: { $0.status == .active }) { signals += 1 }
        if hasBudgets { signals += 1 }
        if realizedIncome > 0 { signals += 1 }

        switch signals {
        case 3: return .high
        case 2: return .medium
        default: return .low
        }
    }
}

/// Eingaben einer Monatsprognose, um sie mit Änderungen erneut zu rechnen
/// („Was wäre, wenn …"): dieselben Buchungen, Budgets und Termine, nur ohne
/// die abgewählten Zahlungspläne.
struct ForecastInputs: Sendable {
    let period: DateInterval
    let transactions: [Transaction]
    let budgets: [Budget]
    let budgetProgresses: [BudgetProgress]
    let commitments: [RecurringCommitment]
    let explicitOccurrences: [RecurringOccurrence]
    let latestOccurrences: [UUID: Date]
    let baseCurrency: CurrencyCode
    let calendar: Calendar
    let now: Date
    let currencyConverter: CurrencyConverter

    /// - Parameter amounts: testweise geänderte Beträge je Zahlungsplan
    ///   (immer positiv, die Richtung des Plans bleibt).
    func forecast(
        excludingCommitments excluded: Set<UUID> = [],
        amounts: [UUID: Decimal] = [:]
    ) -> ForecastSnapshot {
        ForecastService().forecast(
            period: period,
            transactions: transactions,
            budgets: budgets,
            budgetProgresses: budgetProgresses,
            commitments: commitments.filter { !excluded.contains($0.id) }.map { commitment in
                guard let amount = amounts[commitment.id], amount > 0 else { return commitment }
                var changed = commitment
                changed.expectedAmount = amount
                return changed
            },
            explicitOccurrences: explicitOccurrences.filter { !excluded.contains($0.commitmentID) },
            latestOccurrences: latestOccurrences,
            baseCurrency: baseCurrency,
            calendar: calendar,
            now: now,
            currencyConverter: currencyConverter
        )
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

