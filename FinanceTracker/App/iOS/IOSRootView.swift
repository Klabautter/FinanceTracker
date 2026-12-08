import SwiftUI

struct IOSRootView: View {
    let dependencies: AppDependencies

    @AppStorage(AppearancePreference.defaultsKey) private var appearance = AppearancePreference.system.rawValue
    /// Optional: Vorschauen und Tests bauen den Root ohne Eingangsfach.
    @Environment(ImportFileInbox.self) private var importFileInbox: ImportFileInbox?
    @State private var pendingImportFile: ImportFileInbox.PendingFile?
    @State private var pendingRoute: PaletteRoute?
    @State private var selectedTab: RootTab = .overview
    @State private var overviewPath: [OverviewRoute] = []
    /// Ein Model für Übersicht und Plan: Die Übersicht zeigt, was war, der
    /// Plan-Tab aus denselben Daten, was noch verfügbar ist.
    @State private var dashboardModel: DashboardModel

    init(dependencies: AppDependencies) {
        self.dependencies = dependencies
        _dashboardModel = State(initialValue: DashboardModel(dependencies: dependencies))
    }

    /// Tab-Leiste nach den Human Interface Guidelines: die täglich genutzten
    /// Bereiche plus Suche als eigener Tab, kein „Mehr“-Sammelbecken.
    /// Konten und Einstellungen (mit Kategorien) erreicht man aus der
    /// Übersicht. Budgets, Wiederkehrendes und Sammlungen stehen nur im
    /// Plan-Tab; Links der Übersicht wechseln dorthin, statt dieselben
    /// Seiten ein zweites Mal in den Übersicht-Stapel zu legen.
    private enum RootTab: Hashable {
        case overview, transactions, planning, analytics, search
    }

    /// Unterseiten der Übersicht.
    private enum OverviewRoute: Hashable {
        case accounts, settings
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("Übersicht", systemImage: "square.grid.2x2", value: RootTab.overview) {
                NavigationStack(path: $overviewPath) {
                    tabRoot(DashboardView(
                        dependencies: dependencies,
                        model: dashboardModel,
                        onShowAllTransactions: { selectedTab = .transactions },
                        onShowBudgets: { selectedTab = .planning },
                        onShowRecurring: { selectedTab = .planning },
                        onShowAccounts: { overviewPath.append(.accounts) },
                        onShowSettings: { overviewPath.append(.settings) }
                    ))
                    .navigationDestination(for: OverviewRoute.self) { route in
                        overviewDestination(route)
                            .background(AppPalette.canvas.ignoresSafeArea())
                    }
                }
            }

            Tab("Transaktionen", systemImage: "list.bullet.rectangle", value: RootTab.transactions) {
                NavigationStack {
                    tabRoot(TransactionsView(dependencies: dependencies, pendingRoute: $pendingRoute))
                }
            }

            Tab("Plan", systemImage: "calendar.badge.clock", value: RootTab.planning) {
                NavigationStack {
                    tabRoot(IOSPlanView(dependencies: dependencies, dashboard: dashboardModel))
                }
            }

            Tab("Analyse", systemImage: "chart.pie", value: RootTab.analytics) {
                NavigationStack {
                    tabRoot(AnalyticsView(dependencies: dependencies, pendingRoute: $pendingRoute, onShowTransactionsInMonth: { scope in
                        pendingRoute = .transactionsScope(scope)
                        selectedTab = .transactions
                    }))
                }
            }

            Tab(value: RootTab.search, role: .search) {
                NavigationStack {
                    tabRoot(TransactionsView(
                        dependencies: dependencies,
                        pendingRoute: .constant(nil),
                        presentation: .search
                    ))
                }
            }
        }
        .minimizesTabBarOnScroll()
        .preferredColorScheme((AppearancePreference(rawValue: appearance) ?? .system).colorScheme)
        .sheet(item: $pendingImportFile) { file in
            AddDataSourceView(
                dependencies: dependencies,
                onDismiss: { pendingImportFile = nil },
                initialImportFile: file.url
            )
        }
        // Dateien aus anderen iOS-Apps („Öffnen in“ / Teilen): öffnet den Import
        // direkt mit der übergebenen CSV-, Excel- oder PDF-Datei.
        .onChange(of: importFileInbox?.pending, initial: true) { _, pending in
            guard pending != nil, let file = importFileInbox?.take() else { return }
            pendingImportFile = file
        }
    }

    @ViewBuilder
    private func overviewDestination(_ route: OverviewRoute) -> some View {
        switch route {
        case .accounts:
            AccountsView(dependencies: dependencies, pendingRoute: .constant(nil))
        case .settings:
            SettingsView(dependencies: dependencies)
        }
    }

    /// Wurzel eines Tabs: dieselbe weiße Fläche wie die Leseseiten auch
    /// hinter Lade-, Leer- und Fehlerzuständen (sonst springt der
    /// Hintergrund nach dem Laden von Grau auf Weiß) und der linksbündige
    /// große Titel der Hauptbereiche.
    private func tabRoot<Content: View>(_ content: Content) -> some View {
        content
            .background(AppPalette.plainCanvas.ignoresSafeArea())
            .environment(\.prefersProminentNavigationTitle, true)
    }
}

private extension View {
    /// iOS 26: Tab-Leiste schrumpft beim Scrollen, Inhalt bekommt mehr Platz.
    @ViewBuilder
    func minimizesTabBarOnScroll() -> some View {
        if #available(iOS 26.0, *) {
            tabBarMinimizeBehavior(.onScrollDown)
        } else {
            self
        }
    }
}
