import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Berechnet den Widget-Stand wie die Übersicht (dieselben Zahlen wie
/// Kurzbefehle und Dashboard) und legt ihn im App-Group-Ordner ab.
@MainActor
enum WidgetSnapshotPublisher {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasBudgetRepository & HasCategoryRepository & HasChangeTracker & HasFxRateProvider & HasImportBatchRepository & HasPreferences & HasRecurringCommitmentRepository & HasTransactionAnnotationRepository & HasTransactionRepository & HasTransactionSplitRepository & HasUserDefaults

    static func makeSnapshot(
        dependencies: Dependencies,
        hidesAmounts: Bool,
        now: Date = Date()
    ) async -> WidgetSnapshot? {
        let model = DashboardModel(dependencies: dependencies)
        await model.load()
        guard let analytics = model.snapshot else { return nil }
        let budgets = model.attentionBudgets.prefix(3).map { progress in
            WidgetSnapshot.BudgetLine(
                id: progress.budget.id,
                name: progress.budget.name,
                systemIconName: progress.budget.systemIconName,
                spent: progress.spent,
                limit: progress.effectiveLimit,
                currency: progress.currency.rawValue,
                colorToken: progress.budget.leadCategory(in: model.categoriesByID)?.colorToken.rawValue
            )
        }
        return WidgetSnapshot(
            updatedAt: now,
            currency: dependencies.baseCurrency.rawValue,
            monthSpending: analytics.totalSpending,
            availableUntilMonthEnd: model.plan?.free,
            budgets: Array(budgets),
            hidesAmounts: hidesAmounts,
            availableUntilSalary: model.plan.map { $0.period.kind != .calendarMonth },
            excludedCurrencies: model.plan?.forecast.foreignCurrenciesExcluded.map(\.rawValue)
        )
    }

    /// Schreibt den Stand und lässt die Widgets neu zeichnen. Ohne App-Group
    /// (Debug-Build ohne Team-ID) passiert nichts.
    static func publish(dependencies: Dependencies, hidesAmounts: Bool, store: WidgetSnapshotStore? = .shared()) async {
        guard let store,
              let snapshot = await makeSnapshot(dependencies: dependencies, hidesAmounts: hidesAmounts) else { return }
        do {
            try store.write(snapshot)
            #if canImport(WidgetKit)
            WidgetCenter.shared.reloadAllTimelines()
            #endif
        } catch {
            // Die Widgets zeigen dann weiter den letzten Stand mit Datum.
        }
    }
}
