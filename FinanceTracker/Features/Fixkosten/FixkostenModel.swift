import Foundation

/// Wiederkehrende Zahlungen: gespeicherte Zahlungspläne, erkannte
/// Vorschläge und der Zahlungsstatus im laufenden Monat.
@MainActor
@Observable
final class FixkostenModel {
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasRecurringCommitmentRepository & HasTransactionAnnotationRepository & HasTransactionRepository & HasUserDefaults

    let dependencies: Dependencies

    private(set) var commitments: [RecurringCommitment] = []
    private(set) var suggestions: [RecurringSeries] = []
    /// Mit „Nicht anzeigen“ ausgeblendete Vorschläge, die weiterhin erkannt
    /// werden: Ein Verklicken lässt sich so jederzeit zurücknehmen.
    private(set) var hiddenSuggestions: [RecurringSeries] = []
    /// Letzter Schritt bei den Vorschlägen, für Bearbeiten → Widerrufen.
    enum SuggestionUndoStep: Equatable {
        case dismissed(RecurringSeries)
        /// Bestätigt: Widerrufen löscht den angelegten Zahlungsplan wieder.
        case confirmed(RecurringSeries, commitmentID: RecurringCommitment.ID)

        var undoName: String {
            switch self {
            case .dismissed: String(localized: "Vorschlag ausblenden")
            case .confirmed: String(localized: "Vorschlag bestätigen")
            }
        }
    }

    private(set) var lastSuggestionUndo: SuggestionUndoStep?

    var lastDismissedSuggestion: RecurringSeries? {
        if case .dismissed(let series) = lastSuggestionUndo { series } else { nil }
    }
    private var accountsByID: [UUID: Account] = [:]
    private var categoriesByID: [UUID: Category] = [:]
    private(set) var latestOccurrenceDates: [UUID: Date] = [:]
    private(set) var nextExpectedDates: [UUID: Date] = [:]
    private(set) var loadState: LoadState = .idle
    private(set) var actionError: String?

    func dismissActionError() {
        actionError = nil
    }
    var isLoading: Bool { loadState.isLoading }

    /// Etwas zu zeigen, auch wenn es nur Vorschläge sind: Fehler beim
    /// Nachladen erscheinen dann als Hinweis über dem Inhalt.
    var hasContent: Bool {
        !(commitments.isEmpty && suggestions.isEmpty && hiddenSuggestions.isEmpty)
    }

    /// Aufgelöste Termine je Zahlungsplan im laufenden Monat.
    private(set) var currentPeriodResolutions: [UUID: RecurringOccurrenceResolution] = [:]

    @ObservationIgnored private var dismissedKeys: Set<String> = []

    var dataRevision: Int { dependencies.changeTracker.revision }

    private let dismissedDefaultsKey = "dismissedRecurringKeys"

    /// Uhr für alle Zeiträume dieses Models; Tests setzen einen festen Tag.
    @ObservationIgnored private let currentDate: () -> Date

    init(dependencies: Dependencies, currentDate: @escaping () -> Date = { Date() }) {
        self.dependencies = dependencies
        self.currentDate = currentDate
    }

    private let loader = CoalescedLoader()

    func load() async {
        await loader.run(loadOnce) { loadState = $0 }
    }

