import Foundation

@MainActor
@Observable
final class BudgetsModel {
    /// Nur, was dieses Model nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasBaseCurrency & HasBudgetRepository & HasCategoryRepository & HasChangeTracker & HasFxRateProvider & HasRecurringCommitmentRepository & HasTransactionAnnotationRepository & HasTransactionRepository & HasTransactionSplitRepository

    private let dependencies: Dependencies
    private let calendar: Calendar
    private let now: @Sendable () -> Date
    private let progressLoader: LoadBudgetProgresses

    private(set) var progresses: [BudgetProgress] = []
    /// Kategorien für Symbolfarben (reine Darstellung).
    private(set) var categoriesByID: [UUID: Category] = [:]

    /// Kategorie, deren Farbe ein Budget trägt (die erste zugeordnete).
    func primaryCategory(for progress: BudgetProgress) -> Category? {
        progress.budget.categoryIDs.first.flatMap { categoriesByID[$0] }
    }
    /// Laden (AGENTS #37); Speicher-, Lösch- und Eingabefehler stehen
    /// getrennt in `actionError`.
    private(set) var loadState: LoadState = .idle
    private(set) var actionError: String?

    func dismissActionError() {
        actionError = nil
    }
    var isLoading: Bool { loadState.isLoading }
    private(set) var currency: CurrencyCode = .eur
    /// FX-Status für UI-Debug (Quelle live/cache/fallback + Stand, `nil` =
    /// keine Fremdwährung im Scope). Fallback blockiert nie.
    private(set) var fxSnapshot: FXRateSnapshot?
    private(set) var fxIsLoading = false
    private(set) var salaryCycleFallbackBudgetIDs: Set<UUID> = []

    var salaryCycleFallbackWarning: String? {
        guard !salaryCycleFallbackBudgetIDs.isEmpty else { return nil }
        return String(localized: "Mindestens ein Gehaltszyklus-Budget wird mangels ausreichender Gehaltshistorie im Kalendermonat berechnet.")
    }

    var dataRevision: Int { dependencies.changeTracker.revision }

    init(
        dependencies: Dependencies,
        calendar: Calendar = .current,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.dependencies = dependencies
        self.calendar = calendar
        self.now = now
        self.currency = dependencies.baseCurrency
        self.progressLoader = LoadBudgetProgresses(
            budgetRepository: dependencies.budgetRepository,
            transactionRepository: dependencies.transactionRepository,
            annotationRepository: dependencies.transactionAnnotationRepository,
            splitRepository: dependencies.transactionSplitRepository,
            commitmentRepository: dependencies.recurringCommitmentRepository,
            fxRateProvider: dependencies.fxRateProvider
        )
    }

    /// Während eines Ladens kam ein weiterer Anstoß: danach erneut laden.
    @ObservationIgnored private var reloadRequested = false

    func load() async {
        guard !isLoading else {
            reloadRequested = true
            return
        }
        loadState = .loading
        fxIsLoading = true
        var failure: String?
        let signpost = PerfSignpost.signposter.beginInterval("BudgetLoad")
        defer {
            PerfSignpost.signposter.endInterval("BudgetLoad", signpost)
            loadState = failure.map { .failed($0) } ?? .loaded
            fxIsLoading = false
        }
        reloadRequested = false
        failure = await loadOnce()
        while reloadRequested {
            reloadRequested = false
            // Eigener Task: Wer das erste Laden begonnen hat, kann schon
            // abgebrochen sein; der spätere Anstoß gilt trotzdem.
            failure = await Task { await self.loadOnce() }.value
        }
    }

    private func loadOnce() async -> String? {
        do {
            let result = try await progressLoader.execute(
                now: now(),
                calendar: calendar,
                baseCurrency: dependencies.baseCurrency
            )
            progresses = result.progresses
            // Farben sind Zierde: Fehlen sie, bleibt das Budget lesbar.
            if let categories = try? await dependencies.categoryRepository.categories() {
                categoriesByID = Dictionary(categories.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
            fxSnapshot = result.fxSnapshot
            salaryCycleFallbackBudgetIDs = result.salaryCycleFallbackBudgetIDs
            return nil
        } catch {
            return String(localized: "Budgets konnten nicht geladen werden.")
        }
    }

    func delete(_ budget: Budget) async {
        do {
            try await dependencies.budgetRepository.delete(id: budget.id)
            await load()
            dependencies.changeTracker.markChanged()
            actionError = nil // Erfolg: alter Fehlerhinweis ist erledigt
        } catch {
            actionError = String(localized: "Budget konnte nicht gelöscht werden.")
        }
    }

    // MARK: - Summen (WP11 Currency Safety)

    /// WP11: Budgets laufen in der aktuellen Produktphase nur in Base
    /// Currency. Fremdwährungs-Budgets fließen NICHT in die Summen und
    /// werden separat gemeldet (kein stilles Mischen).
    var foreignBudgetCurrencies: [CurrencyCode] {
        Set(progresses.map(\.currency).filter { $0 != dependencies.baseCurrency })
            .sorted { $0.rawValue < $1.rawValue }
    }

    /// Buchungen in Währungen ohne Referenzkurs sind bewusst NICHT im
    /// Verbrauch enthalten; das darf nicht still passieren.
    /// (Fremdwährungen MIT Kurs zählen umgerechnet mit, §28.)
    var unconvertibleCurrencies: [CurrencyCode] {
        Set(progresses.flatMap(\.excludedCurrencies))
            .sorted { $0.rawValue < $1.rawValue }
    }

    /// Summe der wirksamen Limits (inkl. Übertrag), dieselbe Basis wie
    /// Zeilen, Status und Prognose der einzelnen Budgets.
    var totalLimit: Decimal {
        progresses
            .filter { $0.currency == dependencies.baseCurrency }
            .reduce(into: Decimal(0)) { $0 += $1.effectiveLimit }
    }

    /// Übertrag aus Vorperioden, der im Gesamtlimit steckt.
    var totalCarriedOver: Decimal {
        progresses
            .filter { $0.currency == dependencies.baseCurrency }
            .reduce(into: Decimal(0)) { $0 += $1.effectiveLimit - $1.limit }
    }

    var totalSpent: Decimal {
        progresses
            .filter { $0.currency == dependencies.baseCurrency }
            .reduce(into: Decimal(0)) { $0 += $1.spent }
    }
}
