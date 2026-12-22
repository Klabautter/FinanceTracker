import Foundation

@MainActor
@Observable
final class DashboardModel {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasBudgetRepository & HasCategoryRepository & HasChangeTracker & HasFxRateProvider & HasImportBatchRepository & HasPreferences & HasRecurringCommitmentRepository & HasTransactionAnnotationRepository & HasTransactionRepository & HasTransactionSplitRepository & HasUserDefaults

    private let dependencies: Dependencies
    private let loader: LoadDashboard
    private let budgetProgressLoader: LoadBudgetProgresses
    private let calendar: Calendar
    private let now: @Sendable () -> Date
    private let effectiveTransactionResolver = EffectiveTransactionResolver()

    private(set) var snapshot: AnalyticsSnapshot?
    private(set) var previousSnapshot: AnalyticsSnapshot?
    /// Kumulierter Ausgabenverlauf: laufender Monat vs. Vormonat.
    private(set) var spendingPace: SpendingPace?

    /// Im laufenden Monat bis heute, bei abgeschlossenen Monaten jeweils
    /// bis zum Monatsende (auch Februar gegenüber Januar).
    var comparisonSpending: Decimal? {
        isShowingCurrentMonth ? spendingPace?.previousAtSameDay : spendingPace?.previous.last?.cumulative
    }

    private var bookingsByDay: [Date: DashboardBookings] = [:]
    private(set) var selectedPaceDay: Int?

    struct Day {
        let date: Date
        let point: SpendingPacePoint
        let previous: Decimal?
        let currency: CurrencyCode
        let bookings: DashboardBookings

        func reasonForExclusion(_ transaction: Transaction) -> String {
            if bookings.missingRate.contains(transaction.id) { return String(localized: "Wechselkurs fehlt") }
            if transaction.excludedFromAnalytics { return String(localized: "Aus Analyse ausgeschlossen") }
            return transaction.kind.displayName
        }
    }

    var selectedDay: Day? {
        guard let day = selectedPaceDay, let pace = spendingPace, let snapshot,
              let point = pace.current.first(where: { $0.day == day }),
              let date = paceDate(day) else { return nil }
        return Day(
            date: date, point: point,
            previous: pace.previous.last { $0.day <= day }?.cumulative,
            currency: snapshot.baseCurrency, bookings: bookingsByDay[date] ?? DashboardBookings()
        )
    }

    func paceDate(_ day: Int) -> Date? {
        guard let interval = dashboardInterval, let last = spendingPace?.current.last,
              day >= 1, day <= last.day,
              let date = calendar.date(byAdding: .day, value: day - 1, to: interval.start),
              interval.containsHalfOpen(date) else { return nil }
        return calendar.startOfDay(for: date)
    }

    func selectPaceDay(_ day: Int?) {
        // Die graue Linie kann länger sein. Ein solcher Treffer darf nie
        // auf einen Tag des Folgemonats oder in der Zukunft springen.
        let selection = day.flatMap { paceDate($0) == nil ? nil : $0 }
        if selectedPaceDay != selection { selectedPaceDay = selection }
    }

    private(set) var monthlyPoints: [MonthlyCashflowPoint] = []
    private(set) var recentTransactions: [Transaction] = []
    private(set) var categoriesByID: [UUID: Category] = [:]
    /// WP13 (§97-99): Globale Review-Kennzahl aus der leichten Projection:
    /// „N zu prüfen" heißt wirklich N insgesamt.
    private(set) var reviewSummary = ReviewSummary(
        uncategorizedCount: 0,
        unknownMerchantCount: 0,
        transferCandidateCount: 0,
        foreignCurrencyCount: 0
    )
    private(set) var budgetProgresses: [BudgetProgress] = []
    private(set) var upcomingOccurrences: [ScheduledRecurringOccurrence] = []
    /// Unbezahlte Termine aus `upcomingOccurrences`, deren Fälligkeitstag vorbei ist.
    private(set) var overdueOccurrenceIDs: Set<RecurringOccurrenceKey> = []
    private(set) var commitmentsByID: [UUID: RecurringCommitment] = [:]
    var attentionBudgets: [BudgetProgress] {
        Array(budgetProgresses.sorted { lhs, rhs in
            if lhs.fraction != rhs.fraction { return lhs.fraction > rhs.fraction }
            return lhs.budget.name.localizedStandardCompare(rhs.budget.name) == .orderedAscending
        }.prefix(3))
    }
    /// iPhone-Übersicht, Hinweise: höchstens drei Dinge, die Aufmerksamkeit
    /// brauchen. Überfällige Zahlungen zuerst, dann überzogene Budgets, dann
    /// Auffälligkeiten. Eine bloße Hochrechnung steht nur beim Budget. Jeder Hinweis lässt sich ausblenden; im Normalfall
    /// ist die Liste leer, statt Nullen anzuzeigen.
    var homeHighlights: [HomeHighlight] {
        var items: [HomeHighlight] = []
        for occurrence in upcomingOccurrences where overdueOccurrenceIDs.contains(occurrence.id) {
            items.append(.overdue(occurrence))
        }
        let overspent = budgetProgresses
            .map { BudgetOverviewRow($0) }
            .filter { $0.status == .over }
        items += overspent.map { .budget($0) }
        items += insights.map { .insight($0) }
        return Array(items.filter { !dismissedHighlightIDs.contains($0.id) }.prefix(Self.homeHighlightLimit))
    }

