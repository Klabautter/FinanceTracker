import Foundation

/// Aufbereitete Kontozeile für die Kontenseite (Mac und iPhone): eine Zeile je
/// aktivem Konto mit Farbpunkt-Index, ggf. umgerechnetem Betrag und Herkunft.
struct AccountListRow: Identifiable, Hashable, Sendable {
    let summary: AccountSummary
    /// Originaler Index in `LiquidityOverview.shares` bei positivem Guthaben.
    let shareIndex: Int?
    /// Betrag in Basiswährung, nur wenn `LiquidityOverview.Share.isConverted`.
    let converted: Money?
    let isUnconvertible: Bool
    let isExcluded: Bool
    /// Kurze Herkunft des Stands (ohne Beträge); `nil` bei fehlendem Stand.
    let sourceText: String?
    /// `true`, wenn mehrere aktive Konten denselben Namen tragen.
    let needsIdentifier: Bool

    var id: UUID { summary.id }
}

@MainActor
@Observable
final class AccountsModel {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBankInstitutionCache & HasBankProviderFactory & HasBankSyncCoordinator & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasConnectionRepository & HasEnableBankingCredentialStore & HasFxRateProvider & HasImportBatchRepository & HasMerchantRepository & HasPreferences & HasRuleRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionRepository & HasUndoService

    let dependencies: Dependencies
    /// Single Source für Consent/SCA-Einstufung (T-10d, RTS Art. 10),
    /// keine duplizierte Ablauf-Logik neben `BankConnectModel` (#11).
    private let healthEvaluator = ConnectionHealthEvaluator()

    private(set) var accounts: [AccountSummary] = []
    /// Konten ohne Verbindung (nach „Verbindung trennen"). Ihre Buchungen
    /// zählen weiter in allen Auswertungen mit, deshalb bleiben sie sichtbar
    /// und lassen sich hier samt Buchungen löschen.
    private(set) var disconnectedAccounts: [AccountSummary] = []

    private(set) var connections: [Connection] = []
    /// Roh-Ergebnis von `LiquidityCalculator` über alle aktiven Konten;
    /// `liquidity` blendet es aus, sobald kein Konto einfließt.
    private var liquidityOverview: LiquidityOverview?
    /// Gesamtstand über alle aktiven Konten mit bekanntem Stand.
    var liquidity: LiquidityOverview? {
        liquidityOverview.flatMap { $0.shares.isEmpty ? nil : $0 }
    }

    /// Sichtbare aktive Konten in der Reihenfolge des Anteilsbalkens, danach
    /// Konten im Minus, nicht gezählte und solche ohne Stand.
    var listRows: [AccountListRow] {
        allListRows.filter { !$0.summary.account.isHiddenInList }
    }

    /// Vom Nutzer ausgeblendete aktive Konten; `shareIndex` bleibt stabil.
    var hiddenListRows: [AccountListRow] {
        allListRows.filter(\.summary.account.isHiddenInList)
    }

    /// Namen aller nicht im Gesamtstand enthaltenen aktiven Konten; leer ohne Gesamtstand.
    var omittedNames: [String] {
        guard let liquidity else { return [] }
        return (liquidity.unconvertible + liquidity.excluded + liquidity.withoutBalance)
            .map(\.account.name)
    }
    /// Laden (AGENTS #37); Speicher-, Lösch- und Eingabefehler stehen
    /// getrennt in `actionError`.
    private(set) var loadState: LoadState = .idle
    private(set) var actionError: String?

    func dismissActionError() {
        actionError = nil
    }
    var isLoading: Bool { loadState.isLoading }

    var dataRevision: Int { dependencies.changeTracker.revision }

    /// Ablageort der Beleg-Dateien; `nil` = Standardverzeichnis der App.
    private let attachmentsBaseDirectory: URL?

    init(dependencies: Dependencies, attachmentsBaseDirectory: URL? = nil) {
        self.dependencies = dependencies
        self.attachmentsBaseDirectory = attachmentsBaseDirectory
    }