    private func loadOnce() async -> String? {
        dismissedKeys = Set(
            dependencies.userDefaults.stringArray(forKey: dismissedDefaultsKey) ?? []
        )

        do {
            // Erst verwaiste Fixkosten (Konto gelöscht) aufs verbleibende
            // Konto umhängen, sonst fehlen ihre Zahlungen und der Händler
            // wird erneut vorgeschlagen.
            try await RelinkOrphanedCommitments(
                commitmentRepository: dependencies.recurringCommitmentRepository,
                accountRepository: dependencies.accountRepository,
                transactionRepository: dependencies.transactionRepository
            ).run()

            let now = currentDate()
            async let commitmentsTask = dependencies.recurringCommitmentRepository.commitments()
            async let historyTask = RecurringPaymentHistory.load(from: dependencies, now: now)
            async let accountsTask = dependencies.accountRepository.accounts()
            async let categoriesTask = dependencies.categoryRepository.categories()
            async let occurrencesTask = dependencies.recurringCommitmentRepository.allOccurrences()

            let accounts = try await accountsTask
            let categories = try await categoriesTask
            let loadedCommitments = try await commitmentsTask
            let historyTransactions = try await historyTask.transactions
            let allOccurrences = try await occurrencesTask

            // Erst zuweisen, wenn alles da ist: Nach einem Fehler bleibt der
            // alte Stand vollständig stehen.
            accountsByID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
            categoriesByID = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0) })
            commitments = loadedCommitments

            // Jeder Termin einzeln: explizit → heuristisch → offen.
            let resolver = RecurringOccurrenceResolver()
            let occurrencesByCommitment = Dictionary(grouping: allOccurrences, by: \.commitmentID)
            let currentPeriod = currentMonthInterval()
            let latestPaymentPeriod = RecurringOccurrenceResolver.latestPaymentPeriod(
                endingWith: currentPeriod,
                calendar: Calendar.current
            )

            latestOccurrenceDates = [:]
            nextExpectedDates = [:]
            currentPeriodResolutions = [:]

            for commitment in commitments {
                // Die letzte reale Zahlung liegt meist im Vormonat: Sie wird
                // über denselben Rückblick gesucht wie in der Übersicht, nicht
                // nur im laufenden Monat. Sonst hängen die Termine hier am
                // gespeicherten Plan und dort an der Zahlung, und beide
                // Bereiche zeigen verschiedene Fälligkeiten.
                let latestPayment = resolver.resolve(
                    commitment: commitment,
                    explicitOccurrences: occurrencesByCommitment[commitment.id] ?? [],
                    allTransactions: historyTransactions,
                    period: latestPaymentPeriod
                ).latestOccurrence
                latestOccurrenceDates[commitment.id] = latestPayment

                if let latest = latestPayment {
                    nextExpectedDates[commitment.id] = RecurringScheduleService().nextDate(
                        after: latest,
                        cadence: commitment.cadence,
                        calendar: Calendar.current,
                        knownDates: commitment.nextExpectedDate.map { [$0] } ?? []
                    ) ?? commitment.nextExpectedDate
                } else {
                    nextExpectedDates[commitment.id] = commitment.nextExpectedDate
                }

                currentPeriodResolutions[commitment.id] = resolver.resolveOccurrences(
                    commitment: commitment,
                    explicitOccurrences: occurrencesByCommitment[commitment.id] ?? [],
                    allTransactions: historyTransactions,
                    period: currentPeriod,
                    calendar: Calendar.current,
                    latestPaymentDate: latestOccurrenceDates[commitment.id]
                )
            }

            recomputeSummary()
            computeUpcoming30Days(
                historyTransactions: historyTransactions,
                occurrencesByCommitment: occurrencesByCommitment
            )

            // Suggestions: Detector über die Historie, gefiltert auf
            // noch nicht bestätigte/dismissed Merchants.
            let detector = RecurringPaymentsDetector()
            let detected = detector.detect(transactions: historyTransactions, calendar: .current)
            let confirmedKeys = Set(commitments.compactMap { commitment in
                commitment.merchantKey.map { $0 + "|" + commitment.currency.rawValue }
            })
            let open = detected.filter { series in
                !confirmedKeys.contains(RecurringMerchantIdentity(accountID: series.accountID, merchantKey: series.merchantKey).persistedKey + "|" + series.currency.rawValue)
            }
            suggestions = open.filter { !dismissedKeys.contains(dismissKey(for: $0)) }
            hiddenSuggestions = open.filter { dismissedKeys.contains(dismissKey(for: $0)) }
            return nil
        } catch {
            return String(localized: "Zahlungspläne konnten nicht geladen werden.")
        }
    }

    // MARK: - Commitment Actions

    func accountLabel(for series: RecurringSeries) -> String {
        guard let account = accountsByID[series.accountID] else { return String(localized: "Konto nicht verfügbar") }
        return account.name + " · " + account.presentationIdentifier
    }

    /// Basiswährung der Summen.
    var currency: CurrencyCode { dependencies.baseCurrency }

    /// Kategorien, die ein bestätigter Vorschlag bekommen kann (nur Blätter).
    var assignableCategories: [Category] {
        CategoryHierarchy().assignableCategories(in: Array(categoriesByID.values))
    }

    /// Diesen Monat fällige aktive Einträge und ob sie erledigt sind.
    private var dueThisMonth: [(commitment: RecurringCommitment, isSettled: Bool)] {
        commitments.filter { $0.status == .active }.compactMap { commitment in
            guard let resolution = currentPeriodResolutions[commitment.id], !resolution.scheduled.isEmpty else { return nil }
            return (commitment, resolution.scheduled.allSatisfy(\.isPaid))
        }
    }

    /// Dieser Monat: wie viele fällige aktive Einträge schon erledigt sind.
    var monthProgress: (paid: Int, due: Int) {
        let due = dueThisMonth
        return (due.count(where: { $0.isSettled }), due.count)
    }

    /// Was diesen Monat noch offen ist, über alle Währungen und Richtungen
    /// wie `monthProgress`. `openTotal` allein kennt nur Ausgaben in der
    /// Basiswährung und kann deshalb nicht sagen, ob alles erledigt ist.
    enum MonthStatus: Equatable {
        case nothingDue
        case settled
        /// Offene Ausgaben in der Basiswährung; `excluding` nennt Währungen
        /// weiterer offener Ausgaben, die nicht im Betrag stecken.
        case open(Decimal, excluding: [CurrencyCode])
        /// Offene Ausgaben nur in Fremdwährungen.
        case openForeign([CurrencyCode])
        /// Alle Ausgaben erledigt, es fehlen nur Eingänge.
        case openIncome
    }

    var monthStatus: MonthStatus {
        let due = dueThisMonth
        guard !due.isEmpty else { return .nothingDue }
        let open = due.filter { !$0.isSettled }.map(\.commitment)
        guard !open.isEmpty else { return .settled }
        let foreign = Set(open.filter { $0.direction == .expense && $0.currency != currency }.map(\.currency))
            .sorted { $0.rawValue < $1.rawValue }
        if openTotal > 0 { return .open(openTotal, excluding: foreign) }
        return foreign.isEmpty ? .openIncome : .openForeign(foreign)
    }

    /// Kategorie eines Zahlungsplans für die Anzeige; `nil` = ohne.
    func category(for commitment: RecurringCommitment) -> Category? {
        commitment.categoryID.flatMap { categoriesByID[$0] }
    }

    func category(for series: RecurringSeries) -> Category? {
        series.categoryID.flatMap { categoriesByID[$0] }
    }

    /// `true`, wenn der Zahlungsplan gespeichert ist. Scheitert nur das
    /// Nachladen danach, steht das in `loadState`.
    @discardableResult
    func confirmSuggestion(_ series: RecurringSeries, categoryID: UUID?) async -> Bool {
        let commitment = RecurringCommitment(
            name: series.displayName,
            merchantKey: RecurringMerchantIdentity(accountID: series.accountID, merchantKey: series.merchantKey).persistedKey,
            direction: .expense,
            cadence: series.cadence,
            amountPolicy: .fixed,
            expectedAmount: series.medianAmount,
            currency: series.currency,
            categoryID: categoryID,
            nextExpectedDate: series.nextExpectedDate,
            status: .active,
            origin: .confirmedDetection
        )
        do {
            try await dependencies.recurringCommitmentRepository.upsert([commitment])
            markDismissed(dismissKey(for: series))
            lastSuggestionUndo = .confirmed(series, commitmentID: commitment.id)
            dependencies.changeTracker.markChanged()
            actionError = nil // Erfolg: alter Fehlerhinweis ist erledigt
            await load()
            return true
        } catch {
            actionError = String(localized: "Abo konnte nicht bestätigt werden.")
            return false
        }
    }

    func dismissSuggestion(_ series: RecurringSeries) async {
        markDismissed(dismissKey(for: series))
        lastSuggestionUndo = .dismissed(series)
        await load()
    }

    /// Holt einen ausgeblendeten Vorschlag zurück in die Vorschläge.
    func restoreSuggestion(_ series: RecurringSeries) async {
        dismissedKeys.remove(dismissKey(for: series))
        dependencies.userDefaults.set(Array(dismissedKeys), forKey: dismissedDefaultsKey)
        if lastDismissedSuggestion?.id == series.id {
            lastSuggestionUndo = nil
        }
        await load()
    }

    /// Nimmt das letzte Ausblenden oder Bestätigen eines Vorschlags zurück.
    func undoLastSuggestionAction() async {
        switch lastSuggestionUndo {
        case .dismissed(let series):
            await restoreSuggestion(series)
        case .confirmed(let series, let commitmentID):
            do {
                try await dependencies.recurringCommitmentRepository.delete(id: commitmentID)
                lastSuggestionUndo = nil
                await restoreSuggestion(series)
                dependencies.changeTracker.markChanged()
                actionError = nil // Erfolg: alter Fehlerhinweis ist erledigt
            } catch {
                actionError = String(localized: "Der Zahlungsplan konnte nicht gelöscht werden.")
            }
        case nil:
            break
        }
    }

    func delete(_ commitment: RecurringCommitment) async {
        do {
            try await dependencies.recurringCommitmentRepository.delete(id: commitment.id)
            if case .confirmed(_, let id) = lastSuggestionUndo, id == commitment.id {
                lastSuggestionUndo = nil
            }
            dependencies.changeTracker.markChanged()
            actionError = nil // Erfolg: alter Fehlerhinweis ist erledigt
            await load()
        } catch {
            actionError = String(localized: "Der Zahlungsplan konnte nicht gelöscht werden.")
        }
    }

    // MARK: - Kennzahlen (#113 / WP6)

    /// Summen nur in der Basiswährung; Fremdwährungen stehen separat.
    private(set) var summary = RecurringSummaryCalculator.Summary(
        expenseMonthlyEquivalent: 0,
        openDueInPeriod: 0,
        incomeMonthlyEquivalent: 0,
        foreignCurrencies: []
    )

    /// „Ø monatlich“ (Ausgaben, Basiswährung).
    var monthlyTotal: Decimal { summary.expenseMonthlyEquivalent }

    /// „Noch offen“ in dieser Periode (fällig und nicht bezahlt).
    var openTotal: Decimal { summary.openDueInPeriod }

    /// „Ø monatlich“ der wiederkehrenden Einnahmen (Base Currency).
    var incomeTotal: Decimal { summary.incomeMonthlyEquivalent }

    /// Ein Eintrag je geplantem Termin, nicht je Zahlungsplan.
    struct UpcomingEntry: Identifiable, Equatable {
        let commitment: RecurringCommitment
        let scheduledDate: Date
        var isOverdue = false
        var id: String { commitment.id.uuidString + "|\(scheduledDate.timeIntervalSince1970)" }
    }

    private(set) var upcomingWithin30Days: [UpcomingEntry] = []

    private func computeUpcoming30Days(
        historyTransactions: [Transaction],
        occurrencesByCommitment: [UUID: [RecurringOccurrence]]
    ) {
        let calendar = Calendar.current
        let now = currentDate()
        guard let windowEnd = calendar.date(byAdding: .day, value: 30, to: now),
              let planningEnd = calendar.date(byAdding: .month, value: 13, to: now) else {
            upcomingWithin30Days = []
            return
        }
        let resolver = RecurringOccurrenceResolver()

        upcomingWithin30Days = commitments
            .filter { $0.status == .active }
            .flatMap { commitment -> [UpcomingEntry] in
                // Der Planungshorizont deckt auch jährliche nächste Termine ab;
                // die Vorschau zeigt nur offene Vorkommen der nächsten 30 Tage.
                // Historie + explizite
                // Zuordnungen fließen ein, damit bereits bezahlte Vorkommen
                // nicht als offen erscheinen.
                let openOccurrences = resolver.openOccurrences(
                    commitment: commitment,
                    explicitOccurrences: occurrencesByCommitment[commitment.id] ?? [],
                    allTransactions: historyTransactions,
                    now: now,
                    end: planningEnd,
                    calendar: calendar,
                    latestPaymentDate: latestOccurrenceDates[commitment.id]
                )
                // „Nächster Termin" bleibt ein kommender Termin; nur wenn es
                // keinen gibt, zeigt er den überfälligen.
                let today = calendar.startOfDay(for: now)
                if let next = (openOccurrences.first { $0.scheduledDate >= today } ?? openOccurrences.first)?.scheduledDate {
                    nextExpectedDates[commitment.id] = next
                }
                return openOccurrences
                    .filter { $0.scheduledDate < windowEnd }
                    .map { occurrence in
                        UpcomingEntry(
                            commitment: commitment,
                            scheduledDate: occurrence.scheduledDate,
                            isOverdue: occurrence.isOverdue(now: now, calendar: calendar)
                        )
                    }
            }
            .sorted { $0.scheduledDate < $1.scheduledDate }
    }

    private func recomputeSummary() {
        let calculator = RecurringSummaryCalculator()
        summary = calculator.summary(
            commitments: commitments,
            resolutions: currentPeriodResolutions,
            baseCurrency: dependencies.baseCurrency
        )
    }

    // MARK: - Helpers

    private func dismissKey(for series: RecurringSeries) -> String {
        series.id
    }

    private func markDismissed(_ key: String) {
        dismissedKeys.insert(key)
        dependencies.userDefaults.set(Array(dismissedKeys), forKey: dismissedDefaultsKey)
    }

    private func currentMonthInterval() -> DateInterval {
        Calendar.current.dateInterval(of: .month, for: currentDate())
            ?? DateInterval(start: .distantPast, end: .distantFuture)
    }
}

/// Buchungen, an denen Liste und Detail eines Zahlungsplans seine Zahlungen
/// erkennen: der laufende Monat und die elf davor, mit den Angaben des
/// Nutzers (ausgeschlossen, Umbuchung) verrechnet. Eine Quelle für beide,
/// sonst gälte dieselbe Zahlung in der Liste als offen und im Detail als
/// bezahlt.
struct RecurringPaymentHistory: Sendable {
    let transactions: [Transaction]
    let interval: DateInterval

    static func load(
        from dependencies: any HasTransactionAnnotationRepository & HasTransactionRepository,
        now: Date,
        calendar: Calendar = .current
    ) async throws -> RecurringPaymentHistory {
        let currentStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now
        let interval = DateInterval(
            start: calendar.date(byAdding: .month, value: -11, to: currentStart) ?? currentStart,
            end: calendar.date(byAdding: .month, value: 1, to: currentStart) ?? now
        )
        var query = TransactionQuery()
        query.dateInterval = interval
        let rows = try await dependencies.transactionRepository.transactions(matching: query)
        return RecurringPaymentHistory(
            transactions: try await dependencies.transactionAnnotationRepository.applyingAnnotations(to: rows),
            interval: interval
        )
    }
}
