import SwiftUI

struct MacRootView: View {
    let dependencies: AppDependencies
    @State private var navigationState = AppSectionNavigationState()
    /// Fenster dieser Ansicht, für die Sperre hinter offenen Rückfragen.
    @State private var hostWindow = HostWindowReference()
    @State private var dashboardModel: DashboardModel
    /// Ein item-basiertes Sheet für alles, was das Hauptfenster selbst zeigt
    /// (mehrere `sheet(isPresented:)` am selben View erzeugen leere Sheets).
    enum RootSheet: Identifiable {
        case commandPalette
        case importFile(ImportFileInbox.PendingFile)

        var id: String {
            switch self {
            case .commandPalette: "command-palette"
            case .importFile(let file): "import-\(file.id.uuidString)"
            }
        }
    }
    @State private var rootSheet: RootSheet?
    @State private var refreshString = RefreshString()
    @State private var choosingStatement = false
    @State private var fileSelectionFailed = false
    /// Optional: Vorschauen und Layout-Tests bauen das Fenster ohne Eingangsfach.
    @Environment(ImportFileInbox.self) private var importFileInbox: ImportFileInbox?
    /// WP24: Ausstehende Palette-Deep-Links für die Ziel-Screens.
    @State private var pendingRoute: PaletteRoute?
    @Environment(\.openSettings) private var openSettings

    init(dependencies: AppDependencies, initialSection: AppSection = .overview) {
        self.dependencies = dependencies
        var navigation = AppSectionNavigationState()
        navigation.select(initialSection)
        _navigationState = State(initialValue: navigation)
        _dashboardModel = State(initialValue: DashboardModel(dependencies: dependencies))
    }

    private var selection: Binding<AppSection?> {
        Binding(
            get: { navigationState.selection },
            set: { if let section = $0 { navigationState.select(section) } }
        )
    }

    var body: some View {
        workspace
        // Halbbild auf dem 15"-MacBook (855 pt) soll gehen, kleiner nicht:
        // Der Inhalt ist für diese Breite gebaut; schmaler quetscht sich die
        // Tabelle und das Layout wird teurer. 840 lässt Platz für die Ränder
        // beim Andocken.
        .frame(minWidth: 840, minHeight: 600)
        // Rollbalken folgen der Systemeinstellung („Rollbalken einblenden").
    }

    private var reviewBadgeCount: Int? {
        guard dashboardModel.hasLoadedReviewSummary else { return nil }
        let count = dashboardModel.reviewSummary.totalCount
        return count > 0 ? count : nil
    }

