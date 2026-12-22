#if DEBUG && os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit

@testable import FinanceTracker

/// Offscreen-Galerie der iOS-Screens auf iPhone-Größe (393 × 852 pt).
/// Nur aktiv, wenn `TEST_RUNNER_IOS_GALLERY_DIR` gesetzt ist.
@MainActor
@Suite("IOSScreenGalleryRender", .serialized)
struct IOSScreenGalleryRenderTests {
    private var outputDirectory: URL? {
        let env = ProcessInfo.processInfo.environment
        return (env["TEST_RUNNER_IOS_GALLERY_DIR"] ?? env["IOS_GALLERY_DIR"]).map(URL.init(fileURLWithPath:))
    }

    @Test("Monatsverlauf und Tagesbuchungen auf iPhone-Breite")
    func rendersDaySelection() async throws {
        guard let outputDirectory else { return }
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let (dependencies, model, date) = try await selectedDayPreview()
        let defaults = try #require(UserDefaults(suiteName: "day-gallery-\(UUID().uuidString)"))
        let privacy = PrivacyPresentationState(defaults: defaults, forcedHidesAmounts: false)
        let size = CGSize(width: 393, height: 852)
        let overview = NavigationStack { DashboardView(dependencies: dependencies, model: model) }
        let sheet = DayBookingsSheet(date: date, model: model, dependencies: dependencies)
        try await render(NavigationStack { DashboardView(dependencies: dependencies) }, size: size, style: .light, privacy: privacy, to: outputDirectory.appendingPathComponent("overview.png"))
        try await render(NavigationStack { TransactionsView(dependencies: dependencies, pendingRoute: .constant(nil)) }, size: size, style: .light, privacy: privacy, to: outputDirectory.appendingPathComponent("transactions.png"))
        for hidden in [false, true] {
            privacy.hidesAmounts = hidden
            let style: UIUserInterfaceStyle = hidden ? .dark : .light
            let suffix = hidden ? "-hidden" : ""
            try await render(overview, size: size, style: style, privacy: privacy, to: outputDirectory.appendingPathComponent("day\(suffix).png"))
            try await render(sheet, size: size, style: style, privacy: privacy, to: outputDirectory.appendingPathComponent("bookings\(suffix).png"))
        }
    }

    @Test("Übersicht und Plan in allen Zuständen")
    func rendersOverviewAndPlan() async throws {
        guard let directory = ProcessInfo.processInfo.environment["OVERVIEW_GALLERY_DIR"] else { return }
        let output = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let dependencies = PreviewDependencies.dependencies()
        let quiet = try await quietMonthPreview()
        let model = DashboardModel(dependencies: dependencies)
        await model.load()
        let defaults = try #require(UserDefaults(suiteName: "overview-gallery-\(UUID().uuidString)"))
        let privacy = PrivacyPresentationState(defaults: defaults, forcedHidesAmounts: false)
        let phone = CGSize(width: 393, height: 852)
        func overview(_ dependencies: AppDependencies) -> some View {
            NavigationStack { DashboardView(dependencies: dependencies, onShowBudgets: {}, onShowRecurring: {}, onShowAccounts: {}, onShowSettings: {}) }
        }
        let plan = NavigationStack { IOSPlanView(dependencies: dependencies, dashboard: model) }
        func save(_ view: some View, _ name: String, size: CGSize, style: UIUserInterfaceStyle = .light) async throws {
            try await render(view, size: size, style: style, privacy: privacy, to: output.appendingPathComponent("\(name).png"))
        }
        try await save(overview(dependencies), "overview", size: phone)
        try await save(overview(dependencies), "overview-dark", size: phone, style: .dark)
        try await save(overview(dependencies), "overview-narrow", size: CGSize(width: 320, height: 852))
        try await save(overview(dependencies).environment(\.dynamicTypeSize, .accessibility2), "overview-large-type", size: CGSize(width: 393, height: 1_300))
        try await save(overview(quiet), "overview-quiet", size: phone)
        try await save(plan, "plan", size: CGSize(width: 393, height: 1_100))
        privacy.hidesAmounts = true
        try await save(overview(dependencies), "overview-hidden", size: phone)
        try await save(plan, "plan-hidden", size: CGSize(width: 393, height: 1_100))
    }

