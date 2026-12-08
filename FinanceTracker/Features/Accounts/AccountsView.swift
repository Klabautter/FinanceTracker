import SwiftUI

struct AccountsView: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBankInstitutionCache & HasBankProviderFactory & HasBankSyncCoordinator & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasConnectionRepository & HasEnableBankingCredentialStore & HasFxRateProvider & HasImportBatchRepository & HasImportProviders & HasMerchantRepository & HasPreferences & HasRuleRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionRepository & HasUserDefaults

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
    @Environment(PrivacyPresentationState.self) private var privacyState
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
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

        var id: String {
            switch self {
            case .addDataSource: "add-data-source"
            case .account(let account): "account-\(account.id.uuidString)"
            case .editor(let account): "editor-\(account?.id.uuidString ?? "new")"
            case .renewal(let connection, let purpose): "renewal-\(purpose)-\(connection.id.uuidString)"
            case .setBalance(let account): "set-balance-\(account.id.uuidString)"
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
            Label("Datenquelle hinzufügen", systemImage: "plus")
        }
        .accessibilityLabel("Neue Datenquelle hinzufügen oder Datei importieren")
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
        .workspaceToolbar {
            // Ein Plus für alles: Das Datenquellen-Blatt enthält auch
            // „Konto manuell anlegen".
            ToolbarItem(placement: .primaryAction) {
                addDataSourceButton
                    .help("Bank verbinden oder Datei importieren")
            }
        }
        .workspaceNavigationTitle(String(localized: "Konten"))
        .workspaceHeading(String(localized: "Konten"), eyebrow: String(localized: "Alltag"))
        .workspaceCanvas()
        .reloadWhenVisible(revision: model.dataRevision) {
            await model.load()
            await consumePendingRoute()
        }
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
            }
        }
        #if os(iOS)
        .navigationDestination(item: $pushedAccount) { account in
            accountDetail(account, isPushed: true)
        }
        #endif
        .alert(
            "Verbindung trennen?",
            isPresented: Binding(
                get: { connectionPendingDisconnect != nil },
                set: { if !$0 { connectionPendingDisconnect = nil } }
            ),
            presenting: connectionPendingDisconnect
        ) { connection in
            Button("Verbindung trennen", role: .destructive) {
                connectionPendingDisconnect = nil
                Task { await model.disconnect(connection: connection) }
            }
            Button("Abbrechen", role: .cancel) {
                connectionPendingDisconnect = nil
            }
        } message: { connection in
            Text("Die Verbindung zu \(connection.displayName) wird entfernt. Zugehörige Konten wandern in „Getrennte Konten“; bereits importierte Transaktionen bleiben erhalten, bis du das Konto dort löschst.")
        }
        .alert(
            "Konto und Buchungen löschen?",
            isPresented: Binding(
                get: { accountPendingDeletion != nil },
                set: { if !$0 { accountPendingDeletion = nil } }
            ),
            presenting: accountPendingDeletion
        ) { summary in
            Button("Konto löschen", role: .destructive) {
                accountPendingDeletion = nil
                Task { await model.deleteDisconnectedAccount(summary.account) }
            }
            Button("Abbrechen", role: .cancel) {
                accountPendingDeletion = nil
            }
        } message: { summary in
            Text("„\(summary.account.name.trimmingCharacters(in: .whitespaces))“ (\(summary.account.presentationIdentifier)) wird mit \(summary.transactionCount) Buchungen endgültig entfernt. Das lässt sich nicht rückgängig machen.")
        }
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
                if let liquidity = model.liquidity {
                    liquidityHero(liquidity)
                }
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
                if !model.visibleAccounts.isEmpty {
                    PageSection(String(localized: "Deine Konten")) {
                        VStack(spacing: 0) {
                            ForEach(model.visibleAccounts) { summary in
                                row(for: summary)
                                if summary.id != model.visibleAccounts.last?.id { accountDivider }
                            }
                        }
                    }
                }
                if !model.hiddenAccounts.isEmpty {
                    DisclosureGroup(isExpanded: $showsHiddenAccounts) {
                        VStack(spacing: 0) {
                            ForEach(model.hiddenAccounts) { summary in
                                row(for: summary)
                                if summary.id != model.hiddenAccounts.last?.id { accountDivider }
                            }
                        }
                        .padding(.top, AppSpacing.s)
                    } label: {
                        Text("Ausgeblendete Konten (\(model.hiddenAccounts.count))")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("accounts-hidden-group")
                }
                if !model.disconnectedAccounts.isEmpty {
                    PageSection(String(localized: "Getrennte Konten"), subtitle: String(localized: "Ohne Verbindung: Ihre Buchungen zählen weiter in Übersicht, Analyse und Budgets mit")) {
                        VStack(spacing: 0) {
                            ForEach(model.disconnectedAccounts) { summary in
                                disconnectedRow(for: summary)
                                if summary.id != model.disconnectedAccounts.last?.id { accountDivider }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, AppLayout.pageHorizontalPadding)
            #if !os(macOS)
            .padding(.top, AppLayout.pageVerticalPadding)
            #endif
            .padding(.bottom, AppSpacing.l)
            .frame(maxWidth: AppLayout.summaryMaximumWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Vor dem Seitenhintergrund: das Leuchten liegt hinter dem Inhalt.
        .bankRefreshable { await model.load() }
        .workspaceCanvas()
    }

    /// iPhone: Zeilen gliedert der Abstand, wie in allen Listen.
    @ViewBuilder
    private var accountDivider: some View {
        #if os(macOS)
        Divider().padding(.leading, 52)
        #endif
    }

    /// iPhone: Der Titel genügt, die Hinweise unter der Verteilung erklären den Rest.
    private static var liquiditySubtitle: String? {
        #if os(iOS)
        nil
        #else
        String(localized: "Liquide Mittel aller Konten, ohne Depotbestände")
        #endif
    }

    private func liquidityHero(_ liquidity: LiquidityOverview) -> some View {
        PageSection(String(localized: "Gesamtstand"), subtitle: Self.liquiditySubtitle) {
            VStack(alignment: .leading, spacing: AppSpacing.m) {
                Text(PrivacyAwareMoney.string(liquidity.total, privacy: privacyState))
                    .font(AppTypography.heroMetric)
                    .monospacedDigit()
                    .foregroundStyle(liquidity.total.amount < 0 ? AppPalette.critical : Color.primary)
                    .contentTransition(.numericText())
                    .animation(.snappy, value: liquidity.total)
                    .accessibilityLabel(String(localized: "Gesamtstand \(PrivacyAwareMoney.accessibilityLabel(liquidity.total, privacy: privacyState, signed: true))"))
                    .accessibilityIdentifier("accounts-liquidity-total")
                LiquidityShareBar(overview: liquidity)
                VStack(spacing: AppSpacing.s) {
                    ForEach(Array(liquidity.shares.enumerated()), id: \.element.id) { index, share in
                        LiquidityLegendRow(share: share, index: index)
                    }
                }
                LiquidityNotes(overview: liquidity)
            }
        }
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
                    if model.connectionHasNoAccounts(connection) {
                        Text("Die Bank ist bei Enable Banking nicht verknüpft. Im Control Panel „Konten verknüpfen“ wählen, dann neu verbinden.")
                            .font(.caption)
                            .foregroundStyle(AppPalette.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let last = connection.lastSuccessfulSyncAt {
                        Text("Zuletzt aktualisiert: \(AppDateFormatter.relativeAge(last))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Noch nie synchronisiert")
                            .font(.caption)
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
                if isSyncing {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("Verbindung wird aktualisiert")
                } else {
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
                    .help("Umsätze dieser Verbindung jetzt abrufen")
                    Menu {
                        if connection.provider == .enablebanking {
                            Button("Neu autorisieren …") {
                                activeSheet = .renewal(connection, .reauthorize)
                            }
                            Button("Ältere Umsätze anfragen …") {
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
            }
            if let warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(AppPalette.warning)
            }
        }
        .padding(.vertical, AppSpacing.xs)
    }

    private func disconnectedRow(for summary: AccountSummary) -> some View {
        HStack(spacing: AppSpacing.m) {
            accountMark(summary, color: .gray)
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                Text(summary.account.name.trimmingCharacters(in: .whitespaces))
                    .fontWeight(.medium)
                Text(
                    [
                        summary.account.presentationIdentifier,
                        summary.account.type.displayName,
                        String(localized: "\(summary.transactionCount) Transaktionen")
                    ].joined(separator: " · ")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: AppSpacing.s)
            MoneyText(money: summary.netMovement, signed: true)
                .font(.callout)
                .foregroundStyle(.secondary)
            Button("Löschen…", role: .destructive) {
                accountPendingDeletion = summary
            }
            .controlSize(.small)
            .accessibilityLabel("Getrenntes Konto \(summary.account.name) mit \(summary.transactionCount) Buchungen löschen")
            .accessibilityIdentifier("account-delete-disconnected-" + summary.account.id.uuidString)
        }
        .padding(.vertical, AppSpacing.s)
    }

    private func row(for summary: AccountSummary) -> some View {
        #if os(macOS)
        HStack(spacing: AppSpacing.s) {
            accountRowButton(for: summary)
            // Ohne Stand lässt er sich hier direkt festlegen, ohne den Weg
            // über „Bearbeiten“ im Detail. Eigener Button neben der Zeile:
            // Buttons im Zeilen-Label blockieren auf macOS den Zeilen-Klick.
            if summary.balance == nil {
                setBalanceButton(for: summary)
            }
        }
        #else
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            accountRowButton(for: summary)
            if summary.balance == nil {
                setBalanceButton(for: summary)
                    .padding(.leading, 23 + AppSpacing.m)
                    .padding(.bottom, AppSpacing.xs)
            }
        }
        #endif
    }

    private func accountRowButton(for summary: AccountSummary) -> some View {
        Button {
            openDetail(summary.account)
        } label: {
            accountRowContent(summary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(RowHighlightButtonStyle())
        .accessibilityIdentifier("account-detail-" + summary.account.id.uuidString)
        .accessibilityLabel(
            summary.balance.map { balance in
                String(localized: "Konto \(summary.account.name), \(summary.account.presentationIdentifier), aktueller Stand: \(PrivacyAwareMoney.accessibilityLabel(balance, privacy: privacyState, signed: true)), \(summary.transactionCount) Transaktionen, Detail öffnen")
            } ?? String(localized: "Konto \(summary.account.name), \(summary.account.presentationIdentifier), Netto der erfassten Buchungen, kein aktueller Kontostand: \(PrivacyAwareMoney.accessibilityLabel(summary.netMovement, privacy: privacyState, signed: true)), \(summary.transactionCount) Transaktionen, Detail öffnen")
        )
    }

    private func setBalanceButton(for summary: AccountSummary) -> some View {
        Button("Stand festlegen") {
            activeSheet = .setBalance(summary.account)
        }
        .secondaryActionStyle()
        .controlSize(.small)
        .accessibilityLabel("Kontostand für \(summary.account.name) festlegen")
        .accessibilityIdentifier("account-set-balance-" + summary.account.id.uuidString)
    }

    /// Kennung, Kontoart und (wo Platz ist) die Zahl der Transaktionen. Auf
    /// dem iPhone bleibt die Zeile einzeilig; die Anzahl steht im Kontodetail.
    private static func accountSubtitle(_ summary: AccountSummary) -> String {
        var parts = [
            summary.account.hasExternalIdentifier ? summary.account.presentationIdentifier : nil,
            summary.account.type.displayName
        ].compactMap { $0 }
        #if !os(iOS)
        parts.append(String(localized: "\(summary.transactionCount) Transaktionen"))
        #endif
        return parts.joined(separator: " · ")
    }

    /// Woher der Betrag der Zeile stammt (Stand vom …, Summe der Buchungen).
    private func accountBalanceHints(_ summary: AccountSummary) -> [String] {
        guard summary.balance != nil else { return [String(localized: "Summe der Transaktionen")] }
        var hints = [LiquidityPresentation.asOfText(summary, privacy: privacyState) ?? String(localized: "Stand")]
        if summary.account.excludedFromTotal {
            hints.append(String(localized: "Nicht im Gesamtstand"))
        }
        return hints
    }

    /// iPhone mit großer Schrift: Der Betrag rückt unter den Text, damit Name
    /// und Beschreibung die ganze Zeilenbreite bekommen statt gekürzt zu werden.
    private var stacksAccountAmount: Bool {
        #if os(iOS)
        dynamicTypeSize >= .xxLarge
        #else
        false
        #endif
    }

    // Mit Anfangsbestand gibt es einen echten Stand (Minus = rot). Netto der
    // Buchungen ist kein Kontostand: Minus bleibt neutral, damit eine Karte
    // mit Ausgaben nicht wie ein Problem aussieht.
    private func accountAmount(_ summary: AccountSummary) -> some View {
        Group {
            #if os(iOS)
            // iPhone: Kontostände ohne „+“ und neutral wie in Wallet; nur ein
            // negativer Stand ist rot. Das Netto ohne Stand bleibt gedämpft.
            if let balance = summary.balance {
                Text(PrivacyAwareMoney.string(balance, privacy: privacyState))
                    .monospacedDigit()
                    .foregroundStyle(balance.amount < 0 && !privacyState.hidesAmounts ? AppPalette.critical : Color.primary)
                    .accessibilityLabel(PrivacyAwareMoney.accessibilityLabel(balance, privacy: privacyState))
            } else {
                Text(PrivacyAwareMoney.string(summary.netMovement, privacy: privacyState))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(PrivacyAwareMoney.accessibilityLabel(summary.netMovement, privacy: privacyState))
            }
            #else
            if let balance = summary.balance {
                MoneyText(money: balance, signed: true, tintsNegative: true)
            } else {
                MoneyText(money: summary.netMovement, signed: true)
            }
            #endif
        }
        .font(AppTypography.rowMetric)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func accountRowContent(_ summary: AccountSummary) -> some View {
        HStack(spacing: AppSpacing.m) {
            accountMark(summary, color: accountColor(summary.account.type))
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                Text(summary.account.name)
                    .fontWeight(.medium)
                    .foregroundStyle(.primary)
                    .lineLimit(stacksAccountAmount ? 2 : 1)
                Text(Self.accountSubtitle(summary))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    #if os(iOS)
                    .lineLimit(stacksAccountAmount ? 2 : 1)
                    #endif
                #if os(iOS)
                // Schmale Breite: Der Hinweis zum Betrag steht links unter der
                // Beschreibung, damit rechts nur der Betrag Platz braucht.
                Text(accountBalanceHints(summary).joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(stacksAccountAmount ? 2 : 1)
                    .minimumScaleFactor(0.85)
                #endif
                if !summary.foreignCurrencies.isEmpty {
                    Text("Fremdwährungen (\(summary.foreignCurrencies.map(\.rawValue).sorted().joined(separator: ", "))) sind nicht enthalten")
                        .font(.caption2)
                        .foregroundStyle(AppPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if stacksAccountAmount {
                    accountAmount(summary)
                        .padding(.top, 2)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: AppSpacing.s)
            VStack(alignment: .trailing, spacing: 2) {
                if !stacksAccountAmount {
                    accountAmount(summary)
                }
                #if os(macOS)
                if summary.balance == nil {
                    Text("Summe der Transaktionen")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .help(String(localized: "Kein Kontostand: Die Bank oder ein Kontoauszug mit Saldo liefert ihn, sonst im Konto einen Anfangsbestand festlegen."))
                } else {
                    ForEach(accountBalanceHints(summary), id: \.self) { hint in
                        Text(hint)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                #endif
            }
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 10)
        #if os(macOS)
        .padding(.horizontal, 6)
        #endif
    }

    /// Zeilen-Zeichen eines Kontos: auf dem iPhone der Anfangsbuchstabe wie
    /// in allen Listen, auf dem Mac das Symbol der Kontoart.
    @ViewBuilder
    private func accountMark(_ summary: AccountSummary, color: Color) -> some View {
        #if os(iOS)
        InitialMark(
            name: summary.account.name.trimmingCharacters(in: .whitespaces),
            color: summary.account.type.markToken.pastel
        )
        #else
        IconTile(systemName: summary.account.type.systemImage, color: color, size: 36)
        #endif
    }

    private func accountColor(_ type: AccountType) -> Color { type.markToken.color }
}

private extension AccountType {
    /// Farbton des Zeilen-Zeichens je Kontoart.
    var markToken: CategoryColorToken {
        switch self {
        case .checking: .blue
        case .creditCard: .purple
        case .cryptoCard: .orange
        case .savings, .cash: .green
        default: .gray
        }
    }
}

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
                        title: String(localized: "Kontostand in \(account.currency.rawValue) (z. B. 120)"),
                        value: $balance
                    )
                    .accessibilityIdentifier("account-balance-input")
                    DatePicker("Stand am Ende von", selection: $date, in: ...Date(), displayedComponents: .date)
                        .accessibilityLabel("Tag des Kontostands")
                } footer: {
                    Text("Buchungen dieses Tages sind enthalten, spätere verändern den Stand.")
                }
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