    private var workspace: some View {
        NavigationSplitView {
            List(selection: selection) {
                ForEach(AppSection.sidebarGroups, id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.sections) { section in
                            Label(section.sidebarTitle, systemImage: section.systemImage)
                                .badge(section == .transactions ? (reviewBadgeCount ?? 0) : 0)
                                .tag(section)
                            .accessibilityIdentifier("sidebar-\(section.identifierName)")
                        }
                    }
                }
                Section {
                    Button {
                        openSettings()
                    } label: {
                        Label(String(localized: "Einstellungen", comment: "Sidebar-Eintrag: Einstellungen öffnen"), systemImage: "gearshape")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Einstellungen", comment: "Sidebar-Eintrag: Einstellungen öffnen"))
                    .accessibilityIdentifier("sidebar-Einstellungen")
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 280)
        } detail: {
            detailView
                .navigationTitle(navigationState.selection.title)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) { PrivacyToggleToolbarButton() }
                }
                // Sonst färbt das System die Leiste je nach Bereich und
                // Scrollstand mal weiß, mal grau. Die Fläche dahinter zeichnet
                // `detailView`, damit die Seitenleiste ungeteilt bleibt.
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        }
        // WP22: ⌘K läuft über die native Command-Bar (FinanceCommands),
        // der unsichtbare 0×0-Shortcut-Button ist entfernt.
        .readingHostWindow(into: hostWindow)
        // Prüf-Badge (Seitenleiste, Kopf der Transaktionen) nach jeder
        // Änderung, auch wenn die Übersicht nicht vorn liegt. Entprellt,
        // damit eine Folge von Schreibvorgängen nur einmal zählt.
        .task(id: dependencies.changeTracker.revision) {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await dashboardModel.refreshReviewSummaryIfStale()
        }
        // Nicht hinter einer offenen Rückfrage (WindowModality).
        .focusedSceneValue(\.openCommandPalette, OpenCommandPaletteAction {
            WindowModality.performUnlessModal(in: hostWindow.window) { rootSheet = .commandPalette }
        })
        .focusedSceneValue(\.openReviewQueue, OpenReviewQueueAction {
            WindowModality.performUnlessModal(in: hostWindow.window) { openReviewQueue() }
        })
        .focusedSceneValue(\.openStatement, OpenStatementAction {
            WindowModality.performUnlessModal(in: hostWindow.window) { choosingStatement = true }
        })
        .fileImporter(isPresented: $choosingStatement, allowedContentTypes: ImportView.supportedContentTypes) { result in
            switch result {
            case .success(let url):
                rootSheet = .importFile(ImportFileInbox.PendingFile(url: url))
            case .failure(let error):
                fileSelectionFailed = (error as? CocoaError)?.code != .userCancelled
            }
        }
        .alert("Die Dateiauswahl ist fehlgeschlagen. Bitte versuche es erneut.", isPresented: $fileSelectionFailed) {
            Button("OK", role: .cancel) {}
        }
        .focusedSceneValue(\.selectSection, SelectSectionAction { section in
            WindowModality.performUnlessModal(in: hostWindow.window) { navigationState.select(section) }
        })
        .focusedSceneValue(\.syncAllBanks, bankSyncAction)
        .sheet(item: $rootSheet) { sheet in
            switch sheet {
            case .commandPalette:
                CommandPaletteView(
                    dependencies: dependencies,
                    reviewCount: dashboardModel.hasLoadedReviewSummary ? dashboardModel.reviewSummary.totalCount : nil,
                    onSelect: { route in
                        handleRoute(route)
                    }
                )
            case .importFile(let file):
                AddDataSourceView(
                    dependencies: dependencies,
                    onDismiss: { rootSheet = nil },
                    initialImportFile: file.url
                )
                .frame(minWidth: 560, minHeight: 560)
            }
        }
        // CSV, Excel oder PDF-Kontoauszug aufs Fenster ziehen: öffnet den
        // Import mit dieser Datei. Belege zieht man auf die Buchung selbst.
        .dropDestination(for: URL.self) { urls, _ in
            importFileInbox?.offer(firstOf: urls) ?? false
        }
        // Dateien aus dem Eingangsfach (Fenster, Dock-Symbol, „Öffnen mit"),
        // auch eine, die schon vor dem Öffnen der Datenbank ankam.
        .onChange(of: importFileInbox?.pending, initial: true) { _, pending in
            guard pending != nil, let file = importFileInbox?.take() else { return }
            rootSheet = .importFile(file)
        }
    }

    /// WP24: Deep-Link-Routing: jedes Ergebnis zielt auf sein exaktes Ziel
    /// statt nur auf einen Sektionswechsel (§172).
    private func handleRoute(_ route: PaletteRoute) {
        switch route {
        case .section(let section):
            navigationState.select(section)
        case .reviewQueue:
            openReviewQueue()
        case .settings:
            openSettings()
        case .transaction(let id):
            navigationState.select(.transactions)
            pendingRoute = .transaction(id)
        case .account(let id):
            navigationState.select(.accounts)
            pendingRoute = .account(id)
        case .category(let id):
            navigationState.select(.analytics)
            pendingRoute = .category(id)
        case .tag(let id):
            navigationState.select(.transactions)
            pendingRoute = .tag(id)
        case .transactionsMonth, .transactionsScope:
            // MacUX-Audit: Cashflow-Klick → Monatstransaktionen.
            navigationState.select(.transactions)
            pendingRoute = route
        }
    }

    /// Nur aktiv, wenn es etwas abzurufen gibt und kein Sammelabruf läuft.
    private var bankSyncAction: SyncAllBanksAction? {
        let coordinator = dependencies.bankSyncCoordinator
        guard coordinator.syncableConnectionCount > 0, !dependencies.isRefreshingBanks else { return nil }
        return SyncAllBanksAction { [dependencies] in
            Task {
                await dependencies.cloudSyncCoordinator.syncWithBanks(
                    trigger: .manual,
                    dependencies: dependencies
                )
            }
        }
    }

    private func openReviewQueue() {
        navigationState.select(.transactions)
        pendingRoute = .reviewQueue
    }

    @ViewBuilder
    private var detailView: some View {
        // Die Bereiche liegen als Overlay über einer leeren Fläche: Sie
        // bekommen deren Größe zugewiesen, statt dass die Fenstergröße bei
        // jedem Wechsel über alle geöffneten Bereiche neu vermessen wird.
        // Seitenfarbe, damit auch ladende Bereiche nicht weiß aufblitzen.
        AppPalette.canvas
            .overlay(alignment: .topLeading) {
                ForEach(navigationState.mountedSections) { section in
                    MountedSection(section: section, isActive: navigationState.selection == section) {
                        sectionView(for: section)
                    }
                    .equatable()
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
            .coordinateSpace(LoadingLine.windowSpace)
            .environment(refreshString)
            .overlay(alignment: .top) {
                // Liegt in der Höhe der Titelleiste über dem Inhalt, der dort
                // beim Scrollen durchläuft.
                Color.clear
                    .frame(height: 0)
                    .background(AppPalette.canvas, ignoresSafeAreaEdges: .top)
                    .accessibilityHidden(true)
            }
            .overlay(alignment: .top) {
                WindowRefreshLine(string: refreshString, dependencies: dependencies)
            }
    }

    @ViewBuilder
    private func sectionView(for section: AppSection) -> some View {
        switch section {
        case .overview:
            // Dashboard und Transaktionsbereich teilen eine einzige geladene
            // Review-Zusammenfassung für Palette und Toolbar.
            DashboardView(
                dependencies: dependencies,
                model: dashboardModel,
                onShowAllTransactions: { navigationState.select(.transactions) },
                onShowBudgets: { navigationState.select(.budgets) },
                onShowRecurring: { navigationState.select(.recurring) },
                onShowAccounts: { navigationState.select(.accounts) }
            )
        case .transactions:
            TransactionsView(
                dependencies: dependencies,
                pendingRoute: $pendingRoute,
                reviewCount: dashboardModel.hasLoadedReviewSummary ? dashboardModel.reviewSummary.totalCount : nil
            )
        case .analytics:
            AnalyticsView(dependencies: dependencies, pendingRoute: $pendingRoute, onOpenRecurring: {
                navigationState.select(.recurring)
            }, onShowTransactionsInMonth: { scope in
                navigationState.select(.transactions)
                pendingRoute = .transactionsScope(scope)
            })
        case .budgets:
            BudgetsView(dependencies: dependencies)
        case .pockets:
            PocketsView(dependencies: dependencies)
        case .accounts:
            AccountsView(dependencies: dependencies, pendingRoute: $pendingRoute)
        case .categories:
            CategoriesView(dependencies: dependencies)
        case .recurring:
            FixkostenView(dependencies: dependencies)
        }
    }
}

/// Die eine Saite des Fensters unter der Titelleiste: folgt dem Ziehen im
/// sichtbaren Bereich und jedem Bankabruf. Eigene View, damit das Ziehen nicht
/// das ganze Fenster neu auswertet.
private struct WindowRefreshLine: View {
    let string: RefreshString
    let dependencies: AppDependencies

    var body: some View {
        RefreshStringLine(string: string)
            .task(id: dependencies.isRefreshingBanks) {
                await string.follow(isRunning: dependencies.isRefreshingBanks)
            }
    }
}

/// Ein geöffneter Bereich bleibt im Hintergrund erhalten (Auswahl,
/// Scrollposition, Filter). Beim Wechsel werden nur der verlassene und der
/// neue Bereich neu berechnet; alle anderen sind unverändert und werden
/// übersprungen. Änderungen an beobachteten Modellen wirken weiterhin.
private struct MountedSection<Content: View>: View, Equatable {
    let section: AppSection
    let isActive: Bool
    @ViewBuilder let content: () -> Content

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.section == rhs.section && lhs.isActive == rhs.isActive
    }

    /// Größe, in der ausgeblendete Bereiche stehen bleiben (siehe body).
    private static var parkedSize: CGSize { CGSize(width: 1_000, height: 800) }

    var body: some View {
        content()
            .environment(\.isWorkspaceActive, isActive)
            // Ausgeblendete Bereiche bekommen eine feste Größe: Sonst
            // vermisst SwiftUI bei jeder Größenänderung (z. B. jedem Frame
            // der Seitenleisten-Animation) alle geladenen Bereiche neu,
            // Diagramme und Tabellen, die niemand sieht.
            .frame(
                width: isActive ? nil : Self.parkedSize.width,
                height: isActive ? nil : Self.parkedSize.height,
                alignment: .topLeading
            )
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
            .opacity(isActive ? 1 : 0)
            .allowsHitTesting(isActive)
            .accessibilityHidden(!isActive)
    }
}
