#if DEBUG && os(macOS)
import AppKit
import Foundation
import SwiftUI
import Testing

@testable import FinanceTracker

/// Statische Offscreen-Galerie aller Hauptbereiche und Dialoge. Kein
/// Durchklick-Test: Views werden in einem nie angezeigten Fenster gehostet
/// und über `cacheDisplay` gerastert. Nur aktiv, wenn
/// `TEST_RUNNER_SCREEN_GALLERY_DIR` gesetzt ist; Daten stammen aus dem
/// In-Memory-Preview-Store.
@MainActor
@Suite("ScreenGalleryRender", .serialized)
struct ScreenGalleryRenderTests {

    private var outputDirectory: URL? {
        let env = ProcessInfo.processInfo.environment
        return (env["TEST_RUNNER_SCREEN_GALLERY_DIR"] ?? env["SCREEN_GALLERY_DIR"]).map(URL.init(fileURLWithPath:))
    }

    @Test("Monatsverlauf, Tagesbuchungen und Tabellen mit Testdaten")
    func rendersDaySelection() async throws {
        guard let outputDirectory else { return }
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let (dependencies, model, date) = try await selectedDayPreview()
        let privacy = PrivacyPresentationState(defaults: scratchDefaults())
        let overview = DashboardView(dependencies: dependencies, model: model)
        let sheet = DayBookingsSheet(date: date, model: model, dependencies: dependencies)
        let transaction = try #require(model.recentTransactions.first)
        let full = CGSize(width: 1_080, height: 820)
        try await render(DashboardView(dependencies: dependencies), size: full, scheme: .light, privacy: privacy, name: "overview")
        try await render(TransactionsView(dependencies: dependencies, pendingRoute: .constant(nil)), size: full, scheme: .light, privacy: privacy, name: "table")
        try await render(TransactionDetailSheet(transactionID: transaction.id, dependencies: dependencies), size: CGSize(width: 520, height: 620), scheme: .light, privacy: privacy, name: "detail")
        for hidden in [false, true] {
            privacy.hidesAmounts = hidden
            let scheme: ColorScheme = hidden ? .dark : .light
            let suffix = hidden ? "-hidden" : ""
            try await render(overview, size: full, scheme: scheme, privacy: privacy, name: "day\(suffix)")
            try await render(sheet, size: CGSize(width: 520, height: 500), scheme: scheme, privacy: privacy, name: "bookings\(suffix)")
        }
    }