    /// Verbindungen ohne gespeicherten Banknamen bekommen ihn aus der
    /// Institutions-ID, ohne Netzwerkzugriff und ohne Bankabruf.
    private func namedConnections(_ connections: [Connection]) async -> [Connection] {
        var named: [Connection] = []
        var changed: [Connection] = []
        for connection in connections {
            guard connection.institutionName == nil, let institutionID = connection.institutionID,
                  let name = dependencies.bankProviderFactory.makeBankDataProvider(for: connection)
                      .institutionDisplayName(forInstitutionID: institutionID) else {
                named.append(connection)
                continue
            }
            var updated = connection
            updated.institutionName = name
            named.append(updated)
            changed.append(updated)
        }
        if !changed.isEmpty {
            try? await dependencies.connectionRepository.upsert(changed)
        }
        return named
    }

    /// Während eines Ladens kam ein weiterer Anstoß: danach erneut laden.
    @ObservationIgnored private var reloadRequested = false

    func load() async {
        guard !isLoading else {
            reloadRequested = true
            return
        }
        let signpost = PerfSignpost.signposter.beginInterval("AccountsLoad")
        loadState = .loading
        var failure: String?
        defer {
            loadState = failure.map { .failed($0) } ?? .loaded
            PerfSignpost.signposter.endInterval("AccountsLoad", signpost)
        }
        reloadRequested = false
        failure = await loadOnce()
        while reloadRequested {
            reloadRequested = false
            // Eigener Task: Wer das erste Laden begonnen hat, kann schon
            // abgebrochen sein; der spätere Anstoß gilt trotzdem.
            failure = await Task { await self.loadOnce() }.value
        }
    }

    private func loadOnce() async -> String? {
        do {
            let converter = await dependencies.fxRateProvider.converter()
            async let balancesTask = LoadAccountBalances(
                accountRepository: dependencies.accountRepository,
                transactionRepository: dependencies.transactionRepository
            ).execute(converter: converter)
            async let connectionsTask = dependencies.connectionRepository.connections()
            let balances = try await balancesTask
            let fetchedConnections = try await connectionsTask
            connections = await namedConnections(fetchedConnections).sorted { $0.updatedAt > $1.updatedAt }
            // Deaktivierte Konten (z. B. nach „Verbindung trennen" oder
            // Re-Connect-Dedup) stehen nicht zwischen den aktiven Konten,
            // sondern in einem eigenen Abschnitt „Getrennte Konten".
            accounts = balances.active
            disconnectedAccounts = balances.inactive
            liquidityOverview = LiquidityCalculator(
                baseCurrency: dependencies.baseCurrency,
                converter: converter
            ).overview(of: balances.active)
            return nil
        } catch {
            return String(localized: "Die Konten konnten nicht geladen werden.")
        }
    }

    func sync(connection: Connection) async -> String? {
        do {
            // Über den Koordinator: Provider-Routing nach
            // Connection.provider, und nie zwei Abrufe gleichzeitig (z. B.
            // Klick während des automatischen Abrufs).
            let result = try await dependencies.bankSyncCoordinator.sync(connection, dependencies: dependencies)
            dependencies.changeTracker.markChanged()
            actionError = nil // Erfolg: alter Fehlerhinweis ist erledigt
            await load()
            return String(localized: "Sync fertig: \(result.importedCount) neu, \(result.updatedCount) aktualisiert.")
        } catch let error as BankProviderError {
            actionError = String(localized: "Sync fehlgeschlagen: \(Self.providerFailureMessage(for: error))")
            return nil
        } catch {
            actionError = String(localized: "Sync fehlgeschlagen: \(BankErrorPresentation.message(for: error))")
            return nil
        }
    }

    /// WP-MacUX: „(FinanceTracker.BankProviderError-Fehler 2.)" ist
    /// unbenutzbar: HTTP-Status und Provider-Fehlerbody sind die konkrete
    /// Ursache (z. B. abgelaufene Session) und werden sichtbar gemacht.
    private static func providerFailureMessage(for error: BankProviderError) -> String {
        BankErrorPresentation.message(for: error)
    }