    @Test("Alle iOS-Hauptbereiche rendern auf iPhone-Breite")
    func rendersIOSGallery() async throws {
        guard let outputDirectory else { return }
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let dependencies = PreviewDependencies.dependencies()
        let capture = CaptureWalletPayment(dependencies: dependencies)
        for (card, merchant, body) in [
            ("Beispielkarte", "Bistro Nord. Musterstadt, Musterstadt", "12,30 €"),
            ("Beispielkarte", "Spar Gourmet", "Zahlung über 5,00 € abgelehnt"),
            ("Girokonto", "Spar Gourmet", "4,50 €"),
        ] {
            _ = try? await capture.execute(.init(notificationText: body, merchant: merchant, cardName: card))
        }
        let privacy = PrivacyPresentationState(defaults: UserDefaults(suiteName: "ios-gallery-\(UUID().uuidString)") ?? .standard)
        let size = CGSize(width: 393, height: 852)

        let screens: [(String, AnyView)] = [
            ("01-overview", AnyView(NavigationStack { DashboardView(dependencies: dependencies) })),
            ("02-transactions", AnyView(NavigationStack { TransactionsView(dependencies: dependencies, pendingRoute: .constant(nil)) })),
            ("03-analytics", AnyView(NavigationStack { AnalyticsView(dependencies: dependencies, pendingRoute: .constant(nil)) }.environment(\.prefersProminentNavigationTitle, true))),
            ("04-accounts", AnyView(NavigationStack { AccountsView(dependencies: dependencies, pendingRoute: .constant(nil)) })),
            ("05-budgets", AnyView(NavigationStack { BudgetsView(dependencies: dependencies) })),
            ("06-recurring", AnyView(NavigationStack { FixkostenView(dependencies: dependencies) })),
            ("07-pockets", AnyView(NavigationStack { PocketsView(dependencies: dependencies) })),
            ("08-categories", AnyView(NavigationStack { CategoriesView(dependencies: dependencies) })),
            ("09-settings", AnyView(NavigationStack { SettingsView(dependencies: dependencies) })),
            ("10-import", AnyView(NavigationStack { ImportView(dependencies: dependencies) })),
            ("12-wallet-capture", AnyView(NavigationStack { WalletCaptureView(dependencies: dependencies) })),
            ("11-bank-connect", AnyView(NavigationStack { BankConnectView(dependencies: dependencies, onDone: {}) })),
        ]

        for (name, view) in screens {
            try await render(view, size: size, style: .light, privacy: privacy, to: outputDirectory.appendingPathComponent("\(name).png"))
        }
        for (name, view) in screens where !["10-import", "11-bank-connect", "12-wallet-capture"].contains(name) {
            try await render(view, size: size, style: .dark, privacy: privacy, to: outputDirectory.appendingPathComponent("\(name)-dark.png"))
        }
    }

