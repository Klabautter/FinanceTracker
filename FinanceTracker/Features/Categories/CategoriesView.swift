import SwiftUI

struct CategoriesView: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasBudgetRepository & HasCategoryRepository & HasChangeTracker & HasMerchantRepository & HasRuleRepository & HasTagRepository & HasTransactionRepository & HasUndoService

    private let dependencies: Dependencies
    @State private var model: CategoriesModel
    @State private var rulePendingDeletion: CategoryRule?
    @State private var categoryPendingDeletion: Category?
    /// Eine item-basierte Sheet-Quelle statt mehrerer `isPresented`-Sheets
    /// (verhindert leere Ghost-Sheets unter macOS 26).
    @State private var activeSheet: CategoriesSheet?

    private enum CategoriesSheet: Identifiable {
        case categoryEditor(Category?)
        case ruleBuilder
        case reassign(Category)

        var id: String {
            switch self {
            case .categoryEditor(let category): "editor-\(category?.id.uuidString ?? "new")"
            case .ruleBuilder: "rule-builder"
            case .reassign(let category): "reassign-\(category.id.uuidString)"
            }
        }
    }

    /// Roadmap #52: Kategorien-Struktur und Automatisierung getrennt.
    private enum CategoriesTab: String, CaseIterable, Identifiable {
        case categories = "Kategorien"
        case automation = "Automatisierung"
        /// Tags sind ein Segment statt eines eigenen Sidebar-Bereichs
        /// (ein Verwaltungsscreen für Ordnungsbegriffe).
        case tags = "Tags"
        var id: Self { self }

        var title: String {
            switch self {
            case .categories: String(localized: "Kategorien")
            case .automation: String(localized: "Regeln")
            case .tags: String(localized: "Tags")
            }
        }
    }
    @State private var activeTab: CategoriesTab = .categories

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
        _model = State(initialValue: CategoriesModel(dependencies: dependencies))
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Bereich", selection: $activeTab) {
                ForEach(CategoriesTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 360, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, AppLayout.pageHorizontalPadding)
            #if !os(macOS)
            .padding(.top, AppLayout.pageVerticalPadding)
            #endif
            .padding(.bottom, AppSpacing.m)
            .accessibilityLabel("Bereich wählen")

            tabContent
        }
        .workspaceNavigationTitle(String(localized: "Kategorien"))
        .workspaceHeading(
            String(localized: "Kategorien")
        )
        .workspaceCanvas()
        .workspaceToolbar {
            ToolbarItem(placement: .primaryAction) {
                switch activeTab {
                case .categories:
                    Button {
                        activeSheet = .categoryEditor(nil)
                    } label: {
                        Label("Neue Kategorie", systemImage: "plus")
                    }
                    .accessibilityLabel("Neue Kategorie anlegen")
                    .help("Neue Kategorie anlegen")
                case .automation:
                    Button {
                        activeSheet = .ruleBuilder
                    } label: {
                        // iOS: „+“ wie überall zum Anlegen; der Zauberstab
                        // war dort als Aktion nicht zu erkennen.
                        #if os(iOS)
                        Label("Neue Regel", systemImage: "plus")
                        #else
                        Label("Neue Regel", systemImage: "wand.and.stars")
                        #endif
                    }
                    .accessibilityLabel("Neue Regel anlegen")
                    .help("Neue Regel anlegen")
                case .tags:
                    // Tags werden direkt im Segment angelegt.
                    EmptyView()
                }
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .categoryEditor(let category):
                CategoryEditorSheet(dependencies: dependencies, editing: category) {
                    Task { await model.load() }
                }
            case .ruleBuilder:
                RuleBuilderSheet(dependencies: dependencies) {
                    Task { await model.load() }
                }
            case .reassign(let source):
                reassignPickerSheet(source: source)
            }
        }
        .confirmationDialog(
            "Kategorie löschen?",
            isPresented: Binding(
                get: { categoryPendingDeletion != nil },
                set: { if !$0 { categoryPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Ohne Kategorie setzen", role: .destructive) {
                if let category = categoryPendingDeletion {
                    Task { await model.delete(category, reassignTo: nil) }
                }
                categoryPendingDeletion = nil
            }
            Button("Zu anderer Kategorie verschieben …") {
                let source = categoryPendingDeletion
                categoryPendingDeletion = nil
                if let source { activeSheet = .reassign(source) }
            }
            Button("Abbrechen", role: .cancel) {
                categoryPendingDeletion = nil
            }
        } message: {
            if let category = categoryPendingDeletion {
                Text(categoryDeleteMessage(for: category))
            }
        }
        .overlay {
            switch ScreenState(load: model.loadState, hasContent: !model.groups.isEmpty) {
            case .loading:
                LoadingStateView()
            case .empty:
                EmptyStateView(
                    title: String(localized: "Keine Kategorien"),
                    message: String(localized: "Lege über „Neue Kategorie“ die erste an."),
                    systemImage: "tag"
                )
                .accessibilityIdentifier("screen-ready-categories")
            case .failed, .content:
                EmptyView()
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            // Ohne Hinweis kein Abstand: Sonst sitzt der Seitenkopf tiefer als
            // in den übrigen Bereichen.
            if model.loadState.failureMessage != nil || model.actionError != nil {
            VStack(spacing: AppSpacing.s) {
                if let errorMessage = model.loadState.failureMessage {
                    HStack(spacing: AppSpacing.m) {
                        InlineNotice(message: errorMessage, title: String(localized: "Kategorien konnten nicht geladen werden"), tone: .critical)
                        Button("Erneut versuchen") { Task { await model.load() } }
                    }
                }
                // Eingabe-, Speicher- und Löschfehler: eigener Hinweis, nie
                // als „konnte nicht geladen werden“.
                if let actionError = model.actionError {
                    InlineNotice(message: actionError, tone: .critical, onDismiss: { model.dismissActionError() })
                }
            }
            .padding(.horizontal, AppLayout.pageHorizontalPadding)
            .padding(.bottom, AppSpacing.s)
            }
        }
        .alert(
            deletionBlockTitle,
            isPresented: Binding(
                get: { model.deletionBlock != nil },
                set: { if !$0 { model.dismissDeletionBlocked() } }
            ),
            presenting: model.deletionBlock
        ) { _ in
            Button("OK", role: .cancel) { model.dismissDeletionBlocked() }
        } message: { block in
            Text(block.message)
        }
        .workspaceNavigationTitle(String(localized: "Kategorien"))
        .reloadWhenVisible(revision: model.dataRevision) { await model.load() }
        #if os(macOS)
        // ⌘R lädt den Bereich neu, ⌘Z/⇧⌘Z nutzen den gemeinsamen Verlauf.
        .modifier(SectionFocusedActions(refresh: { await model.load() }, undoService: dependencies.undoService))
        #endif
        .deletionDialog(
            "Regel löschen?",
            message: "Zukünftige Transaktionen werden nicht mehr automatisch zugeordnet.",
            pending: $rulePendingDeletion
        ) { rule in
            Task { await model.deleteRule(rule) }
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        if activeTab == .tags {
            // Eigene ScrollView mit Lade-/Fehlerzustand, nicht verschachteln.
            TagsView(dependencies: dependencies, embedded: true)
        } else {
            // Herunterziehen je Reiter an der eigenen Liste: Von außen
            // folgt `PullString` nur der zuerst gezeigten.
            #if os(iOS)
            if activeTab == .categories {
                mobileCategoryList
                    .syncRefreshable { await model.load() }
                    .accessibilityIdentifier("screen-ready-categories")
            } else {
                mobileRulesList
                    .syncRefreshable { await model.load() }
                    .accessibilityIdentifier("screen-ready-categories")
            }
            #else
            ScrollView {
                VStack(alignment: .leading, spacing: AppSpacing.l) {
                    switch activeTab {
                    case .categories:
                        categoryStructureSection
                        ViewThatFits(in: .horizontal) {
                            categoryColumns(3).frame(minWidth: 3 * 300 + 2 * AppSpacing.l)
                            categoryColumns(2).frame(minWidth: 2 * 300 + AppSpacing.l)
                            categoryColumns(1)
                        }
                    case .automation:
                        rulesSection
                    case .tags:
                        EmptyView()
                    }
                }
                .padding(.horizontal, AppLayout.pageHorizontalPadding)
                .padding(.bottom, AppSpacing.xl)
                .frame(maxWidth: AppLayout.summaryMaximumWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .syncRefreshable { await model.load() }
            .accessibilityIdentifier("screen-ready-categories")
            #endif
        }
    }

    /// Masonry: Gruppen werden reihum auf die jeweils kürzeste Spalte
    /// verteilt (Gewicht = Kopf + Unterkategorien), damit keine Lücken
    /// durch zeilenweise Höhenangleichung entstehen.
    private func categoryColumns(_ count: Int) -> some View {
        var columns = Array(repeating: [CategoryGroup](), count: count)
        var heights = Array(repeating: 0, count: count)
        for group in model.groups {
            let target = heights.indices.min { heights[$0] < heights[$1] } ?? 0
            columns[target].append(group)
            heights[target] += 2 + group.children.count
        }
        return HStack(alignment: .top, spacing: AppSpacing.l) {
            ForEach(columns.indices, id: \.self) { index in
                VStack(spacing: AppSpacing.l) {
                    ForEach(columns[index]) { group in
                        CategoryGroupRows(
                            group: group,
                            onEdit: { activeSheet = .categoryEditor($0) },
                            onDelete: { requestDeletion(of: $0) }
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
    }

    /// Löschen anfragen: Die Rückfrage erscheint nur, wenn einer ihrer Wege
    /// auch funktioniert; sonst erklärt ein Hinweis, warum nicht.
    private func requestDeletion(of category: Category) {
        if model.requestDeletion(of: category) {
            categoryPendingDeletion = category
        }
    }

    private var deletionBlockTitle: LocalizedStringKey {
        switch model.deletionBlock?.reason {
        case .hasSubcategories: "Kategorie hat Unterkategorien"
        case .onlyCategoryOfBudgets, nil: "Kategorie wird noch verwendet"
        }
    }

    private func categoryDeleteMessage(for category: Category) -> String {
        let count = model.transactionCount(for: category)
        return count == 1
            ? String(localized: "1 Transaktion verwendet diese Kategorie. Sie wird „Ohne Kategorie“ zugeordnet.")
            : String(localized: "\(count) Transaktionen verwenden diese Kategorie. Sie werden „Ohne Kategorie“ zugeordnet.")
    }

    private func reassignPickerSheet(source: Category) -> some View {
        AdaptiveSheet(title: String(localized: "Verschieben nach …")) {
            Form {
                Group {
                    Section {
                        Text(categoryDeleteMessage(for: source))
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                    }
                    .untitledSection()
                    Section("Neue Kategorie") {
                        ForEach(allSelectableCategories(excluding: source.id)) { candidate in
                            Button {
                                let target = candidate
                                Task {
                                    await model.delete(source, reassignTo: target.id)
                                    activeSheet = nil
                                }
                            } label: {
                                HStack(spacing: AppSpacing.s) {
                                    #if os(iOS)
                                    CategoryDot(category: candidate)
                                    #else
                                    IconTile(systemName: candidate.systemIconName, color: candidate.colorToken.color, size: 24)
                                    #endif
                                    Text(candidate.name)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            #if os(iOS)
            .financeFormStyle()
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCancelButton { activeSheet = nil }
                }
            }
        }
        #if os(macOS)
        .frame(width: 380, height: 420)
        #endif
    }

    private func allSelectableCategories(excluding id: UUID) -> [Category] {
        model.groups
            .flatMap { [$0.parent] + $0.children.map(\.category) }
            .filter { $0.id != id }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var categoryStructureSection: some View {
        Label("Unterkategorien ordnen Transaktionen zu. Hauptkategorien fassen sie zusammen.", systemImage: "info.circle")
            .font(AppTypography.metadata)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var rulesSection: some View {
        PageSection(
            String(localized: "Automatische Zuordnung"),
            subtitle: String(localized: "Deine Regeln haben Vorrang vor den Standardregeln. Es greift die erste passende aktive Regel.")
        ) {
            if model.rules.isEmpty {
                Text("Noch keine Regeln. Lege über „Neue Regel“ in der Symbolleiste oder in den Transaktionsdetails eine an.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(model.rules) { rule in
                        ruleRow(rule)
                            .padding(.vertical, 8)
                        if rule.id != model.rules.last?.id { Divider() }
                    }
                }
            }

            Button {
                Task { await model.applyRulesToAllTransactions() }
            } label: {
                if model.isApplyingRules {
                    HStack(spacing: 8) {
                        LoadingIndicator()
                        Text("Wende Regeln an …")
                    }
                } else {
                    Label("Auf alle ohne Kategorie anwenden", systemImage: "wand.and.stars")
                }
            }
            .secondaryActionStyle()
            .disabled(model.isApplyingRules || model.rules.isEmpty)

            if let message = model.applyResultMessage {
                Text(message)
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
            }
        } accessory: {
            EmptyView()
        }
    }

    #if os(iOS)
    /// Hauptkategorien mit Buchungen zuerst; unbenutzte gedimmt am Ende.
    private var orderedGroups: [CategoryGroup] {
        model.groups.filter { $0.totalCount > 0 } + model.groups.filter { $0.totalCount == 0 }
    }

    /// iPhone: eine native Liste, ein Abschnitt je Hauptkategorie.
    /// Antippen bearbeitet, Wischen löscht; kein „…“ in jeder Zeile.
    private var mobileCategoryList: some View {
        Form {
            Section {
                categoryStructureSection
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: AppSpacing.xs, bottom: 0, trailing: AppSpacing.xs))
            }
            .untitledSection()
            ForEach(orderedGroups) { group in
                Section {
                    mobileCategoryRow(group.parent, count: group.totalCount, isParent: true)
                    ForEach(group.children) { child in
                        mobileCategoryRow(child.category, count: child.ownCount, isParent: false)
                    }
                }
                .untitledSection()
                .opacity(group.totalCount == 0 ? 0.6 : 1)
            }
        }
        .listSectionSpacing(.compact)
        .financeFormStyle()
        .contentMargins(.top, 0, for: .scrollContent)
    }

    private func mobileCategoryRow(_ category: Category, count: Int, isParent: Bool) -> some View {
        Button {
            activeSheet = .categoryEditor(category)
        } label: {
            HStack(spacing: AppSpacing.m) {
                // Wie überall auf dem iPhone: die Kategorie als Pastell-Punkt.
                // Ihr Symbol wählt man im Editor; es erscheint auf dem Mac.
                Circle()
                    .fill(category.colorToken.color)
                    .frame(width: isParent ? 12 : 10, height: isParent ? 12 : 10)
                Text(category.name)
                    .font(isParent ? AppTypography.rowTitle.weight(.semibold) : AppTypography.rowTitle)
                    .foregroundStyle(.primary)
                Spacer()
                Text(count, format: .number)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, isParent ? 0 : AppSpacing.l)
            .contentShape(Rectangle())
        }
        // Listenzeile, kein Link: Text in Primärfarbe statt Akzentblau.
        .tint(.primary)
        .listRowSeparator(.hidden)
        .swipeActions(edge: .trailing) {
            Button("Löschen", role: .destructive) { requestDeletion(of: category) }
        }
        .contextMenu {
            Button("Bearbeiten") { activeSheet = .categoryEditor(category) }
            Button("Löschen", role: .destructive) { requestDeletion(of: category) }
        }
        .accessibilityLabel(count == 1
            ? Text("\(category.name), 1 Transaktion")
            : Text("\(category.name), \(count) Transaktionen"))
        .accessibilityHint("Bearbeiten")
    }

    /// iPhone: eigene Regeln zuerst, die Standardregeln eingeklappt.
    private var mobileRulesList: some View {
        let userRules = model.rules.filter { $0.origin == .user }
        let systemRules = model.rules.filter { $0.origin != .user }
        return List {
            Section {
                if userRules.isEmpty {
                    Text("Noch keine eigenen Regeln. Tippe auf „+“ oder lege in den Transaktionsdetails eine an.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(userRules) { rule in
                        ruleRow(rule)
                    }
                }
            } header: {
                Text("Deine Regeln")
            } footer: {
                Text("Deine Regeln haben Vorrang vor den Standardregeln. Es greift die erste passende aktive Regel.")
            }

            if !systemRules.isEmpty {
                Section {
                    DisclosureGroup {
                        ForEach(systemRules) { rule in
                            ruleRow(rule)
                        }
                    } label: {
                        LabeledContent("Standardregeln", value: systemRules.count.formatted())
                    }
                }
                .untitledSection()
            }

            Section {
                Button {
                    Task { await model.applyRulesToAllTransactions() }
                } label: {
                    if model.isApplyingRules {
                        HStack(spacing: 8) {
                            LoadingIndicator()
                            Text("Wende Regeln an …")
                        }
                    } else {
                        Label("Auf alle ohne Kategorie anwenden", systemImage: "wand.and.stars")
                    }
                }
                .disabled(model.isApplyingRules || model.rules.isEmpty)
            } footer: {
                if let message = model.applyResultMessage {
                    Text(message)
                }
            }
            .untitledSection()
        }
        .scrollContentBackground(.hidden)
    }
    #endif

    private func ruleRow(_ rule: CategoryRule) -> some View {
        HStack {
            Toggle(isOn: Binding(
                get: { rule.enabled },
                set: { _ in Task { await model.toggleRule(rule) } }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.conditionText(for: rule))
                        .font(.callout)
                        .lineLimit(1)
                    Text(model.ruleDetailText(for: rule))
                        .font(AppTypography.metadata)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .accessibilityLabel(rule.enabled
                ? Text("Regel \(model.conditionText(for: rule)), \(model.ruleDetailText(for: rule)), aktuell aktiv")
                : Text("Regel \(model.conditionText(for: rule)), \(model.ruleDetailText(for: rule)), aktuell aus"))

            Spacer()

            // Standardregeln gehören zum Systemkatalog und kämen beim nächsten
            // Katalog-Abgleich zurück; sie lassen sich nur deaktivieren.
            if rule.origin == .user {
                Button(role: .destructive) {
                    rulePendingDeletion = rule
                } label: {
                    Image(systemName: "trash")
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Regel löschen")
                .help("Regel löschen")
            }
        }
    }
}

private struct CategoryGroupRows: View {
    let group: CategoryGroup
    var onEdit: (Category) -> Void = { _ in }
    var onDelete: (Category) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: AppSpacing.m) {
                IconTile(systemName: group.parent.systemIconName, color: group.parent.colorToken.color, size: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(group.parent.name)
                        .font(.body.weight(.semibold))
                    (group.totalCount == 1 ? Text("1 Transaktion") : Text("\(group.totalCount) Transaktionen"))
                        .font(AppTypography.metadata)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                categoryMenu(group.parent)
            }
            .padding(.bottom, group.children.isEmpty ? 0 : AppSpacing.s)
            .contentShape(Rectangle())
            .contextMenu { menuItems(group.parent) }

            ForEach(group.children) { child in
                Divider().padding(.leading, 46)
                HStack(spacing: AppSpacing.m) {
                    IconTile(systemName: child.category.systemIconName, color: child.category.colorToken.color, size: 24)
                        .padding(.leading, 5)
                    Text(child.category.name)
                        .font(.callout)
                    Spacer()
                    Text(String(child.ownCount))
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    categoryMenu(child.category)
                }
                .padding(.vertical, 7)
                .contentShape(Rectangle())
                .contextMenu { menuItems(child.category) }
            }
        }
        .financeCard(padding: AppSpacing.l)
    }

    @ViewBuilder
    private func menuItems(_ category: Category) -> some View {
        Button("Bearbeiten") { onEdit(category) }
        Divider()
        Button("Löschen", role: .destructive) { onDelete(category) }
    }

    private func categoryMenu(_ category: Category) -> some View {
        Menu {
            menuItems(category)
        } label: {
            Image(systemName: "ellipsis")
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        #if os(macOS)
        .menuIndicator(.hidden)
        #endif
        .fixedSize()
        .help("Kategorie bearbeiten oder löschen")
        .accessibilityLabel("Aktionen für Kategorie \(category.name)")
    }
}