    func disconnect(connection: Connection) async {
        do {
            try await DisconnectBankConnection(
                connectionRepository: dependencies.connectionRepository
            )(connection)
            dependencies.changeTracker.markChanged()
            actionError = nil // Erfolg: alter Fehlerhinweis ist erledigt
            await load()
        } catch {
            actionError = String(localized: "Verbindung konnte nicht getrennt werden.")
            // Den tatsächlich gespeicherten Stand zeigen, statt eines
            // angenommenen: keine verdeckte Abweichung zwischen UI und Store.
            await load()
        }
    }

    /// Löscht ein getrenntes Konto samt Buchungen. Aktive Konten sind hier
    /// bewusst ausgeschlossen: Sie hängen an einer Verbindung oder werden
    /// vom Nutzer gepflegt.
    func deleteDisconnectedAccount(_ account: Account) async {
        guard !account.isActive else { return }
        await deleteAccountWithTransactions(account)
    }

    /// Selbst angelegte Konten (Bargeld, Karte ohne Anbindung …) darf der
    /// Nutzer jederzeit wieder entfernen. Konten einer Bankverbindung nicht:
    /// Sie kämen beim nächsten Abruf zurück; dafür gibt es „Verbindung
    /// trennen" und danach den Abschnitt „Getrennte Konten".
    func canDeleteManually(_ account: Account) -> Bool {
        // Auch beim Datei-Import angelegte Konten sind vom Nutzer erstellt.
        account.isActive && [.manual, .csvImport].contains(account.source) && account.connectionID == nil
    }

    /// Löscht ein manuelles Konto samt seiner Buchungen und Belege.
    func deleteManualAccount(_ account: Account) async {
        guard canDeleteManually(account) else { return }
        await deleteAccountWithTransactions(account)
    }

    private func deleteAccountWithTransactions(_ account: Account) async {
        do {
            // Quarantine receipts until the account deletion commits.
            let transactionIDs = Set(
                try await dependencies.transactionRepository
                    .transactions(matching: TransactionQuery(accountIDs: [account.id]))
                    .map(\.id)
            )
            try await AttachmentCleanup.withAttachmentCleanup(
                of: transactionIDs,
                dependencies: dependencies,
                baseDirectory: attachmentsBaseDirectory
            ) {
                try await self.dependencies.accountRepository.deleteAccountWithTransactions(id: account.id)
                self.dependencies.changeTracker.markChanged()
            }
            dependencies.undoService.removeAll()
            actionError = nil // Erfolg: alter Fehlerhinweis ist erledigt
            await load()
        } catch {
            actionError = String(localized: "Das Konto konnte nicht gelöscht werden.")
        }
    }

    /// „Stand festlegen" aus der Kontenliste: Der genannte Stand gilt am
    /// Ende des Tages `date`; gespeichert wird der passende Anfangsbestand.
    func setBalance(_ balance: Decimal, for account: Account, on date: Date = Date()) async {
        do {
            try await SetAccountBalance(
                accountRepository: dependencies.accountRepository,
                transactionRepository: dependencies.transactionRepository
            )(balance, for: account, on: date)
            dependencies.changeTracker.markChanged()
            actionError = nil // Erfolg: alter Fehlerhinweis ist erledigt
            await load()
        } catch {
            actionError = String(localized: "Der Kontostand konnte nicht gespeichert werden.")
        }
    }

    func consentWarning(for connection: Connection, now: Date = Date()) -> String? {
        switch healthEvaluator.health(for: connection, now: now) {
        case .expired:
            return String(localized: "Zustimmung abgelaufen, bitte erneut verbinden")
        case .expiring(let days):
            return String(localized: "Zustimmung läuft in \(days) Tag(en) ab")
        case .noConsentInfo, .healthy, .blocked:
            return nil
        }
    }