    /// Dasselbe Konto, dieselbe Kategorie und derselbe Begriff wie auf dem
    /// Mac: Detailseiten, Auswahllisten und Widget.
    @Test("Plan, Details und Auswahllisten in Hell und Dunkel")
    func rendersDetails() async throws {
        guard let outputDirectory else { return }
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let dependencies = PreviewDependencies.dependencies()
        let dashboard = DashboardModel(dependencies: dependencies)
        await dashboard.load()
        let budgets = BudgetsModel(dependencies: dependencies)
        await budgets.load()
        let pockets = PocketsModel(dependencies: dependencies)
        await pockets.load()
        let progress = try #require(budgets.progresses.first)
        let commitment = try #require(try await dependencies.recurringCommitmentRepository.commitments().first)
        let transaction = try #require(try await dependencies.transactionRepository.recentTransactions(limit: 20).first { $0.amount.amount < 0 })
        let snapshot = await WidgetSnapshotPublisher.makeSnapshot(dependencies: dependencies, hidesAmounts: false)
        let privacy = PrivacyPresentationState(defaults: try #require(UserDefaults(suiteName: "ios-details-\(UUID().uuidString)")), forcedHidesAmounts: false)
        let screens: [(String, AnyView)] = [
            ("20-plan", AnyView(NavigationStack { IOSPlanView(dependencies: dependencies, dashboard: dashboard) })),
            ("21-budget-detail", AnyView(BudgetDetailSheet(progress: progress, dependencies: dependencies, onEdit: {}))),
            ("22-recurring-detail", AnyView(FixkostenDetailSheet(commitment: commitment, dependencies: dependencies, onChanged: {}))),
            ("23-transaction-detail", AnyView(TransactionDetailSheet(transactionID: transaction.id, dependencies: dependencies))),
            ("24-add-transaction", AnyView(AddTransactionSheet(dependencies: dependencies, onSaved: {}))),
            ("25-review-queue", AnyView(ReviewQueueView(dependencies: dependencies))),
            ("26-pocket-editor", AnyView(PocketEditorSheet(model: pockets, editing: nil))),
            ("27-recurring-create", AnyView(FixkostenCreateSheet(dependencies: dependencies, onSaved: {}))),
            ("28-add-budget", AnyView(AddBudgetSheet(dependencies: dependencies, editing: nil, onSaved: {}))),
            ("29-widget-budgets", AnyView(BudgetsWidgetContent(snapshot: snapshot).padding().frame(width: 338, height: 158))),
        ]
        for (name, view) in screens {
            for style in [UIUserInterfaceStyle.light, .dark] {
                try await render(view, size: CGSize(width: 393, height: 852), style: style, privacy: privacy,
                                 to: outputDirectory.appendingPathComponent("\(name)\(style == .dark ? "-dark" : "").png"))
            }
        }
    }

    /// Was man selten sieht: erster Start, Fehler, leer, laufender Import,
    /// Backup-Passwort.
    @Test("Seltene Bildschirme in Hell und Dunkel")
    func rendersRareScreens() async throws {
        guard let outputDirectory else { return }
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let store = try SwiftDataStore(inMemory: true)
        let empty = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let privacy = PrivacyPresentationState(defaults: try #require(UserDefaults(suiteName: "ios-rare-\(UUID().uuidString)")), forcedHidesAmounts: false)
        let screens: [(String, AnyView)] = [
            ("30-first-start", AnyView(NavigationStack { DashboardView(dependencies: empty) })),
            ("31-add-data", AnyView(AddDataSourceView(dependencies: empty, onDismiss: {}))),
            ("32-storage-error", AnyView(StorageRecoveryView(message: rareScreenStorageMessage, retryAction: {}))),
            ("33-load-error", AnyView(ErrorStateView(message: "Budgets konnten nicht geladen werden.", retryAction: {}).background(AppPalette.canvas))),
            ("34-review-done", AnyView(ReviewQueueView(dependencies: empty))),
            ("35-backup-password", AnyView(BackupPasswordSheet(request: .export, errorMessage: nil, onExport: { _, _ in }, onUnlock: { _ in }))),
            ("36-import-running", AnyView(Form { ImportProgressRow(progress: .reading, cancel: {}); ImportProgressRow(progress: .pdf(page: 3, total: 8, ocr: false), cancel: {}) }.financeFormStyle())),
            ("37-category-editor", AnyView(CategoryEditorSheet(dependencies: empty, editing: nil, onSaved: {}))),
            ("38-account-editor", AnyView(AccountEditorSheet(dependencies: empty, onSaved: {}))),
        ]
        for (name, view) in screens {
            for style in [UIUserInterfaceStyle.light, .dark] {
                try await render(view, size: CGSize(width: 393, height: 852), style: style, privacy: privacy,
                                 to: outputDirectory.appendingPathComponent("\(name)\(style == .dark ? "-dark" : "").png"))
            }
        }
    }

    private func render<V: View>(
        _ view: V,
        size: CGSize,
        style: UIUserInterfaceStyle,
        privacy: PrivacyPresentationState,
        to url: URL
    ) async throws {
        let root = view
            .environment(privacy)
            .environment(ImportFileInbox())
        let controller = UIHostingController(rootView: root)
        controller.overrideUserInterfaceStyle = style

        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window: UIWindow
        if let scene {
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
        } else {
            window = UIWindow(frame: CGRect(origin: .zero, size: size))
        }
        window.overrideUserInterfaceStyle = style
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()

        // Asynchrone `.task`-Loads der Models abwarten.
        for _ in 0..<18 {
            try? await Task.sleep(for: .milliseconds(80))
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
        }

        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        window.isHidden = true
        window.rootViewController = nil

        if let data = image.pngData() {
            try data.write(to: url, options: .atomic)
        }
    }
}
#endif
