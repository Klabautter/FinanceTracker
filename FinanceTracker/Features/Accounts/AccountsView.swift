import SwiftUI

struct AccountsView: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBankInstitutionCache & HasBankProviderFactory & HasBankSyncCoordinator & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasConnectionRepository & HasEnableBankingCredentialStore & HasFxRateProvider & HasImportBatchRepository & HasImportProviders & HasMerchantRepository & HasPreferences & HasRuleRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionRepository & HasUserDefaults & HasUndoService

    private let dependencies: Dependencies
    @State private var model: AccountsModel
    @State private var activeSheet: AccountSheet?
    /// iOS: geöffnetes Konto-Detail im Navigationsstapel.
    @State private var pushedAccount: Account?
    @State private var syncingConnectionID: UUID?
    @State private var syncMessage: String?
    @State private var connectionPendingDisconnect: Connection?
    @State private var accountPendingDeletion: AccountSummary?
    @State private var showsHiddenAccounts = false
    #if os(iOS)
    @State private var showsDisconnectedAccounts = false
    #endif
    @Environment(PrivacyPresentationState.self) private var privacyState
    /// WP24: Ausstehende Palette-Route (Konto-Detail).
    var pendingRoute: Binding<PaletteRoute?>

    private enum AccountSheet: Identifiable {
        case addDataSource
        case account(Account)
        /// Konto manuell anlegen (nil) oder bearbeiten.
        case editor(Account?)
        /// Bestehende Bankverbindung neu freigeben: verlängern oder ältere
        /// Umsätze nachladen.
        case renewal(Connection, BankConnectModel.RenewalPurpose)
        /// Kontostand für ein Konto ohne Stand direkt aus der Liste festlegen.
        case setBalance(Account)
        #if os(iOS)
        /// Anteile, Aktualität und Hinweise zum Gesamtstand.
        case liquidityDetails(LiquidityOverview)
        #endif

        var id: String {
            switch self {
            case .addDataSource: "add-data-source"
            case .account(let account): "account-\(account.id.uuidString)"
            case .editor(let account): "editor-\(account?.id.uuidString ?? "new")"
            case .renewal(let connection, let purpose): "renewal-\(purpose)-\(connection.id.uuidString)"
            case .setBalance(let account): "set-balance-\(account.id.uuidString)"
            #if os(iOS)
            case .liquidityDetails: "liquidity-details"
            #endif
            }
        }
    }

    init(dependencies: Dependencies, pendingRoute: Binding<PaletteRoute?>) {
        self.dependencies = dependencies
        _model = State(initialValue: AccountsModel(dependencies: dependencies))
        self.pendingRoute = pendingRoute
    }

    private var addManualAccountButton: some View {
        Button {
            activeSheet = .editor(nil)
        } label: {
            Label("Konto anlegen", systemImage: "wallet.pass")
        }
        .accessibilityLabel("Konto manuell anlegen, zum Beispiel Bargeld")
        .accessibilityIdentifier("account-add-manual-button")
    }

    private var addDataSourceButton: some View {
        Button {
            activeSheet = .addDataSource
        } label: {
            Label("Daten hinzufügen", systemImage: "plus")
        }
        .accessibilityIdentifier("account-add-source-button")
    }

    /// Konto-Detail: auf dem iPhone eine Folgeseite wie alle Details, auf
    /// dem Mac ein Sheet.
    private func openDetail(_ account: Account) {
        #if os(iOS)
        pushedAccount = account
        #else
        activeSheet = .account(account)
        #endif
    }

    private func accountDetail(_ account: Account, isPushed: Bool) -> some View {
        AccountDetailSheet(
            account: account,
            connectionName: model.connections.first(where: { $0.id == account.connectionID })?.displayName,
            lastSync: model.connections.first(where: { $0.id == account.connectionID })?.lastSuccessfulSyncAt,
            dependencies: dependencies,
            onDelete: deleteAction(for: account),
            isPushed: isPushed
        )
    }

    /// Löschen wird nur für manuell angelegte Konten angeboten.
    private func deleteAction(for account: Account) -> (@MainActor () async -> Void)? {
        guard model.canDeleteManually(account) else { return nil }
        return { @MainActor [model] in await model.deleteManualAccount(account) }
    }

    var body: some View {
        kontenContent
        .loadingLine(while: syncingConnectionID != nil)
        .workspaceToolbar {
            // Ein Plus für alles: Das Datenquellen-Blatt enthält auch
            // „Konto manuell anlegen".
            ToolbarItem(placement: .primaryAction) {
                addDataSourceButton
                    .help("Bank verbinden oder Datei importieren")
            }
        }
        .workspaceNavigationTitle(String(localized: "Konten"))
        .workspaceHeading(String(localized: "Konten"))
        .workspaceCanvas()
        .reloadWhenVisible(revision: model.dataRevision) {
            await model.load()
            await consumePendingRoute()
        }
        #if os(macOS)
        // ⌘R lädt den Bereich neu, ⌘Z/⇧⌘Z nutzen den gemeinsamen Verlauf.
        .modifier(SectionFocusedActions(refresh: { await model.load() }, undoService: dependencies.undoService))
        #endif
        .onChange(of: pendingRoute.wrappedValue) { _, route in
            // WP24/MacUX-Perf: Deep-Link bei bereits sichtbarem Screen.
            guard route != nil else { return }
            Task { await consumePendingRoute() }
        }
    }

    private var kontenContent: some View {
        Group {
            // AGENTS #37: Eine Regel für Spinner, Fehlerseite, leer und
            // Inhalt. Getrennte Konten zählen als Inhalt: Ein fehlgeschlagenes
            // Nachladen darf sie nicht hinter Spinner oder Fehlerseite verstecken.
            switch ScreenState(load: model.loadState, hasContent: hasAccountsContent) {
            case .loading:
                LoadingStateView()
            case .failed(let errorMessage):
                ErrorStateView(message: errorMessage) {
                    Task { await model.load() }
                }
            case .empty:
                emptyState
                    .accessibilityIdentifier("screen-ready-accounts")
            case .content:
                accountsContent
                    .accessibilityIdentifier("screen-ready-accounts")
            }
        }
        // Sheet auf äußerster Ebene: funktioniert für Empty UND populated
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .addDataSource:
                AddDataSourceView(
                    dependencies: dependencies,
                    onDismiss: { activeSheet = nil },
                    onManualAccount: { activeSheet = .editor(nil) }
                )
                    #if os(macOS)
                    .frame(width: 520, height: 620)
                    #endif
            case .renewal(let connection, let purpose):
                #if os(macOS)
                BankConnectView(dependencies: dependencies, renewal: (connection, purpose)) {
                    activeSheet = nil
                    Task { await model.load() }
                }
                .frame(width: 520, height: 620)
                #else
                // iOS: Titel und Schließen-Knopf kommen aus der Leiste.
                NavigationStack {
                    BankConnectView(dependencies: dependencies, renewal: (connection, purpose)) {
                        activeSheet = nil
                        Task { await model.load() }
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            SheetCancelButton { activeSheet = nil }
                        }
                    }
                }
                #endif
            case .editor(let account):
                AccountEditorSheet(
                    dependencies: dependencies,
                    editing: account,
                    transactionCount: account.flatMap { edited in model.accounts.first { $0.id == edited.id }?.transactionCount } ?? 0,
                    onSaved: { Task { await model.load() } }
                )
            case .setBalance(let account):
                AccountBalanceSheet(account: account) { balance, date in
                    await model.setBalance(balance, for: account, on: date)
                }
            case .account(let account):
                accountDetail(account, isPushed: false)
            #if os(iOS)
            case .liquidityDetails(let overview):
                MobileLiquiditySheet(overview: overview, colors: model.accountColors)
            #endif
            }
        }
        #if os(iOS)
        .navigationDestination(item: $pushedAccount) { account in
            accountDetail(account, isPushed: true)
        }
        #endif
        .deletionDialog(
            "Verbindung trennen?",
            pending: $connectionPendingDisconnect,
            destructiveTitle: { _ in "Verbindung trennen" },
            message: { connection in
                Text("Die Verbindung zu \(connection.displayName) wird entfernt. Zugehörige Konten wandern in „Getrennte Konten“; bereits importierte Transaktionen bleiben erhalten, bis du das Konto dort löschst.")
            },
            onDelete: { connection in
                Task { await model.disconnect(connection: connection) }
            }
        )
        .deletionDialog(
            "Konto und Transaktionen löschen?",
            pending: $accountPendingDeletion,
            destructiveTitle: { _ in "Konto löschen" },
            message: { summary in
                Text("„\(summary.account.name.trimmingCharacters(in: .whitespaces))“ (\(summary.account.presentationIdentifier)) wird mit \(summary.transactionCount) Transaktionen endgültig entfernt. Das lässt sich nicht rückgängig machen.")
            },
            onDelete: { summary in
                Task { await model.deleteDisconnectedAccount(summary.account) }
            }
        )
    }

    /// WP24: Deep-Link-Konsum: Konto-Detail exakt öffnen.
    private func consumePendingRoute() async {
        guard case .account(let accountID) = pendingRoute.wrappedValue else { return }
        pendingRoute.wrappedValue = nil
        if let account = try? await dependencies.accountRepository.account(id: accountID) {
            openDetail(account)
        }
    }

    private var emptyState: some View {
        EmptyStateView(
            title: String(localized: "Noch keine Konten"),
            message: String(localized: "Verbinde deine Bank über Enable Banking oder importiere einen CSV-/Excel-Export."),
            systemImage: "building.columns.fill"
        ) {
            addDataSourceButton
                .primaryActionStyle()
            addManualAccountButton
                .secondaryActionStyle()
        }
    }

    /// Verbundene, verbindungslose und getrennte Konten sind gleichermaßen Inhalt.
    private var hasAccountsContent: Bool {
        !model.accounts.isEmpty || !model.connections.isEmpty || !model.disconnectedAccounts.isEmpty
    }

    private var accountsContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppLayout.sectionSpacing) {
                if let errorMessage = model.loadState.failureMessage {
                    // Nachladen fehlgeschlagen, vorhandene Konten bleiben
                    // sichtbar: Hinweis mit Wiederholen statt Fehlerseite.
                    HStack(spacing: AppSpacing.m) {
                        InlineNotice(message: errorMessage, tone: .warning)
                        Button("Erneut laden") { Task { await model.load() } }
                            .accessibilityIdentifier("accounts-reload")
                    }
                }
                if let actionError = model.actionError {
                    InlineNotice(message: actionError, tone: .warning, onDismiss: { model.dismissActionError() })
                }
                #if os(iOS)
                mobileOverview
                mobileHiddenSection
                connectionsSection
                #else
                accountsSection
                hiddenAccountsSection
                connectionsSection
                #endif
                disconnectedSection
            }
            .padding(.horizontal, AppLayout.pageHorizontalPadding)
            #if !os(macOS)
            .padding(.top, AppLayout.pageVerticalPadding)
            #endif
            .padding(.bottom, AppSpacing.l)
            .frame(maxWidth: AppLayout.summaryMaximumWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .syncRefreshable(includingBanks: true) { await model.load() }
        .workspaceCanvas()
    }

    @ViewBuilder
    private var connectionsSection: some View {
        if !model.connections.isEmpty {
            PageSection(String(localized: "Bankverbindungen")) {
                VStack(spacing: 0) {
                    ForEach(model.connections) { connection in
                        connectionRow(connection)
                        if connection.id != model.connections.last?.id { Divider() }
                    }
                }
                if let msg = syncMessage {
                    Text(msg).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var disconnectedSection: some View {
        if !model.disconnectedAccounts.isEmpty {
            let note = String(localized: "Ohne Verbindung: Ihre Transaktionen zählen weiter in Übersicht, Analyse und Budgets mit")
            #if os(iOS)
            DisclosureGroup(isExpanded: $showsDisconnectedAccounts) {
                VStack(alignment: .leading, spacing: AppSpacing.s) {
                    Text(note).font(AppTypography.sectionSubtitle).foregroundStyle(.secondary)
                    ForEach(model.disconnectedAccounts) { disconnectedRow(for: $0) }
                }
                .padding(.top, AppSpacing.s)
            } label: {
                Text("Getrennte Konten (\(model.disconnectedAccounts.count))")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.secondary)
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("accounts-disconnected-group")
            #else
            PageSection(String(localized: "Getrennte Konten"), subtitle: note) {
                VStack(spacing: 0) {
                    ForEach(model.disconnectedAccounts) { summary in
                        disconnectedRow(for: summary)
                        if summary.id != model.disconnectedAccounts.last?.id { accountDivider }
                    }
                }
            }
            #endif
        }
    }

    // MARK: - iPhone: Gesamtstand und kompakte Liste

    #if os(iOS)
    private var mobileOverview: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let liquidity = model.liquidity {
                mobileHero(liquidity)
            }
            // Erst alle Konten mit Stand, dann die ohne; die Reihenfolge
            // innerhalb der Gruppen gibt das Model vor.
            let rows = model.listRows
            let known = rows.prefix { $0.summary.balance != nil }
            let unknown = rows.dropFirst(known.count)
            ForEach(known) { mobileRow($0) }
            if !known.isEmpty, !unknown.isEmpty {
                Divider().padding(.vertical, AppSpacing.xs)
            }
            ForEach(unknown) { mobileRow($0) }
        }
    }

    private func mobileHero(_ liquidity: LiquidityOverview) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                activeSheet = .liquidityDetails(liquidity)
            } label: {
                HStack(spacing: 6) {
                    Text("Gesamtstand")
                    Image(systemName: "info.circle").imageScale(.small)
                }
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Volle Tippfläche, ohne die Zeile optisch höher zu machen.
            .padding(.vertical, -9)
            .accessibilityLabel("Details zum Gesamtstand")
            .accessibilityIdentifier("accounts-liquidity-info")

            HeroAmountText(
                value: liquidity.total.amount,
                currency: liquidity.total.currency,
                tint: liquidity.total.amount < 0 && !privacyState.hidesAmounts ? AppPalette.critical : .primary,
                showsFraction: true,
                displaySize: 50,
                currencySize: 27
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(localized: "Gesamtstand \(PrivacyAwareMoney.accessibilityLabel(liquidity.total, privacy: privacyState, signed: true))"))
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("accounts-liquidity-total")

            let omitted = model.omittedNames
            if !omitted.isEmpty {
                Text("Ohne \(omitted.joined(separator: ", "))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("accounts-liquidity-omitted")
            }

            Button {
                activeSheet = .liquidityDetails(liquidity)
            } label: {
                Group {
                    if privacyState.hidesAmounts {
                        // Auch das Verhältnis der Konten bleibt verborgen.
                        Capsule().fill(AppFill.track).frame(height: 8)
                    } else {
                        LiquidityShareBar(overview: liquidity, colors: model.accountColors, height: 8)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Gleiche Aktion wie das Info-Symbol, für VoiceOver nur einmal.
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var mobileHiddenSection: some View {
        let hidden = model.hiddenListRows
        if !hidden.isEmpty {
            DisclosureGroup(isExpanded: $showsHiddenAccounts) {
                VStack(spacing: 0) {
                    ForEach(hidden) { mobileRow($0) }
                }
                .padding(.top, AppSpacing.s)
            } label: {
                hiddenAccountsLabel(count: hidden.count)
            }
            .accessibilityIdentifier("accounts-hidden-group")
        }
    }

    @ViewBuilder
    private func mobileRow(_ row: AccountListRow) -> some View {
        if row.summary.balance != nil {
            mobileDetailButton(row) { MobileAccountRowContent(row: row) }
        } else {
            // „Stand festlegen“ ist ein eigener Knopf neben der Zeile; passt
            // er nicht daneben, rückt er unter den Namen.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    mobileDetailButton(row) { MobileUnknownBalanceContent(row: row) }
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: AppSpacing.m)
                    setBalanceButton(for: row.summary)
                        .fixedSize()
                }
                VStack(alignment: .leading, spacing: 0) {
                    mobileDetailButton(row) { MobileUnknownBalanceContent(row: row) }
                    setBalanceButton(for: row.summary)
                        .padding(.leading, MobileAccountDot.indent)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func mobileDetailButton(_ row: AccountListRow, @ViewBuilder label: () -> some View) -> some View {
        Button {
            openDetail(row.summary.account)
        } label: {
            label()
                .padding(.vertical, 6)
                .frame(minHeight: 55)
                .contentShape(Rectangle())
        }
        .buttonStyle(RowHighlightButtonStyle())
        .accessibilityIdentifier("account-detail-" + row.summary.account.id.uuidString)
        .accessibilityLabel(rowAccessibilityLabel(row.summary))
        .accessibilityValue(rowAccessibilityValue(row))
    }

    #else

    // MARK: - Mac: Gesamtstand und Kontenliste

    /// Jedes Konto steht einmal: Gesamtstand und Balken oben, die Zeilen
    /// darunter sind zugleich die Legende.
    @ViewBuilder
    private var accountsSection: some View {
        if let liquidity = model.liquidity {
            PageSection(String(localized: "Gesamtstand")) {
                VStack(alignment: .leading, spacing: AppSpacing.m) {
                    liquidityHero(liquidity)
                    if !model.listRows.isEmpty { accountRows(model.listRows) }
                }
            }
        } else if !model.listRows.isEmpty {
            PageSection(String(localized: "Deine Konten")) {
                accountRows(model.listRows)
            }
        }
    }

    private func accountRows(_ rows: [AccountListRow]) -> some View {
        VStack(spacing: 0) {
            ForEach(rows) { item in
                row(for: item)
                if item.id != rows.last?.id {
                    Divider()
                        .padding(.leading, 6 + ColorDot.size + AppSpacing.m)
                        .padding(.trailing, 6)
                }
            }
        }
        // Punkte und Pfeile bündig mit dem Balken; die Hervorhebung der
        // Zeile darf in den Kartenrand reichen.
        .padding(.horizontal, -6)
    }

    @ViewBuilder
    private var hiddenAccountsSection: some View {
        if !model.hiddenListRows.isEmpty {
            DisclosureGroup(isExpanded: $showsHiddenAccounts) {
                accountRows(model.hiddenListRows)
                    .padding(.top, AppSpacing.s)
            } label: {
                hiddenAccountsLabel(count: model.hiddenListRows.count)
            }
            .accessibilityIdentifier("accounts-hidden-group")
        }
    }

    private var accountDivider: some View {
        Divider().padding(.leading, 28)
    }

    private func liquidityHero(_ liquidity: LiquidityOverview) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.m) {
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                Text(PrivacyAwareMoney.string(liquidity.total, privacy: privacyState))
                    .font(AppTypography.heroMetric)
                    .monospacedDigit()
                    .foregroundStyle(liquidity.total.amount < 0 && !privacyState.hidesAmounts ? AppPalette.critical : Color.primary)
                    .contentTransition(.numericText())
                    .animation(.snappy, value: liquidity.total)
                    .help("Liquide Mittel aller Konten, ohne Depotbestände")
                    .accessibilityLabel(String(localized: "Gesamtstand \(PrivacyAwareMoney.accessibilityLabel(liquidity.total, privacy: privacyState, signed: true))"))
                    .accessibilityIdentifier("accounts-liquidity-total")
                let note = liquidityNote(liquidity)
                if !note.isEmpty {
                    Text(note)
                        .font(AppTypography.metadata)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("accounts-liquidity-omitted")
                }
            }
            if privacyState.hidesAmounts {
                // Auch das Verhältnis der Konten bleibt verborgen.
                Capsule().fill(AppFill.track).frame(height: 8)
                    .accessibilityHidden(true)
            } else {
                LiquidityShareBar(overview: liquidity, colors: model.accountColors)
                    .help(LiquidityPresentation.shareText(liquidity))
            }
        }
    }

    /// Was in der Summe fehlt und dass umgerechnet wurde; der Grund steht
    /// an der jeweiligen Zeile.
    private func liquidityNote(_ liquidity: LiquidityOverview) -> String {
        var parts: [String] = []
        let omitted = model.omittedNames
        if !omitted.isEmpty {
            parts.append(String(localized: "Ohne \(omitted.joined(separator: ", "))"))
        }
        if liquidity.usesConversion {
            parts.append(String(localized: "Fremdwährungen zum Referenzkurs umgerechnet"))
        }
        return parts.joined(separator: " · ")
    }
    #endif

    private func rowAccessibilityLabel(_ summary: AccountSummary) -> String {
        guard let balance = summary.balance else {
            return String(localized: "Konto \(summary.account.name), \(summary.account.presentationIdentifier), kein Kontostand, \(summary.transactionCount) Transaktionen, Detail öffnen")
        }
        return String(localized: "Konto \(summary.account.name), \(summary.account.presentationIdentifier), aktueller Stand: \(PrivacyAwareMoney.accessibilityLabel(balance, privacy: privacyState, signed: true)), \(summary.transactionCount) Transaktionen, Detail öffnen")
    }

    /// Alles, was die Zeile neben Name und Betrag zeigt.
    private func rowAccessibilityValue(_ row: AccountListRow) -> String {
        var parts: [String] = []
        if row.summary.balance != nil {
            if let converted = row.converted, !privacyState.hidesAmounts {
                parts.append(String(localized: "umgerechnet \(PrivacyAwareMoney.accessibilityLabel(converted, privacy: privacyState))"))
            }
            #if os(macOS)
            // Wie in der Zeile; nennt auch den Ursprung einer Umrechnung.
            if let source = LiquidityPresentation.asOfText(row.summary, privacy: privacyState) { parts.append(source) }
            #else
            if let source = row.sourceText { parts.append(source) }
            if let original = row.originalBalanceText(privacy: privacyState) { parts.append(original) }
            #endif
            parts += row.currencyWarnings
        }
        if row.isExcluded { parts.append(String(localized: "Nicht im Gesamtstand")) }
        return parts.joined(separator: ", ")
    }

    private func hiddenAccountsLabel(count: Int) -> some View {
        Text("Ausgeblendete Konten (\(count))")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Color.secondary)
    }

    private func connectionRow(_ connection: Connection) -> some View {
        // Auch der automatische Abruf und „Alle aktualisieren“ zeigen sich hier.
        let isSyncing = syncingConnectionID == connection.id
            || dependencies.bankSyncCoordinator.isSyncing(connection)
        let warning = model.consentWarning(for: connection)
        let needsReconnect = model.connectionNeedsReconnect(connection)

        return VStack(alignment: .leading, spacing: AppSpacing.s) {
            HStack(spacing: AppSpacing.m) {
                VStack(alignment: .leading, spacing: AppSpacing.xs) {
                    HStack(spacing: AppSpacing.s) {
                        IconTile(systemName: "building.columns.fill", color: AppPalette.information, size: 28)
                        Text(connection.displayName)
                            .fontWeight(.medium)
                    }
                    if isSyncing {
                        Text("Verbindung wird aktualisiert")
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                    } else if model.connectionHasNoAccounts(connection) {
                        Text("Die Bank ist bei Enable Banking nicht verknüpft. Im Control Panel „Konten verknüpfen“ wählen, dann neu verbinden.")
                            .font(AppTypography.metadata)
                            .foregroundStyle(AppPalette.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let last = connection.lastSuccessfulSyncAt {
                        Text("Zuletzt aktualisiert: \(AppDateFormatter.relativeAge(last))")
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Noch nie synchronisiert")
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: AppSpacing.s)
                StatusBadge(
                    title: model.connectionStatusLabel(for: connection),
                    tone: needsReconnect || model.connectionDataIsStale(connection) ? .warning : .positive
                )
                if needsReconnect {
                    Button("Neu verbinden", systemImage: "link.badge.plus") {
                        activeSheet = connection.provider == .enablebanking
                            ? .renewal(connection, .reauthorize)
                            : .addDataSource
                    }
                    .controlSize(.small)
                }
                // Die Knöpfe bleiben stehen; dass etwas läuft, steht links.
                Group {
                    Button {
                        syncingConnectionID = connection.id
                        Task {
                            syncMessage = await model.sync(connection: connection)
                            syncingConnectionID = nil
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Verbindung aktualisieren")
                    .help("Transaktionen dieser Verbindung jetzt abrufen")
                    Menu {
                        if connection.provider == .enablebanking {
                            Button("Neu autorisieren …") {
                                activeSheet = .renewal(connection, .reauthorize)
                            }
                            Button("Ältere Transaktionen anfragen …") {
                                activeSheet = .renewal(connection, .olderTransactions)
                            }
                        }
                        Button("Verbindung trennen", role: .destructive) {
                            connectionPendingDisconnect = connection
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .accessibilityLabel("Verbindungsoptionen")
                    .help("Weitere Optionen")
                }
                .disabled(isSyncing)
            }
            if let warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(AppTypography.metadata)
                    .foregroundStyle(AppPalette.warning)
            }
        }
        .padding(.vertical, AppSpacing.xs)
    }

    private func disconnectedRow(for summary: AccountSummary) -> some View {
        #if os(iOS)
        // Die Summe der Buchungen steht beschriftet in der Beschreibung: Sie
        // ist kein Kontostand.
        VStack(alignment: .leading, spacing: 2) {
            PlainAdaptiveRow {
                HStack(spacing: MobileAccountDot.spacing) {
                    ColorDot(token: model.accountColors[summary.id])
                    Text(summary.account.name.trimmingCharacters(in: .whitespaces))
                        .font(AppTypography.rowTitle)
                }
            } trailing: {
                deleteDisconnectedButton(for: summary)
            }
            Group {
                Text(disconnectedSubtitle(summary))
                Text("Summe der Transaktionen: \(PrivacyAwareMoney.signed(summary.netMovement, privacy: privacyState))")
                    .monospacedDigit()
                    .accessibilityLabel("Summe der Transaktionen: \(PrivacyAwareMoney.accessibilityLabel(summary.netMovement, privacy: privacyState, signed: true))")
            }
            .font(AppTypography.sectionSubtitle)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, AppSpacing.s)
        #else
        HStack(spacing: AppSpacing.m) {
            ColorDot(token: model.accountColors[summary.id])
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                Text(summary.account.name.trimmingCharacters(in: .whitespaces))
                    .fontWeight(.medium)
                Text(disconnectedSubtitle(summary))
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: AppSpacing.s)
            // Die Summe ist kein Kontostand und heißt deshalb auch nicht so.
            VStack(alignment: .trailing, spacing: AppSpacing.xs) {
                MoneyText(money: summary.netMovement, signed: true, tintsNegative: true)
                Text("Summe der Transaktionen")
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
            }
            deleteDisconnectedButton(for: summary)
                .controlSize(.small)
        }
        .padding(.vertical, AppSpacing.s)
        #endif
    }

    private func disconnectedSubtitle(_ summary: AccountSummary) -> String {
        [
            summary.account.presentationIdentifier,
            summary.account.type.displayName,
            String(localized: "\(summary.transactionCount) Transaktionen")
        ].joined(separator: " · ")
    }

    private func deleteDisconnectedButton(for summary: AccountSummary) -> some View {
        Button("Löschen …", role: .destructive) {
            accountPendingDeletion = summary
        }
        .accessibilityLabel("Getrenntes Konto \(summary.account.name) mit \(summary.transactionCount) Transaktionen löschen")
        .accessibilityIdentifier("account-delete-disconnected-" + summary.account.id.uuidString)
    }

    private func setBalanceButton(for summary: AccountSummary) -> some View {
        Button {
            activeSheet = .setBalance(summary.account)
        } label: {
            Text("Stand festlegen")
                #if os(iOS)
                // Mit dem Innenabstand des Textlinks 44 pt Tippfläche.
                .frame(minHeight: 28)
                #endif
        }
        .secondaryActionStyle()
        .controlSize(.small)
        .accessibilityLabel("Kontostand für \(summary.account.name) festlegen")
        .accessibilityIdentifier("account-set-balance-" + summary.account.id.uuidString)
    }

    #if os(macOS)
    private func row(for item: AccountListRow) -> some View {
        let needsBalance = item.summary.balance == nil
        return Button {
            openDetail(item.summary.account)
        } label: {
            accountRowContent(item)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(RowHighlightButtonStyle())
        .accessibilityIdentifier("account-detail-" + item.summary.account.id.uuidString)
        .accessibilityLabel(rowAccessibilityLabel(item.summary))
        .accessibilityValue(rowAccessibilityValue(item))
        // Über der Zeile statt in ihrem Label: Buttons im Zeilen-Label
        // blockieren auf macOS den Zeilen-Klick.
        .overlay(alignment: .trailing) {
            if needsBalance {
                setBalanceButton(for: item.summary)
                    .fixedSize()
                    .padding(.trailing, Self.chevronInset)
            }
        }
    }

    /// Platz für Pfeil und Rand rechts von „Stand festlegen“.
    private static let chevronInset: CGFloat = 28

    /// Kennung, Kontoart und die Zahl der Transaktionen.
    private static func accountSubtitle(_ summary: AccountSummary) -> String {
        [
            summary.account.hasExternalIdentifier ? summary.account.presentationIdentifier : nil,
            summary.account.type.displayName,
            String(localized: "\(summary.transactionCount) Transaktionen")
        ].compactMap { $0 }.joined(separator: " · ")
    }

    /// Umgerechneter Wert und woher der Stand stammt.
    private func accountBalanceHint(_ row: AccountListRow) -> String {
        let converted = privacyState.hidesAmounts ? nil : row.converted.map {
            "≈ " + PrivacyAwareMoney.string($0, privacy: privacyState)
        }
        let source = LiquidityPresentation.asOfText(row.summary, privacy: privacyState) ?? String(localized: "Stand")
        return [converted, source].compactMap { $0 }.joined(separator: " · ")
    }

    private func accountRowContent(_ row: AccountListRow) -> some View {
        let summary = row.summary
        return HStack(spacing: AppSpacing.m) {
            ColorDot(token: row.colorToken)
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                Text(summary.account.name)
                    .fontWeight(.medium)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(Self.accountSubtitle(summary))
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
                ForEach(row.currencyWarnings, id: \.self) { warning in
                    Text(warning)
                        .font(AppTypography.metadata)
                        .foregroundStyle(AppPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if row.isExcluded {
                    Text("Nicht im Gesamtstand")
                        .font(AppTypography.metadata)
                        .foregroundStyle(.secondary)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: AppSpacing.s)
            if let balance = summary.balance {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(PrivacyAwareMoney.string(balance, privacy: privacyState))
                        .font(AppTypography.rowMetric)
                        .monospacedDigit()
                        .foregroundStyle(balance.amount < 0 && !privacyState.hidesAmounts ? AppPalette.critical : Color.primary)
                    Text(accountBalanceHint(row))
                        .font(AppTypography.metadata)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                // Betrag und Herkunft bleiben ganz lesbar; umbrechen darf
                // links die Beschreibung.
                .fixedSize(horizontal: true, vertical: false)
            } else {
                // Hält den Platz des darüberliegenden Knopfs frei.
                Text("Stand festlegen")
                    .padding(.horizontal, AppSpacing.m)
                    .fixedSize()
                    .hidden()
            }
            Image(systemName: "chevron.right")
                .font(AppTypography.metadata)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 6)
    }
    #endif
}

private extension AccountListRow {
    /// Was im angezeigten Stand oder im Gesamtstand fehlt (AGENTS #35).
    var currencyWarnings: [String] {
        var warnings: [String] = []
        if isUnconvertible {
            warnings.append(String(localized: "Ohne Kurs, nicht im Gesamtstand"))
        }
        if !summary.foreignCurrencies.isEmpty {
            let codes = summary.foreignCurrencies.map(\.rawValue).sorted().joined(separator: ", ")
            warnings.append(String(localized: "Ohne Transaktionen in \(codes)"))
        }
        return warnings
    }
}

#if os(iOS)
private extension AccountListRow {
    /// Kennung nur, wenn zwei Konten gleich heißen.
    var identifierText: String? {
        needsIdentifier ? summary.account.presentationIdentifier : nil
    }

    /// Die Bank meldet den Stand in anderer Währung: der Betrag der Zeile
    /// ist dann selbst umgerechnet und muss so erkennbar sein.
    @MainActor
    func originalBalanceText(privacy: PrivacyPresentationState) -> String? {
        guard !privacy.hidesAmounts, let original = summary.balanceConvertedFrom else { return nil }
        return String(localized: "umgerechnet aus \(PrivacyAwareMoney.string(original, privacy: privacy))")
    }

    var exclusionText: String? {
        isExcluded ? String(localized: "Nicht im Gesamtstand") : nil
    }
}

/// Farbpunkt des Kontos, mittig zur ersten Textzeile.
private struct MobileAccountDot: View {
    static let spacing: CGFloat = 10
    static let indent = ColorDot.size + spacing

    let token: CategoryColorToken
    @ScaledMetric(relativeTo: .body) private var lineHeight: CGFloat = 22

    var body: some View {
        ColorDot(token: token)
            .frame(height: lineHeight)
    }
}

private struct MobileRowChevron: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .font(AppTypography.sectionSubtitle.weight(.semibold))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }
}

/// Konto mit Stand: Name und Betrag auf einer Grundlinie, darunter Herkunft
/// und umgerechneter Betrag. Was nicht nebeneinander passt, rückt je Zeile
/// untereinander statt gekürzt zu werden.
private struct MobileAccountRowContent: View {
    let row: AccountListRow
    @Environment(PrivacyPresentationState.self) private var privacyState

    private var subtitle: String {
        [row.identifierText, row.sourceText, row.originalBalanceText(privacy: privacyState), row.exclusionText].compactMap { $0 }.joined(separator: " · ")
    }

    private var convertedText: String? {
        guard !privacyState.hidesAmounts, let converted = row.converted else { return nil }
        return "≈ " + PrivacyAwareMoney.string(converted, privacy: privacyState)
    }

    var body: some View {
        HStack(spacing: AppSpacing.s) {
            HStack(alignment: .top, spacing: MobileAccountDot.spacing) {
                MobileAccountDot(token: row.colorToken)
                VStack(alignment: .leading, spacing: 2) {
                    PlainAdaptiveRow {
                        Text(row.summary.account.name)
                            .font(AppTypography.rowTitle)
                            .foregroundStyle(.primary)
                    } trailing: {
                        if let balance = row.summary.balance {
                            Text(PrivacyAwareMoney.string(balance, privacy: privacyState))
                                .amountStyle(.body.weight(.semibold))
                                .foregroundStyle(balance.amount < 0 && !privacyState.hidesAmounts ? AppPalette.critical : Color.primary)
                        }
                    }
                    if !subtitle.isEmpty || convertedText != nil {
                        PlainAdaptiveRow {
                            Text(subtitle)
                        } trailing: {
                            if let convertedText {
                                Text(convertedText).monospacedDigit()
                            }
                        }
                        .font(AppTypography.sectionSubtitle)
                        .foregroundStyle(.secondary)
                    }
                    ForEach(row.currencyWarnings, id: \.self) { warning in
                        Text(warning)
                            .font(AppTypography.sectionSubtitle)
                            .foregroundStyle(AppPalette.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .multilineTextAlignment(.leading)
            }
            MobileRowChevron()
        }
    }
}

/// Konto ohne bekannten Stand: bewusst kein Betrag. Die Summe der Buchungen
/// steht im Kontodetail.
private struct MobileUnknownBalanceContent: View {
    let row: AccountListRow

    var body: some View {
        HStack(alignment: .top, spacing: MobileAccountDot.spacing) {
            MobileAccountDot(token: row.colorToken)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.summary.account.name)
                        .font(AppTypography.rowTitle)
                        .foregroundStyle(.primary)
                    MobileRowChevron()
                }
                Text(
                    [row.identifierText, String(localized: "Kein Kontostand"), row.exclusionText]
                        .compactMap { $0 }
                        .joined(separator: " · ")
                )
                .font(AppTypography.sectionSubtitle)
                .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.leading)
    }
}

/// Details zum Gesamtstand: Anteile mit Aktualität und alle Hinweise dazu,
/// was fehlt oder umgerechnet ist.
private struct MobileLiquiditySheet: View {
    let overview: LiquidityOverview
    let colors: AccountColors
    @Environment(PrivacyPresentationState.self) private var privacyState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AdaptiveSheet(title: String(localized: "Gesamtstand")) {
            ScrollView {
                VStack(alignment: .leading, spacing: AppSpacing.m) {
                    if privacyState.hidesAmounts {
                        Text("Beträge und Anteile sind verborgen.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        let hasDeductions = overview.positiveTotal != overview.total
                        let positive = overview.shares.prefix { $0.fraction > 0 }
                        if !positive.isEmpty {
                            PlainAdaptiveRow {
                                Text("Anteile am Guthaben")
                            } trailing: {
                                if hasDeductions {
                                    Text(PrivacyAwareMoney.string(overview.positiveTotal, privacy: privacyState)).monospacedDigit()
                                }
                            }
                            .font(.headline)
                        }
                        ForEach(Array(overview.shares.enumerated()), id: \.element.id) { index, share in
                            if index == positive.count, index > 0 { Divider() }
                            LiquidityLegendRow(share: share, token: colors[share.id])
                        }
                        Divider()
                        PlainAdaptiveRow {
                            Text("Gesamtstand")
                        } trailing: {
                            Text(PrivacyAwareMoney.string(overview.total, privacy: privacyState)).monospacedDigit()
                        }
                        .font(.headline)
                    }
                    LiquidityNotes(overview: overview)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, AppLayout.pageHorizontalPadding)
                .padding(.vertical, AppSpacing.m)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
#endif

/// „Stand festlegen“: der Kontostand am Ende eines Tages, wie ihn Bank
/// oder Geldbeutel zeigen. Buchungen dieses Tages sind darin enthalten.
private struct AccountBalanceSheet: View {
    let account: Account
    let onSave: @MainActor (Decimal, Date) async -> Void

    @State private var balance: Decimal?
    @State private var date = Date()
    @State private var isSaving = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AdaptiveSheet(
            title: String(localized: "Stand festlegen"),
            subtitle: account.name
        ) {
            Form {
                Section {
                    DecimalInputField(
                        title: String(localized: "Kontostand"),
                        currency: account.currency,
                        value: $balance
                    )
                    .accessibilityIdentifier("account-balance-input")
                    DatePicker("Stand am Ende von", selection: $date, in: ...Date(), displayedComponents: .date)
                        .accessibilityLabel("Tag des Kontostands")
                } footer: {
                    Text("Transaktionen dieses Tages sind enthalten, spätere verändern den Stand.")
                }
                .untitledSection()
            }
            .financeFormStyle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCancelButton { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Speichern") {
                        guard let balance else { return }
                        isSaving = true
                        Task {
                            await onSave(balance, date)
                            dismiss()
                        }
                    }
                    .disabled(balance == nil || isSaving)
                    .accessibilityIdentifier("account-balance-save")
                }
            }
        }
        #if os(macOS)
        .frame(width: 440, height: 300)
        #endif
    }
}