    func connectionStatusLabel(for connection: Connection, now: Date = Date()) -> String {
        ConnectionStatusPresentation.label(
            for: connection,
            health: healthEvaluator.health(for: connection, now: now),
            now: now,
            accountCount: accountCount(for: connection)
        )
    }

    /// Konten dieser Verbindung, aktive wie getrennte.
    func accountCount(for connection: Connection) -> Int {
        (accounts + disconnectedAccounts).filter { $0.account.connectionID == connection.id }.count
    }

    /// Verbindung ohne freigegebene Konten (Bank nicht im Control Panel verknüpft).
    func connectionHasNoAccounts(_ connection: Connection) -> Bool {
        ConnectionStatusPresentation.hasNoAccounts(connection, accountCount: accountCount(for: connection))
    }

    /// Eine aktive Verbindung ohne erfolgreichen Abruf seit einer Woche.
    func connectionDataIsStale(_ connection: Connection, now: Date = Date()) -> Bool {
        ConnectionStatusPresentation.isStale(connection, now: now)
    }

    func connectionNeedsReconnect(_ connection: Connection, now: Date = Date()) -> Bool {
        ConnectionStatusPresentation.needsReconnect(
            connection,
            health: healthEvaluator.health(for: connection, now: now),
            now: now,
            accountCount: accountCount(for: connection)
        )
    }

    private var allListRows: [AccountListRow] {
        guard let overview = liquidityOverview else { return [] }
        let nameCounts = Dictionary(
            accounts.map { (Self.normalizedAccountName($0.account.name), 1) },
            uniquingKeysWith: +
        )
        func needsIdentifier(_ summary: AccountSummary) -> Bool {
            (nameCounts[Self.normalizedAccountName(summary.account.name)] ?? 0) > 1
        }
        func makeRow(
            _ summary: AccountSummary,
            shareIndex: Int? = nil,
            converted: Money? = nil,
            isUnconvertible: Bool = false,
            isExcluded: Bool = false
        ) -> AccountListRow {
            AccountListRow(
                summary: summary,
                shareIndex: shareIndex,
                converted: converted,
                isUnconvertible: isUnconvertible,
                isExcluded: isExcluded,
                sourceText: Self.listSourceText(for: summary),
                needsIdentifier: needsIdentifier(summary)
            )
        }

        var rows: [AccountListRow] = []
        rows.reserveCapacity(accounts.count)
        for (index, share) in overview.shares.enumerated() {
            rows.append(makeRow(
                share.summary,
                shareIndex: share.fraction > 0 ? index : nil,
                converted: share.isConverted ? share.converted : nil
            ))
        }
        for summary in overview.unconvertible {
            rows.append(makeRow(summary, isUnconvertible: true))
        }
        for summary in overview.excluded where summary.balance != nil {
            rows.append(makeRow(summary, isExcluded: true))
        }
        for summary in overview.withoutBalance {
            rows.append(makeRow(summary))
        }
        for summary in overview.excluded where summary.balance == nil {
            rows.append(makeRow(summary, isExcluded: true))
        }
        return rows
    }

    private nonisolated static func normalizedAccountName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).localizedLowercase
    }

    nonisolated static func listSourceText(
        for summary: AccountSummary,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String? {
        guard summary.balance != nil else { return nil }
        switch summary.balanceBasis {
        case .reported(let source):
            let origin = switch source {
            case .bank: String(localized: "Bank")
            case .file: String(localized: "Auszug")
            }
            guard let date = summary.balanceReportedAt else { return origin }
            if calendar.isDate(date, inSameDayAs: now) {
                let time = date.formatted(date: .omitted, time: .shortened)
                return String(localized: "\(origin) · heute, \(time)")
            }
            let day = calendar.isDate(date, equalTo: now, toGranularity: .year)
                ? date.formatted(.dateTime.day().month(.abbreviated))
                : date.formatted(.dateTime.day().month(.abbreviated).year())
            return String(localized: "\(origin) · \(day)")
        case .openingBalance:
            return String(localized: "Aus Anfangsbestand")
        case nil:
            return nil
        }
    }
}


