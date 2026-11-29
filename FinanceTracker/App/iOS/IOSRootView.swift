import SwiftUI

struct IOSRootView: View {
    let dependencies: AppDependencies
    /// Was man auf dem iPhone täglich braucht, liegt in der Tab-Leiste;
    /// Planung und Ordnung bleiben unter „Mehr“.
    private static let primaryTabSections: Set<AppSection> = [.overview, .transactions, .analytics, .accounts]

    @AppStorage(AppearancePreference.defaultsKey) private var appearance = AppearancePreference.system.rawValue
    /// Optional: Vorschauen und Tests bauen den Root ohne Eingangsfach.
    @Environment(ImportFileInbox.self) private var importFileInbox: ImportFileInbox?
    @State private var pendingImportFile: ImportFileInbox.PendingFile?
    @State private var selectedTab: RootTab = .overview

    private enum RootTab: Hashable {
        case overview, transactions, analytics, accounts, more
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("Übersicht", systemImage: "square.grid.2x2", value: RootTab.overview) {
                NavigationStack {
                    tabRoot(DashboardView(
                        dependencies: dependencies,
                        onShowAllTransactions: { selectedTab = .transactions },
                        onShowAccounts: { selectedTab = .accounts }
                    ))
                }
            }

            Tab("Transaktionen", systemImage: "list.bullet.rectangle", value: RootTab.transactions) {
                NavigationStack {
                    tabRoot(TransactionsView(dependencies: dependencies, pendingRoute: .constant(nil)))
                }
            }

            Tab("Analyse", systemImage: "chart.pie", value: RootTab.analytics) {
                NavigationStack {
                    tabRoot(AnalyticsView(dependencies: dependencies, pendingRoute: .constant(nil)))
                }
            }

            Tab("Konten", systemImage: "building.columns", value: RootTab.accounts) {
                NavigationStack {
                    tabRoot(AccountsView(dependencies: dependencies, pendingRoute: .constant(nil)))
                }
            }

            Tab("Mehr", systemImage: "ellipsis.circle", value: RootTab.more) {
                moreTab
            }
        }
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

    private var moreTab: some View {
        NavigationStack {
            List {
                ForEach(AppSection.sidebarGroups.filter { group in
                    group.sections.contains { !Self.primaryTabSections.contains($0) }
                }, id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.sections.filter { !Self.primaryTabSections.contains($0) }) { section in
                            NavigationLink {
                                destination(for: section)
                                    .background(AppPalette.canvas.ignoresSafeArea())
                            } label: {
                                moreRow(section.title, systemImage: Self.moreSymbol(for: section), color: Self.moreColor(for: section))
                            }
                        }
                    }
                }
                Section {
                    NavigationLink {
                        SettingsView(dependencies: dependencies)
                    } label: {
                        moreRow(String(localized: "Einstellungen"), systemImage: "gearshape.fill", color: .gray)
                    }
                }
            }
            .contentMargins(.top, 8, for: .scrollContent)
            .listSectionSpacing(12)
            .scrollContentBackground(.hidden)
            .background(AppPalette.canvas.ignoresSafeArea())
            .navigationTitle("Mehr")
            .toolbarTitleDisplayMode(.inlineLarge)
        }
    }

    /// Wurzel eines Tabs: Arbeitsfläche auch hinter Lade-, Leer- und
    /// Fehlerzuständen und der linksbündige große Titel der Hauptbereiche.
    private func tabRoot<Content: View>(_ content: Content) -> some View {
        content
            .background(AppPalette.canvas.ignoresSafeArea())
            .environment(\.prefersProminentNavigationTitle, true)
    }

    /// Zeile im „Mehr“-Tab: farbige Symbolkachel wie in den iOS-Einstellungen.
    private func moreRow(_ title: String, systemImage: String, color: Color) -> some View {
        Label {
            Text(title)
        } icon: {
            IconTile(systemName: systemImage, color: color, size: 30, filled: true, shape: .roundedSquare)
        }
    }

    private static func moreSymbol(for section: AppSection) -> String {
        switch section {
        case .accounts: "building.columns.fill"
        case .budgets: "chart.bar.fill"
        case .recurring: "calendar"
        case .pockets: "square.stack.3d.up.fill"
        case .categories: "tag.fill"
        default: section.systemImage
        }
    }

    private static func moreColor(for section: AppSection) -> Color {
        switch section {
        case .accounts: .blue
        case .budgets: .green
        case .recurring: .orange
        case .pockets: .purple
        case .categories: .pink
        default: .gray
        }
    }

    @ViewBuilder
    private func destination(for section: AppSection) -> some View {
        switch section {
        case .overview:
            DashboardView(dependencies: dependencies)
        case .transactions:
            TransactionsView(dependencies: dependencies, pendingRoute: .constant(nil))
        case .analytics:
            AnalyticsView(dependencies: dependencies, pendingRoute: .constant(nil))
        case .budgets:
            BudgetsView(dependencies: dependencies)
        case .pockets:
            PocketsView(dependencies: dependencies)
        case .accounts:
            AccountsView(dependencies: dependencies, pendingRoute: .constant(nil))
        case .categories:
            CategoriesView(dependencies: dependencies)
        case .recurring:
            FixkostenView(dependencies: dependencies)
        }
    }
}