    @Test("Übersicht, Konten und Analyse mit Beispieldaten")
    func rendersMainScreens() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MAIN_SCREENS_DIR"] else { return }
        let output = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let dependencies = PreviewDependencies.dependencies()
        let privacy = PrivacyPresentationState(defaults: scratchDefaults())
        let size = CGSize(width: 1_080, height: 1_000)
        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "-dark" : ""
            try await render(DashboardView(dependencies: dependencies), size: size, scheme: scheme, privacy: privacy, name: "overview\(suffix)", directory: output)
            try await render(AccountsView(dependencies: dependencies, pendingRoute: .constant(nil)), size: size, scheme: scheme, privacy: privacy, name: "accounts\(suffix)", directory: output)
            try await render(AnalyticsView(dependencies: dependencies, pendingRoute: .constant(nil)), size: size, scheme: scheme, privacy: privacy, name: "analytics\(suffix)", directory: output)
        }
        let narrow = CGSize(width: 620, height: 900)
        try await render(DashboardView(dependencies: dependencies), size: narrow, scheme: .light, privacy: privacy, name: "overview-narrow", directory: output)
        try await render(AccountsView(dependencies: dependencies, pendingRoute: .constant(nil)), size: narrow, scheme: .light, privacy: privacy, name: "accounts-narrow", directory: output)
        // Erstattungsmonat: Ausgaben unter der Nulllinie.
        let calendar = Calendar.current
        let start = try #require(calendar.date(from: DateComponents(year: 2026, month: 7, day: 1)))
        let spending: [Decimal] = [2_300, 1_900, -450, 2_100]
        let points = spending.enumerated().map { index, value in
            MonthlyCashflowPoint(monthStart: calendar.date(byAdding: .month, value: index, to: start)!, income: 2_850, spending: value)
        }
        try await render(MonthlyCashflowChart(points: points).padding(), size: CGSize(width: 700, height: 290), scheme: .light, privacy: privacy, name: "cashflow-refund", directory: output)
        // iPhone-Kurve in Breite und Höhe der Übersicht.
        let model = DashboardModel(dependencies: dependencies)
        await model.load()
        let pace = try #require(model.spendingPace)
        // Auch ein 30-Tage-Monat ohne Vormonat darf die 29 nicht abschneiden.
        let short = SpendingPace(current: pace.current, previous: [], daysInCurrentMonth: 30)
        for (name, value) in [("pace-compact", pace), ("pace-compact-30", short)] {
            try await render(SpendingPaceChart(model: model, pace: value, compact: true).frame(height: 130).padding(16),
                             size: CGSize(width: 393, height: 170), scheme: .light, privacy: privacy, name: name, directory: output)
        }
        privacy.hidesAmounts = true
        try await render(AccountsView(dependencies: dependencies, pendingRoute: .constant(nil)), size: size, scheme: .light, privacy: privacy, name: "accounts-hidden", directory: output)
        try await render(AnalyticsView(dependencies: dependencies, pendingRoute: .constant(nil)), size: size, scheme: .light, privacy: privacy, name: "analytics-hidden", directory: output)
    }

    @Test("Übersicht in allen Zuständen mit Beispieldaten")
    func rendersOverview() async throws {
        guard let directory = ProcessInfo.processInfo.environment["OVERVIEW_GALLERY_DIR"] else { return }
        let output = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let dependencies = PreviewDependencies.dependencies()
        let privacy = PrivacyPresentationState(defaults: scratchDefaults())
        // Mit Ziel „Konten“, wie im echten Fenster.
        func overview(_ dependencies: AppDependencies) -> DashboardView {
            DashboardView(dependencies: dependencies, onShowAllTransactions: {}, onShowBudgets: {}, onShowRecurring: {}, onShowAccounts: {})
        }
        let size = CGSize(width: 1_080, height: 1_180)
        try await render(overview(dependencies), size: size, scheme: .light, privacy: privacy, name: "overview", directory: output)
        try await render(overview(dependencies), size: size, scheme: .dark, privacy: privacy, name: "overview-dark", directory: output)
        try await render(overview(dependencies), size: CGSize(width: 620, height: 1_500), scheme: .light, privacy: privacy, name: "overview-narrow", directory: output)
        try await render(overview(try await quietMonthPreview()), size: size, scheme: .light, privacy: privacy, name: "overview-quiet", directory: output)
        privacy.hidesAmounts = true
        try await render(overview(dependencies), size: size, scheme: .light, privacy: privacy, name: "overview-hidden", directory: output)
    }

    @Test("Prüfliste mit Beispieldaten in der tatsächlichen Dialoggröße")
    func rendersReviewQueue() async throws {
        guard let directory = ProcessInfo.processInfo.environment["REVIEW_GALLERY_DIR"] else { return }
        let output = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let dependencies = PreviewDependencies.dependencies()
        let privacy = PrivacyPresentationState(defaults: scratchDefaults())
        let size = CGSize(width: 720, height: 540)
        for scheme in [ColorScheme.light, .dark] {
            privacy.hidesAmounts = scheme == .dark
            try await render(
                ReviewQueueView(dependencies: dependencies), size: size, scheme: scheme, privacy: privacy,
                name: scheme == .light ? "review" : "review-hidden", directory: output
            )
        }
        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        let entry = try #require(model.suggestedCategorizeEntries.first)
        privacy.hidesAmounts = false
        let picker = ReviewCategoryPicker(model: model, entry: entry, onChoose: { _, _ in }, onCreate: { _, _, _ in }, onClose: {})
        try await render(picker, size: CGSize(width: 440, height: 510), scheme: .light,
                         privacy: privacy, name: "review-picker", directory: output)
    }

    @Test("Alle Bereiche und Dialoge rendern offscreen")
    func rendersGallery() async throws {
        guard outputDirectory != nil else { return }
        let dependencies = PreviewDependencies.dependencies()
        let privacy = PrivacyPresentationState(defaults: scratchDefaults())
        let schemes: [ColorScheme] = (ProcessInfo.processInfo.environment["SCREEN_GALLERY_DARK"] ?? ProcessInfo.processInfo.environment["TEST_RUNNER_SCREEN_GALLERY_DARK"]) == "1" ? [.light, .dark] : [.light]

        for scheme in schemes {
            let suffix = scheme == .dark ? "-dark" : ""
            for section in AppSection.allCases {
                try await render(
                    MacRootView(dependencies: dependencies, initialSection: section),
                    size: CGSize(width: 1_320, height: 860),
                    scheme: scheme,
                    privacy: privacy,
                    name: "screen-\(section.rawValue)\(suffix)"
                )
            }

            // Leerzustände: frischer Store ohne Transaktionen, aber mit
            // Systemkategorien (wie nach „alles löschen").
            let emptyStore = try SwiftDataStore(inMemory: true)
            let emptyDependencies = AppDependencies.make(container: emptyStore.container, baseCurrency: .eur)
            await SystemCatalogSeeder(dependencies: emptyDependencies).seedIfNeeded()
            for section in AppSection.allCases {
                try await render(
                    MacRootView(dependencies: emptyDependencies, initialSection: section),
                    size: CGSize(width: 1_320, height: 860),
                    scheme: scheme,
                    privacy: privacy,
                    name: "empty-\(section.rawValue)\(suffix)"
                )
            }

            let transactions = try await dependencies.transactionRepository.recentTransactions(limit: 20)
            let transaction = try #require(transactions.first { $0.amount.amount < 0 })
            let accounts = try await dependencies.accountRepository.accounts()
            let account = try #require(accounts.first)
            let commitments = try await dependencies.recurringCommitmentRepository.commitments()
            let categories = try await dependencies.categoryRepository.categories()
            let budgetsModel = BudgetsModel(dependencies: dependencies)
            await budgetsModel.load()
            let pocketsModel = PocketsModel(dependencies: dependencies)
            await pocketsModel.load()
            let month = Calendar.current.dateInterval(of: .month, for: Date())!

            var dialogs: [(String, AnyView, CGSize)] = [
                ("add-transaction", AnyView(AddTransactionSheet(dependencies: dependencies, onSaved: {})), CGSize(width: 560, height: 640)),
                ("transaction-detail", AnyView(TransactionDetailSheet(transactionID: transaction.id, dependencies: dependencies)), CGSize(width: 640, height: 820)),
                ("transaction-split", AnyView(TransactionSplitSheet(parent: transaction, dependencies: dependencies, onSaved: {})), CGSize(width: 560, height: 600)),
                ("review-queue", AnyView(ReviewQueueView(dependencies: dependencies)), CGSize(width: 820, height: 640)),
                ("command-palette", AnyView(CommandPaletteView(dependencies: dependencies, reviewCount: 3, onSelect: { _ in })), CGSize(width: 640, height: 520)),
                ("settings", AnyView(SettingsView(dependencies: dependencies)), CGSize(width: 680, height: 720)),
                ("storage-error", AnyView(StorageRecoveryView(message: rareScreenStorageMessage, retryAction: {})), CGSize(width: 900, height: 560)),
                ("backup-password", AnyView(BackupPasswordSheet(request: .export, errorMessage: nil, onExport: { _, _ in }, onUnlock: { _ in })), CGSize(width: 420, height: 280)),
                ("import-running", AnyView(Form { ImportProgressRow(progress: .reading, cancel: {}); ImportProgressRow(progress: .pdf(page: 3, total: 8, ocr: false), cancel: {}) }.financeFormStyle()), CGSize(width: 560, height: 200)),
                ("add-data-source", AnyView(AddDataSourceView(dependencies: dependencies, onDismiss: {})), CGSize(width: 620, height: 600)),
                ("bank-connect", AnyView(BankConnectView(dependencies: dependencies, onDone: {})), CGSize(width: 640, height: 720)),
                ("import", AnyView(ImportView(dependencies: dependencies)), CGSize(width: 720, height: 720)),
                ("account-detail", AnyView(AccountDetailSheet(account: account, connectionName: "Enable Banking", lastSync: Date(), dependencies: dependencies)), CGSize(width: 640, height: 720)),
                ("category-editor", AnyView(CategoryEditorSheet(dependencies: dependencies, editing: nil, onSaved: {})), CGSize(width: 560, height: 640)),
                ("account-editor", AnyView(AccountEditorSheet(dependencies: dependencies, onSaved: {})), CGSize(width: 520, height: 560)),
                ("rule-builder", AnyView(RuleBuilderSheet(dependencies: dependencies, onSaved: {})), CGSize(width: 560, height: 600)),
                ("add-budget", AnyView(AddBudgetSheet(dependencies: dependencies, editing: nil, onSaved: {})), CGSize(width: 560, height: 720)),
                ("pocket-editor", AnyView(PocketEditorSheet(model: pocketsModel, editing: nil)), CGSize(width: 560, height: 640)),
                ("recurring-create", AnyView(FixkostenCreateSheet(dependencies: dependencies, onSaved: {})), CGSize(width: 560, height: 560)),
                ("merchant-detail", AnyView(MerchantDetailSheet(merchantName: transaction.effectiveMerchantName, scope: AnalyticsScope(rangeTitle: "Dieser Monat", query: TransactionQuery(dateInterval: month), accountNames: [], categoryNames: [], source: nil), dependencies: dependencies)), CGSize(width: 640, height: 640)),
                ("category-drilldown", AnyView(CategoryDrilldownSheet(categoryID: categories.first?.id, categoryName: categories.first?.name ?? "", dateInterval: month, currency: .eur, dependencies: dependencies)), CGSize(width: 640, height: 640)),
            ]
            if let commitment = commitments.first {
                dialogs.append(("recurring-detail", AnyView(FixkostenDetailSheet(commitment: commitment, dependencies: dependencies, onChanged: {})), CGSize(width: 640, height: 760)))
            }
            if let progress = budgetsModel.progresses.first {
                dialogs.append(("budget-detail", AnyView(BudgetDetailSheet(progress: progress, dependencies: dependencies, onEdit: {})), CGSize(width: 640, height: 760)))
            }
            for (name, view, size) in dialogs {
                try await render(view, size: size, scheme: scheme, privacy: privacy, name: "dialog-\(name)\(suffix)")
            }
        }
    }

    private func render<V: View>(_ view: V, size: CGSize, scheme: ColorScheme, privacy: PrivacyPresentationState, name: String, directory: URL? = nil) async throws {
        let root = view
            .environment(privacy)
            .environment(\.colorScheme, scheme)
            .frame(width: size.width, height: size.height)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -30_000, y: -30_000), size: size),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        // Laden der `.task`-Modifier abwarten.
        for _ in 0..<12 {
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
        }
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let target = try #require(directory ?? outputDirectory)
        try png.write(to: target.appendingPathComponent("\(name).png"))
        window.contentView = nil
        window.close()
    }

    private func scratchDefaults() -> UserDefaults {
        let suite = UserDefaults(suiteName: "ScreenGallery-\(UUID().uuidString)")!
        suite.set(false, forKey: PrivacyPresentationState.defaultsKey)
        return suite
    }
}
#endif