/// A local reference distinguishes provider accounts that supply the holder's
/// name instead of a masked bank identifier. It is explicitly not an IBAN.
extension Account {
    /// Bank- oder Karten-Kennung vorhanden? Manuelle Konten (Bargeld)
    /// haben keine, die Zeile zeigt dann keine Pseudo-Referenz.
    var hasExternalIdentifier: Bool {
        if let ibanLast4, !ibanLast4.isEmpty { return true }
        if let maskedIdentifier, !maskedIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return false
    }

    var presentationIdentifier: String {
        if let ibanLast4, !ibanLast4.isEmpty { return "•••• " + ibanLast4 }
        if let maskedIdentifier {
            let identifier = maskedIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if !identifier.isEmpty, identifier.caseInsensitiveCompare(name) != .orderedSame {
                return identifier
            }
        }
        return String(localized: "Referenz") + " " + id.uuidString.prefix(8)
    }
}

@MainActor
@Observable
final class AccountDetailModel {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasCategoryRepository & HasFxRateProvider & HasTransactionAnnotationRepository & HasTransactionRepository

    /// Wird beim Laden aus dem Repository aufgefrischt (nach „Bearbeiten").
    private(set) var account: Account
    private let dependencies: Dependencies
    private(set) var transactions: [Transaction] = []
    private(set) var netMovement: Decimal = 0
    /// Aktueller Stand wie in der Kontenliste: gemeldeter Stand (Bank oder
    /// Kontoauszug) vor Anfangsbestand; ohne beides `nil`.
    private(set) var balanceResult: AccountBalanceCalculator.Result?
    var balance: Decimal? { balanceResult?.amount }
    private(set) var transactionCount = 0
    private(set) var foreignCurrencies: Set<CurrencyCode> = []
    /// Beginnt ladend, damit das Detail nie kurz leer aufblitzt (AGENTS #37).
    private(set) var loadState: LoadState = .loading
    var isLoading: Bool { loadState.isLoading }
    private var categoriesByID: [UUID: Category] = [:]

    init(account: Account, dependencies: Dependencies) {
        self.account = account
        self.dependencies = dependencies
    }

    func category(for transaction: Transaction) -> Category? {
        transaction.categoryID.flatMap { categoriesByID[$0] }
    }

    func load() async {
        loadState = .loading
        var failure: String?
        defer { loadState = failure.map { .failed($0) } ?? .loaded }
        do {
            if let fresh = try await dependencies.accountRepository.account(id: account.id) {
                account = fresh
            }
            var query = TransactionQuery()
            query.accountIDs = [account.id]
            async let rowsTask = dependencies.transactionRepository.transactions(matching: query)
            async let categoriesTask = dependencies.categoryRepository.categories()
            let rows = try await rowsTask
            let categories = try await categoriesTask
            let active = rows.filter { $0.status.isEffective }
            transactionCount = active.count
            let ownCurrency = active.filter { $0.amount.currency == account.currency }
            netMovement = ownCurrency.reduce(Decimal(0)) { $0 + $1.amount.amount }
            balanceResult = AccountBalanceCalculator.balance(
                for: account,
                movements: ownCurrency.map { .init(date: $0.displayDate, amount: $0.amount.amount) },
                converter: await dependencies.fxRateProvider.converter()
            )
            foreignCurrencies = Set(active.map(\.amount.currency)).subtracting([account.currency])
            categoriesByID = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0) })
            let latest = Array(active.sorted {
                ($0.bookedAt ?? $0.createdAt) > ($1.bookedAt ?? $1.createdAt)
            }.prefix(50))
            let annotations = try await dependencies.transactionAnnotationRepository.annotations(
                transactionIDs: Set(latest.map(\.id))
            )
            transactions = EffectiveTransactionResolver().applying(annotations: annotations, to: latest)
        } catch {
            failure = String(localized: "Konto-Daten konnten nicht geladen werden.")
        }
    }
}