    static let homeHighlightLimit = 3
    private static let dismissedHighlightsKey = "dismissedHomeHighlights"
    /// Ausgeblendete Überfällig- und Budget-Hinweise (aus den UserDefaults,
    /// gelesen im `init`). Die Kennung enthält Termin bzw. Budgetzeitraum:
    /// Im nächsten Monat meldet sich dasselbe Budget wieder.
    private var dismissedHighlightIDs: Set<String> = []

    /// Blendet einen Hinweis der Übersicht aus. Nichts an den Daten ändert
    /// sich: Das Budget bleibt überschritten und im Plan-Tab sichtbar.
    func dismissHighlight(_ highlight: HomeHighlight) {
        if case .insight(let insight) = highlight {
            dismissInsight(insight)
            return
        }
        dismissedHighlightIDs.insert(highlight.id)
        dependencies.userDefaults.set(Array(dismissedHighlightIDs).sorted(), forKey: Self.dismissedHighlightsKey)
    }

    /// iPhone-Übersicht „Größte Ausgaben“: die größten Kategorien des
    /// gezeigten Monats und der Rest; `limit: nil` zeigt alle.
    func homeCategoryShare(limit: Int?) -> HomeCategoryShare? {
        snapshot.flatMap { Self.categoryShare(of: $0.spendingByCategory, limit: limit ?? .max) }
    }

    nonisolated static func categoryShare(of totals: [CategoryTotal], limit: Int = 3) -> HomeCategoryShare? {
        let positive = totals.filter { $0.amount > 0 }
        let total = positive.reduce(Decimal(0)) { $0 + $1.amount }
        guard total > 0 else { return nil }
        let top = Array(positive.filter { !$0.isRemainder }.sorted { $0.amount > $1.amount }.prefix(limit))
        let rest = total - top.reduce(Decimal(0)) { $0 + $1.amount }
        return HomeCategoryShare(top: top, rest: rest, total: total)
    }

    /// Was vom Betrag noch frei ist: die eine Zahl für Plan, Mac-Übersicht,
    /// Kurzbefehl und Widget. `nil`, solange sie nicht aus vollständigen
    /// Daten berechnet ist.
    private(set) var plan: SpendingPlan?
    /// Fehler beim Festlegen des Betrags (AGENTS #37), kein Ladefehler.
    private(set) var actionError: String?
    @ObservationIgnored private var planRevision: Int?
    /// Kalendertag des Plans: Resttage und Betrag pro Tag gelten nur für ihn.
    @ObservationIgnored private var planDay: Date?
    /// Der Plan wartet auf aktuelle Zahlen, während schon geladen wird.
    @ObservationIgnored private var planRefreshRequested = false

    private var isPlanStale: Bool {
        guard isShowingCurrentMonth else { return false }
        let today = now()
        return planRevision != dataRevision
            || planDay != calendar.startOfDay(for: today)
            || dashboardInterval?.containsHalfOpen(today) != true
    }

    /// Im Plan kann sich die Datenrevision ändern, während die Übersicht ruht.
    /// Die Monatsauswahl der Übersicht bleibt beim Öffnen des Plans erhalten.
    func refreshPlanIfNeeded() async {
        guard isPlanStale else { return }
        if isLoading {
            // Reicht das laufende Laden, bleibt es dabei; sonst folgt eines.
            planRefreshRequested = true
            return
        }
        await load()
    }

    @ObservationIgnored private var planInputs: SpendingPlanInputs?

    /// Vom Nutzer festgelegter Betrag in der Basiswährung.
    var ownPlanAmount: Decimal? {
        dependencies.preferences.plannedSpending.flatMap { $0.currency == currency ? $0.amount : nil }
    }

    /// Speichert den eigenen Betrag. Eine ungültige Eingabe ändert nichts
    /// und steht als `actionError` da.
    func saveOwnPlanAmount(_ text: String) -> Bool {
        guard let amount = DecimalInputField.parse(text), amount > 0 else {
            actionError = String(localized: "Bitte einen gültigen Betrag eingeben.")
            return false
        }
        applyOwnPlanAmount(Money(amount: amount, currency: currency))
        return true
    }

    func removeOwnPlanAmount() {
        applyOwnPlanAmount(nil)
    }

    func dismissActionError() {
        actionError = nil
    }

    private func applyOwnPlanAmount(_ amount: Money?) {
        actionError = nil
        dependencies.preferences.setPlannedSpending(amount)
        // Sofort zeigen; die neue Revision aktualisiert Widget und weitere
        // Ansichten, die dieselbe Zahl zeigen.
        if let planInputs { plan = planInputs.plan(ownAmount: amount) }
        dependencies.changeTracker.markChanged()
    }

    /// „Was wäre, wenn": Zahlungspläne, die testweise wegfallen.
    var whatIfExcludedCommitmentIDs: Set<UUID> = []

