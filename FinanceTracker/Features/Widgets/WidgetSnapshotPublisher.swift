import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Berechnet den Widget-Stand wie die Übersicht (dieselben Zahlen wie
/// Plan, Kurzbefehle und Dashboard) und legt ihn im App-Group-Ordner ab.
@MainActor
enum WidgetSnapshotPublisher {
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasBudgetRepository & HasCategoryRepository & HasChangeTracker & HasFxRateProvider & HasImportBatchRepository & HasPreferences & HasRecurringCommitmentRepository & HasTransactionAnnotationRepository & HasTransactionRepository & HasTransactionSplitRepository & HasUserDefaults

    static func makeSnapshot(
        dependencies: Dependencies,
        hidesAmounts: Bool,
        now: Date = Date()
    ) async -> WidgetSnapshot? {
        let model = DashboardModel(dependencies: dependencies, now: { now })
        await model.load()
        guard let pace = model.spendingPace else { return nil }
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
            monthSpending: model.plan?.spent ?? pace.currentTotal,
            availableUntilMonthEnd: model.plan?.free,
            budgets: Array(budgets),
            hidesAmounts: hidesAmounts,
            availableUntilSalary: model.plan.map { $0.period.kind != .calendarMonth },
            excludedCurrencies: model.plan?.forecast.foreignCurrenciesExcluded.map(\.rawValue),
            isPlanIncomplete: model.isPlanningDataIncomplete
        )
    }

    /// Schreibt den Stand und lässt die Widgets neu zeichnen. Ohne App-Group
    /// (Debug-Build ohne Team-ID) passiert nichts.
    ///
    /// Ohne `hidesAmounts` gilt die gespeicherte Einstellung.
    static func publish(
        dependencies: Dependencies,
        hidesAmounts: Bool? = nil,
        store: WidgetSnapshotStore? = .shared()
    ) async {
        let hidesAmounts = hidesAmounts
            ?? dependencies.userDefaults.bool(forKey: PrivacyPresentationState.defaultsKey)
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