    /// Zahlungspläne mit offenem Termin im Zeitraum des Plans (für „Was wäre,
    /// wenn"), nach Namen. Einnahmen nur, wenn der Betrag aus ihnen entsteht.
    var whatIfCandidates: [RecurringCommitment] {
        guard let planInputs, let plan, let basis = plan.basis else { return [] }
        return planInputs.commitments
            .filter { plan.forecast.openCommitmentIDs.contains($0.id) && ($0.direction == .expense || basis == .income) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// „Was wäre, wenn": testweise eingegebene Beträge je Zahlungsplan, so
    /// wie sie im Feld stehen.
    var whatIfAmountTexts: [UUID: String] = [:]

    /// Gültige, vom Plan abweichende Beträge aus den Eingaben.
    var whatIfAmounts: [UUID: Decimal] {
        guard let planInputs else { return [:] }
        var amounts: [UUID: Decimal] = [:]
        for commitment in planInputs.commitments {
            guard let text = whatIfAmountTexts[commitment.id],
                  let amount = DecimalInputField.parse(text), amount > 0,
                  amount != commitment.expectedAmount else { continue }
            amounts[commitment.id] = amount
        }
        return amounts
    }

    /// Ein eingegebener Betrag, der sich nicht lesen lässt (leer zählt nicht).
    func whatIfAmountIsInvalid(for commitmentID: UUID) -> Bool {
        guard let text = whatIfAmountTexts[commitmentID],
              !text.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        return DecimalInputField.parse(text).map { $0 <= 0 } ?? true
    }

    var whatIfScenario: ForecastWhatIfScenario {
        ForecastWhatIfScenario(paused: whatIfExcludedCommitmentIDs, amounts: whatIfAmounts)
    }

    /// Plan mit den testweisen Änderungen; `nil` ohne Änderung.
    var whatIfPlan: SpendingPlan? {
        let scenario = whatIfScenario
        guard !scenario.isEmpty, let planInputs, let plan else { return nil }
        return planInputs.plan(plan, applying: scenario)
    }

    /// Reichweite des Gesamtstands mit den testweisen Änderungen; `nil`
    /// ohne Änderung, ohne Gesamtstand oder wenn sich an den Monatsausgaben
    /// nichts ändert (z. B. nur eine Einnahme abgewählt).
    var whatIfRunway: LiquidityRunway? {
        let scenario = whatIfScenario
        guard !scenario.isEmpty, let planInputs, let runway, let liquidity else { return nil }
        let delta = scenario.monthlySpendingDelta(
            commitments: planInputs.commitments,
            baseCurrency: planInputs.baseCurrency,
            converter: planInputs.currencyConverter
        )
        guard delta != 0 else { return nil }
        return LiquidityCalculator.runway(runway, total: liquidity.total, monthlySpendingDelta: delta)
    }

    func resetWhatIf() {
        whatIfExcludedCommitmentIDs = []
        whatIfAmountTexts = [:]
    }
    /// Der Dashboard-Cashflow bleibt nutzbar, wenn optionale Planungsdaten
    /// fehlschlagen. Ein präziser Plan-Betrag darf dann aber nicht aus
    /// unvollständigen Eingaben berechnet werden.
    private(set) var planningDataWarning: String?
    private(set) var lastImportBatch: ImportBatch?
    private(set) var dashboardInterval: DateInterval?
    private(set) var hasAnyTransactions = false
    /// Nur für den ersten Start: Ein Konto ist da, aber noch keine Transaktion.
    private(set) var hasAccounts = false
    /// Angezeigter Monat relativ zum laufenden: 0 = aktueller Monat,
    /// negative Werte = vergangene Monate. Zukunft ist nicht wählbar.
    private(set) var monthOffset = 0
    var isShowingCurrentMonth: Bool { monthOffset == 0 }
    /// Ein Monatswechsel während eines laufenden Ladevorgangs darf nicht
    /// verloren gehen; der Ladevorgang wird danach einmal wiederholt.
    private var needsReload = false
    /// Laden der Übersicht (AGENTS #37). Ein neuer Ladevorgang ersetzt
    /// einen alten Fehler sofort; die alten Zahlen bleiben währenddessen.
    private(set) var loadState: LoadState = .idle
    var isLoading: Bool { loadState.isLoading }
    /// MacUX-Perf: Erstladung sofort, Revisions-Nachläufe gebündelt (View).
    /// Abgeleitet statt eigener Merker: Sobald ein Laden begonnen hat,
    /// bündelt die View weitere Anstöße.
    var hasLoaded: Bool { loadState != .idle }
    /// Jeder Ladevorgang bekommt eine fortlaufende Nummer. Die Monatsansicht
    /// gilt schon vor den Bestandszahlen als geladen; ein danach begonnener
    /// Ladevorgang (z. B. Monatswechsel) läuft deshalb parallel. Nur der
    /// jüngste darf Zustand und Zahlen schreiben, sonst überschriebe ein
    /// alter Lauf Gesamtstand und Reichweite des neuen Monats.
    @ObservationIgnored private(set) var loadGeneration = 0
    /// Die Review-Kennzahl kann erst nach dem globalen Projection- und
    /// Annotation-Read als belastbarer Palette-/Toolbar-Wert angezeigt werden.
    private(set) var hasLoadedReviewSummary = false
    /// FX-Status für UI-Debug (Quelle live/cache/fallback + Stand, `nil` =
    /// keine Fremdwährung im Scope). Budgets/Analytics teilen sich denselben
    /// Snapshot: gleiche Kurse überall (#28).
    private(set) var fxSnapshot: FXRateSnapshot?
    private(set) var fxIsLoading = false
    /// Gesamtstand der liquiden Mittel (nur laufender Monat).
    private(set) var liquidity: LiquidityOverview?
    /// Auffälligkeiten des laufenden Monats (Abo teurer, doppelt, …).
    private(set) var insights: [SpendingInsight] = []
    /// Kontostände und Prüfzahl lesen den ganzen Bestand (bei 50.000
    /// Buchungen je über eine Sekunde). Je Datenstand nur einmal: Monats-
    /// wechsel und Rückkehr zur Übersicht nutzen das Ergebnis weiter.
    @ObservationIgnored private var balancesCache: (revision: Int, balances: AccountBalances)?
    @ObservationIgnored private var reviewSummaryRevision: Int?
    /// Datenstand, für den die Prüfzahl gerade gezählt wird: Das Badge der
    /// Seitenleiste wartet dann auf diese Zählung, statt sie zu wiederholen.
    @ObservationIgnored private var reviewSummaryInFlightRevision: Int?
    /// Der Vormonat, im Hintergrund vorbereitet, sobald ein Monat steht:
    /// Sein Verlauf (sechs Monate) liest bei großen Beständen tausende
    /// Buchungen. Gilt nur für denselben Datenstand und dieselben Zeiträume.
    @ObservationIgnored private var prefetchedMonth: (key: PrefetchKey, task: Task<LoadDashboardResult, Error>)?
    @ObservationIgnored private var scheduledPrefetch: Task<Void, Never>?

    private struct PrefetchKey: Equatable {
        let revision: Int
        let current: DateInterval
        let previous: DateInterval?
        let history: DateInterval

        init(revision: Int, request: LoadDashboardRequest) {
            self.revision = revision
            current = request.currentMonthInterval
            previous = request.previousMonthInterval
            history = request.historyInterval
        }
    }

    private func dashboardRequest(monthOffset: Int, today: Date) -> LoadDashboardRequest? {
        guard let anchor = calendar.date(byAdding: .month, value: monthOffset, to: today),
              let currentInterval = monthInterval(containing: anchor) else { return nil }
        return LoadDashboardRequest(
            currentMonthInterval: currentInterval,
            previousMonthInterval: monthInterval(containing: currentInterval.start.addingTimeInterval(-1)),
            // Derselbe Rückblick wie in „Wiederkehrend" (letzte reale Zahlung).
            historyInterval: RecurringOccurrenceResolver.latestPaymentPeriod(
                endingWith: currentInterval,
                calendar: calendar
            )
        )
    }

    private func loaderTask(for request: LoadDashboardRequest, priority: TaskPriority? = nil) -> Task<LoadDashboardResult, Error> {
        let loader = loader
        let baseCurrency = dependencies.baseCurrency
        let fxRateProvider = dependencies.fxRateProvider
        let calendar = calendar
        return Task(priority: priority) {
            try await loader.execute(request, baseCurrency: baseCurrency, fxRateProvider: fxRateProvider, calendar: calendar)
        }
    }

    /// Wartet, bis der vorbereitete Vormonat fertig ist (Leistungstest:
    /// misst den Wechsel, wie ihn jemand nach dem Lesen der Übersicht auslöst).
    func waitForPreparedMonth() async {
        await scheduledPrefetch?.value
        _ = try? await prefetchedMonth?.task.value
    }

    private func prefetchPreviousMonth(revision: Int, today: Date) {
        guard let request = dashboardRequest(monthOffset: monthOffset - 1, today: today) else { return }
        // Beim schnellen Blättern hat der angewählte Monat Vorrang. Ein
        // sofortiger Wechsel soll weder auf die Verzögerung warten noch
        // parallel eine weitere Halbjahresabfrage auslösen.
        let key = PrefetchKey(revision: revision, request: request)
        scheduledPrefetch?.cancel()
        scheduledPrefetch = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard !Task.isCancelled, let self, dependencies.changeTracker.revision == revision else { return }
            prefetchedMonth = (key, loaderTask(for: request, priority: .utility))
        }
    }
    private static let dismissedInsightsKey = "dismissedSpendingInsights"

    /// Blendet einen Hinweis dauerhaft aus (gilt für genau diese Ursache).
    func dismissInsight(_ insight: SpendingInsight) {
        var dismissed = Set(dependencies.userDefaults.stringArray(forKey: Self.dismissedInsightsKey) ?? [])
        dismissed.insert(insight.id)
        dependencies.userDefaults.set(Array(dismissed), forKey: Self.dismissedInsightsKey)
        insights.removeAll { $0.id == insight.id }
    }
    private(set) var runway: LiquidityRunway?

    init(
        dependencies: Dependencies,
        calendar: Calendar = .current,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.dependencies = dependencies
        self.calendar = calendar
        self.now = now
        self.loader = LoadDashboard(
            transactionRepository: dependencies.transactionRepository,
            transactionAnnotationRepository: dependencies.transactionAnnotationRepository,
            transactionSplitRepository: dependencies.transactionSplitRepository,
            categoryRepository: dependencies.categoryRepository
        )
        self.budgetProgressLoader = LoadBudgetProgresses(
            budgetRepository: dependencies.budgetRepository,
            transactionRepository: dependencies.transactionRepository,
            annotationRepository: dependencies.transactionAnnotationRepository,
            splitRepository: dependencies.transactionSplitRepository,
            commitmentRepository: dependencies.recurringCommitmentRepository,
            fxRateProvider: dependencies.fxRateProvider
        )
        dismissedHighlightIDs = Set(dependencies.userDefaults.stringArray(forKey: Self.dismissedHighlightsKey) ?? [])
    }

    func showPreviousMonth() async {
        monthOffset -= 1
        await load()
    }

    func showNextMonth() async {
        guard monthOffset < 0 else { return }
        monthOffset += 1
        await load()
    }

    /// Springt zu einem Monat relativ zum laufenden (0 = aktuell, -1 = Vormonat).
    func showMonth(offset: Int) async {
        let target = min(0, offset)
        guard target != monthOffset else { return }
        monthOffset = target
        await load()
    }

    func showCurrentMonth() async {
        guard monthOffset != 0 else { return }
        monthOffset = 0
        await load()
    }

    func load() async {
        if isLoading {
            needsReload = true
            return
        }
        needsReload = false
        var generation = await performLoad()
        // Ein inzwischen begonnener, jüngerer Lauf übernimmt das
        // Nachladen selbst.
        while generation == loadGeneration, needsReload || (planRefreshRequested && isPlanStale) {
            needsReload = false
            planRefreshRequested = false
            // Eigener Task: Wer das erste Laden begonnen hat, kann schon
            // abgebrochen sein; der spätere Anstoß gilt trotzdem.
            generation = await Task { await self.performLoad() }.value
        }
        if generation == loadGeneration { planRefreshRequested = false }
    }

    /// Ob ein Lauf noch schreiben darf: jüngster Lauf und derselbe Monat.
    private func isCurrentLoad(_ generation: Int, monthOffset requestedOffset: Int) -> Bool {
        generation == loadGeneration && requestedOffset == monthOffset
    }

    @discardableResult
    private func performLoad() async -> Int {
        loadGeneration += 1
        let generation = loadGeneration
        let requestedOffset = monthOffset
        loadState = .loading
        fxIsLoading = true
        var failure: String?
        var wasCancelled = false
        let signpost = PerfSignpost.signposter.beginInterval("DashboardLoad")
        let revision = dependencies.changeTracker.revision
        // Alles Sichtbare wird erst am Ende in einem Schritt ausgetauscht.
        // Zwischenstände (geleerte Hinweise, Budgets ohne Zahlen …) ließen
        // die Seite beim Monatswechsel mehrfach springen.
        var newPlanningDataWarning: String?
        var newUpcomingOccurrences: [ScheduledRecurringOccurrence] = []
        var newOverdueOccurrenceIDs: Set<RecurringOccurrenceKey> = []
        var newCommitmentsByID: [UUID: RecurringCommitment] = [:]
        var newBudgetProgresses: [BudgetProgress] = []
        var newPlan: SpendingPlan?
        var newPlanInputs: SpendingPlanInputs?
        var newFXSnapshot: FXRateSnapshot?
        defer {
            // Ein überholter Lauf lässt den Zustand dem jüngeren. Wechselte
            // nur der Monat, bleibt „lädt“ stehen und der Lauf wiederholt sich.
            if generation == loadGeneration {
                if requestedOffset != monthOffset {
                    needsReload = true
                } else if wasCancelled {
                    // Abbruch ist kein Fehler: vorhandene Zahlen bleiben gültig,
                    // ohne Zahlen beginnt das nächste Erscheinen von vorn.
                    loadState = snapshot != nil ? .loaded : .idle
                    fxIsLoading = false
                } else {
                    loadState = failure.map { .failed($0) } ?? .loaded
                    fxIsLoading = false
                }
            }
        }

        let today = now()
        let isCurrentMonth = requestedOffset == 0
        guard let request = dashboardRequest(monthOffset: requestedOffset, today: today) else {
            failure = String(localized: "Der gewählte Monat konnte nicht ermittelt werden.")
            return generation
        }
        let currentInterval = request.currentMonthInterval
        // Vergangene Monate werden als abgeschlossen betrachtet: Stichtag
        // ist ihr letzter Augenblick, damit Verlauf und Budgets den ganzen
        // Monat abbilden.
        let now = isCurrentMonth ? today : currentInterval.end.addingTimeInterval(-1)
        let previousInterval = request.previousMonthInterval
        let historyInterval = request.historyInterval

        do {
            // Beim Monatswechsel liegt der Monat meist schon vorbereitet bereit.
            let key = PrefetchKey(revision: revision, request: request)
            scheduledPrefetch?.cancel()
            scheduledPrefetch = nil
            let prefetched = prefetchedMonth?.key == key ? prefetchedMonth?.task : nil
            if prefetched == nil { prefetchedMonth?.task.cancel() }
            prefetchedMonth = nil
            let resultTask = prefetched ?? loaderTask(for: request)
            let balanceConverter = await dependencies.fxRateProvider.converter()
            async let latestBatchTask = dependencies.importBatchRepository.latestBatch()
            async let transactionCountTask = dependencies.transactionRepository.count()

            let result: LoadDashboardResult
            do {
                result = try await resultTask.value
            } catch where prefetched != nil {
                // Die Vorbereitung ist gescheitert: einmal regulär laden.
                result = try await loaderTask(for: request).value
            }
            let newLastImportBatch = try await latestBatchTask
            let newHasAnyTransactions = try await transactionCountTask > 0
            let newHasAccounts = newHasAnyTransactions ? true : try await !dependencies.accountRepository.accounts().isEmpty

            // Der Loader liefert dieselbe bereits annotierte History, aus der
            // auch Current/Previous/Charts berechnet wurden. Damit entfallen
            // ein doppelter History-Read und ein zweiter Annotation-Join.
            // Sein FX-Snapshot gilt weiter für Budgets (#28: gleiche Kurse).
            let historyTxns = result.historyTransactions
            newFXSnapshot = result.fxSnapshot

            let baseCurrency = dependencies.baseCurrency

            var hasCompleteBudgetData = true
            let activeCommitments: [RecurringCommitment]
            do {
                let budgetResult = try await budgetProgressLoader.execute(
                    now: now,
                    calendar: calendar,
                    baseCurrency: baseCurrency,
                    preferredFXSnapshot: result.fxSnapshot
                )
                activeCommitments = budgetResult.commitments.filter { $0.status == .active }
                newBudgetProgresses = budgetResult.progresses
                newFXSnapshot = budgetResult.fxSnapshot ?? result.fxSnapshot
                if !budgetResult.salaryCycleFallbackBudgetIDs.isEmpty {
                    newPlanningDataWarning = String(localized: "Mindestens ein Gehaltszyklus-Budget wird mangels ausreichender Gehaltshistorie im Kalendermonat berechnet.")
                }
            } catch {
                activeCommitments = []
                hasCompleteBudgetData = false
                newBudgetProgresses = []
                newPlanningDataWarning = String(localized: "Planungsdaten sind derzeit unvollständig. Der freie Betrag wird deshalb nicht geschätzt.")
            }

            // Roadmap #120–127 / WP7: Plan („Noch frei“) und Termine.
            // Occurrences + letzte Zahlungen machen geplante Termine
            // planbar (occurrences-basierte Fixkosten/Einnahmen).
            do {
                let explicitOccurrences = try await dependencies.recurringCommitmentRepository.allOccurrences()
                // Plan und anstehende Termine gibt es nur für den
                // laufenden Monat; ein abgeschlossener Monat hat keinen Rest.
                if hasCompleteBudgetData, isCurrentMonth {
                    let ownAmount = dependencies.preferences.plannedSpending
                    let calculationCalendar = calendar
                    let planCurrencyConverter = newFXSnapshot.map {
                        $0.converter
                    } ?? CurrencyConverter()
                    let planning = await Task.detached(priority: .userInitiated) {
                        // Dieselbe explizit-vor-heuristisch Semantik wie im
                        // Fixkosten-Screen. So basiert der Plan nicht
                        // nur auf manuell zugeordneten Zahlungen.
                        let occurrencesByCommitment = Dictionary(
                            grouping: explicitOccurrences,
                            by: \.commitmentID
                        )
                        let resolver = RecurringOccurrenceResolver()
                        var latestOccurrences: [UUID: Date] = [:]
                        for commitment in activeCommitments {
                            let result = resolver.resolve(
                                commitment: commitment,
                                explicitOccurrences: occurrencesByCommitment[commitment.id] ?? [],
                                allTransactions: historyTxns,
                                period: historyInterval,
                                calendar: calculationCalendar
                            )
                            latestOccurrences[commitment.id] = result.latestOccurrence
                        }
                        let upcomingEnd = calculationCalendar.date(byAdding: .day, value: 30, to: now) ?? now
                        let upcoming = activeCommitments.filter { $0.nextExpectedDate != nil || latestOccurrences[$0.id] != nil }.flatMap { commitment in
                            // Inklusive heute fälliger und kürzlich überfälliger Termine.
                            resolver.openOccurrences(
                                commitment: commitment,
                                explicitOccurrences: occurrencesByCommitment[commitment.id] ?? [],
                                allTransactions: historyTxns,
                                now: now,
                                end: upcomingEnd,
                                calendar: calculationCalendar,
                                latestPaymentDate: latestOccurrences[commitment.id]
                            )
                        }.sorted { $0.scheduledDate < $1.scheduledDate }
                        // Die ganze Historie: Ein Gehaltszyklus beginnt oft im Vormonat.
                        let inputs = SpendingPlanInputs(
                            transactions: historyTxns,
                            commitments: activeCommitments,
                            explicitOccurrences: explicitOccurrences,
                            latestOccurrences: latestOccurrences,
                            baseCurrency: baseCurrency,
                            calendar: calculationCalendar,
                            now: now,
                            currencyConverter: planCurrencyConverter
                        )
                        return (inputs.plan(ownAmount: ownAmount), upcoming, inputs)
                    }.value
                    newPlan = planning.0
                    newPlanInputs = planning.2
                    newUpcomingOccurrences = planning.1
                    newOverdueOccurrenceIDs = Set(
                        planning.1.filter { $0.isOverdue(now: now, calendar: calculationCalendar) }.map(\.id)
                    )
                    newCommitmentsByID = Dictionary(uniqueKeysWithValues: activeCommitments.map { ($0.id, $0) })
                }
            } catch {
                newPlan = nil
                if newPlanningDataWarning == nil {
                    newPlanningDataWarning = String(localized: "Planungsdaten sind derzeit unvollständig. Der freie Betrag wird deshalb nicht geschätzt.")
                }
            }

            // Monat gewechselt oder von einem jüngeren Lauf überholt: nichts
            // schreiben, sonst stünde kurz der alte Monat unter dem neuen Titel.
            guard isCurrentLoad(generation, monthOffset: requestedOffset) else {
                PerfSignpost.signposter.endInterval("DashboardLoad", signpost)
                return generation
            }
            // Zeitraum, Zahlen, Hinweise und Planung wechseln gemeinsam: Sonst
            // stünde beim Monatswechsel kurz der neue Titel über den alten
            // Werten, und die Seite würde mehrfach neu umbrechen.
            lastImportBatch = newLastImportBatch
            hasAnyTransactions = newHasAnyTransactions
            hasAccounts = newHasAccounts
            fxSnapshot = newFXSnapshot
            budgetProgresses = newBudgetProgresses
            planningDataWarning = newPlanningDataWarning
            plan = newPlan
            planRevision = revision
            planDay = calendar.startOfDay(for: today)
            planInputs = newPlanInputs
            whatIfExcludedCommitmentIDs = whatIfExcludedCommitmentIDs.filter { id in
                newPlanInputs?.commitments.contains { $0.id == id } == true
            }
            whatIfAmountTexts = whatIfAmountTexts.filter { id, _ in
                newPlanInputs?.commitments.contains { $0.id == id } == true
            }
            upcomingOccurrences = newUpcomingOccurrences
            overdueOccurrenceIDs = newOverdueOccurrenceIDs
            commitmentsByID = newCommitmentsByID
            if dashboardInterval != currentInterval { selectedPaceDay = nil }
            dashboardInterval = currentInterval
            bookingsByDay = result.bookingsByDay
            snapshot = result.current
            previousSnapshot = result.previous
            spendingPace = SpendingPace.make(
                currentDaily: result.current.dailySpending,
                currentInterval: currentInterval,
                previousDaily: result.previous?.dailySpending ?? [],
                previousInterval: previousInterval,
                now: now,
                calendar: calendar
            )
            if let day = selectedPaceDay, paceDate(day) == nil { selectedPaceDay = nil }
            monthlyPoints = result.monthlyPoints
            recentTransactions = result.recentTransactions
            if isCurrentMonth {
                let dismissed = Set(dependencies.userDefaults.stringArray(forKey: Self.dismissedInsightsKey) ?? [])
                let detectionInput = (historyTxns, Array(newCommitmentsByID.values))
                let detectionCalendar = calendar
                let detected = await Task.detached(priority: .userInitiated) {
                    SpendingInsightDetector().detect(
                        transactions: detectionInput.0,
                        commitments: detectionInput.1,
                        now: now,
                        calendar: detectionCalendar
                    )
                }.value
                guard isCurrentLoad(generation, monthOffset: requestedOffset) else {
                    PerfSignpost.signposter.endInterval("DashboardLoad", signpost)
                    return generation
                }
                insights = detected.filter { !dismissed.contains($0.id) }
            } else {
                insights = []
            }
            categoriesByID = Dictionary(
                uniqueKeysWithValues: result.categories.map { ($0.id, $0) }
            )
            // Die Monatsansicht steht: sofort zeigen. Kontostände und die
            // Zahl offener Prüfungen brauchen den ganzen Bestand (bei
            // 100.000 Buchungen Sekunden) und füllen ihre Bereiche danach.
            // Beim Monatswechsel liegen sie im Cache, dort springt nichts.
            loadState = .loaded
            fxIsLoading = false
            // Erst jetzt die große Abfrage: Alle Abfragen laufen über einen
            // Persistenz-Actor, parallel gestartet stünde die Monatsansicht
            // hinter ihr in der Schlange.
            await loadWholeStoreFigures(
                needsBalances: isCurrentMonth && balancesCache?.revision != revision,
                needsSummary: !(hasLoadedReviewSummary && reviewSummaryRevision == revision),
                balanceConverter: balanceConverter,
                revision: revision
            )
            // Während der Bestandsabfrage kann ein neuer Lauf (Monatswechsel,
            // neue Daten) begonnen haben: Dann gehören Gesamtstand und
            // Reichweite ihm, nicht diesem Lauf.
            guard isCurrentLoad(generation, monthOffset: requestedOffset) else {
                PerfSignpost.signposter.endInterval("DashboardLoad", signpost)
                return generation
            }
            let balances = isCurrentMonth && balancesCache?.revision == revision ? balancesCache?.balances : nil
            if let balances {
                let calculator = LiquidityCalculator(
                    baseCurrency: dependencies.baseCurrency,
                    converter: balanceConverter
                )
                let overview = calculator.overview(of: balances.active)
                liquidity = overview.shares.isEmpty ? nil : overview
                runway = liquidity.flatMap {
                    calculator.runway(total: $0.total, monthlyPoints: result.monthlyPoints, now: today, calendar: calendar)
                }
            } else {
                liquidity = nil
                runway = nil
            }
            // Erst nach den großen Abfragen, sonst konkurrieren sie um
            // Speicher und Kerne und die Übersicht wird später fertig.
            prefetchPreviousMonth(revision: revision, today: today)
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            failure = String(localized: "Die Auswertung konnte nicht geladen werden.")
            // Die Zahl offener Prüfungen gilt für alle Monate.
            await loadWholeStoreFigures(
                needsBalances: false,
                needsSummary: !(hasLoadedReviewSummary && reviewSummaryRevision == dependencies.changeTracker.revision),
                balanceConverter: nil,
                revision: dependencies.changeTracker.revision
            )
        }
        PerfSignpost.signposter.endInterval("DashboardLoad", signpost)
        return generation
    }

    /// Prüfzahl für Seitenleiste und Kopf der Transaktionen. Sie hängt an
    /// diesem Model, das sonst nur nachlädt, solange die Übersicht vorn
    /// liegt: Nach dem Kategorisieren in der Prüfliste blieb das Badge
    /// „Prüfen · 5“ deshalb stehen. Zählt nur, wenn der Datenstand neuer ist
    /// als die letzte Zählung und keine für ihn läuft.
    func refreshReviewSummaryIfStale() async {
        let revision = dependencies.changeTracker.revision
        guard !(hasLoadedReviewSummary && reviewSummaryRevision == revision),
              reviewSummaryInFlightRevision != revision else { return }
        await loadWholeStoreFigures(
            needsBalances: false,
            needsSummary: true,
            balanceConverter: nil,
            revision: revision
        )
    }

    /// Kontostände und Prüfzahl brauchen den ganzen Bestand. Beide entstehen
    /// in EINEM Durchgang über die leichten Zeilen, Scheibe für Scheibe
    /// zusammengezählt: Bei 100.000 Buchungen liegen so nie alle Buchungen
    /// gleichzeitig im Speicher. Der Review-Count ist GLOBAL (WP13), nicht
    /// auf 6 Monate begrenzt; ältere offene Prüfungen zählen mit. Ein
    /// unlesbarer Wert lässt nur die Kontostände weg (§23), die Prüfzahl
    /// bleibt; schlägt das Lesen fehl, fehlen beide, die Monatsansicht bleibt.
    @discardableResult
    private func loadWholeStoreFigures(
        needsBalances: Bool,
        needsSummary: Bool,
        balanceConverter: CurrencyConverter?,
        revision: Int
    ) async -> Bool {
        guard needsBalances || needsSummary else { return true }
        // Merkt die laufende Zählung, damit `refreshReviewSummaryIfStale`
        // nicht denselben Durchgang über den Bestand noch einmal startet.
        if needsSummary { reviewSummaryInFlightRevision = revision }
        defer {
            if needsSummary, reviewSummaryInFlightRevision == revision {
                reviewSummaryInFlightRevision = nil
            }
        }
        do {
            let accounts = try await dependencies.accountRepository.accounts()
            let annotations = needsSummary ? try await dependencies.transactionAnnotationRepository.annotations() : []
            let reviewConverter = await dependencies.fxRateProvider.converter()
            let repository = dependencies.transactionRepository
            let baseCurrency = dependencies.baseCurrency
            let resolver = effectiveTransactionResolver
            let calendar = calendar
            let figures = try await Task.detached(priority: .userInitiated) {
                let annotationsByID = Dictionary(
                    annotations.map { ($0.transactionID, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                var movements = AccountMovementAccumulator(accounts: accounts)
                var movementsFailed = false
                var review = ReviewSummaryAccumulator(
                    baseCurrency: baseCurrency,
                    accountCurrencies: Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.currency) }),
                    converter: reviewConverter
                )
                for try await slice in repository.lightTransactionSlices() {
                    for transaction in slice {
                        if needsBalances, !movementsFailed {
                            do {
                                try movements.add(AccountMovementRow(transaction: transaction))
                            } catch {
                                movementsFailed = true
                            }
                        }
                        if needsSummary {
                            review.add(annotationsByID[transaction.id].map {
                                resolver.applying(annotation: $0, to: transaction)
                            } ?? transaction)
                        }
                    }
                }
                let balances = needsBalances && !movementsFailed
                    ? LoadAccountBalances.balances(accounts: accounts, movements: movements, converter: balanceConverter, calendar: calendar)
                    : nil
                return (balances: balances, summary: needsSummary ? review.summary(calendar: calendar) : nil)
            }.value
            // Parallele Läufe: Ein älterer Datenstand überschreibt nie einen neueren.
            if let balances = figures.balances, revision >= (balancesCache?.revision ?? .min) {
                balancesCache = (revision, balances)
            }
            if let summary = figures.summary, revision >= (reviewSummaryRevision ?? .min) {
                reviewSummary = summary
                hasLoadedReviewSummary = true
                reviewSummaryRevision = revision
            }
            return true
        } catch {
            // Die Monatsansicht bleibt gültig; Stände und Prüfhinweis fehlen nur.
            return false
        }
    }

    func category(for transaction: Transaction) -> Category? {
        guard let categoryID = transaction.categoryID else { return nil }
        return categoriesByID[categoryID]
    }

    var currency: CurrencyCode { dependencies.baseCurrency }

    var dataRevision: Int { dependencies.changeTracker.revision }


    var spendingTrendPercent: Decimal? {
        guard let current = snapshot?.totalSpending,
              let previous = previousSnapshot?.totalSpending else { return nil }
        return Self.spendingTrendPercentagePoints(current: current, previous: previous)
    }

    static func spendingTrendPercentagePoints(current: Decimal, previous: Decimal) -> Decimal? {
        guard previous > 0, current >= 0 else { return nil }
        return ((current - previous) / previous) * 100
    }

    static func roundedTrendPercentage(_ percentagePoints: Decimal) -> Int {
        NSDecimalNumber(decimal: abs(percentagePoints)).rounding(accordingToBehavior:
            NSDecimalNumberHandler(
                roundingMode: .plain,
                scale: 0,
                raiseOnExactness: false,
                raiseOnOverflow: false,
                raiseOnUnderflow: false,
                raiseOnDivideByZero: false
            )
        ).intValue
    }

    private func monthInterval(containing date: Date) -> DateInterval? {
        guard let start = calendar.date(from: calendar.dateComponents([.year, .month], from: date)),
              let end = calendar.date(byAdding: .month, value: 1, to: start) else {
            return nil
        }
        return DateInterval(start: start, end: end)
    }

}

extension DashboardModel {
    /// Lädt und misst, wann die Monatsansicht sichtbar ist und wann alles
    /// (inklusive Kontostände und Prüfzahl) fertig ist. Für Leistungstests
    /// und den Rauchtest der fertigen App.
    func measureLoad() async -> (visible: Duration, complete: Duration) {
        let clock = ContinuousClock()
        let start = clock.now
        let task = Task { await self.load() }
        var visible: Duration?
        while visible == nil {
            switch loadState {
            case .loaded, .failed: visible = clock.now - start
            case .idle, .loading: try? await Task.sleep(for: .milliseconds(2))
            }
        }
        await task.value
        return (visible ?? clock.now - start, clock.now - start)
    }
}


/// Größte Ausgabenkategorien für die iPhone-Übersicht (Betrag in Basiswährung).
struct HomeCategoryShare: Equatable, Sendable {
    let top: [CategoryTotal]
    let rest: Decimal
    let total: Decimal
}

/// Ein Hinweis auf der iPhone-Übersicht.
enum HomeHighlight: Identifiable {
    case overdue(ScheduledRecurringOccurrence)
    case budget(BudgetOverviewRow)
    case insight(SpendingInsight)

    /// Stabil je Anlass: ein Termin, ein Budget in einem Zeitraum, eine
    /// Auffälligkeit. Daran hängt „Ausblenden“.
    var id: String {
        switch self {
        case .overdue(let occurrence):
            "overdue-\(occurrence.commitmentID)-\(Int(occurrence.scheduledDate.timeIntervalSinceReferenceDate))"
        case .budget(let row):
            "budget-\(row.id)-\(Int(row.progress.period.start.timeIntervalSinceReferenceDate))"
        case .insight(let insight):
            "insight-\(insight.id)"
        }
    }
}
