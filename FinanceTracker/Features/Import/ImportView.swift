import SwiftUI
import UniformTypeIdentifiers

struct ImportView: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasImportBatchRepository & HasImportProviders & HasMerchantRepository & HasPreferences & HasRuleRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionRepository & HasUndoService & HasUserDefaults

    @State private var model: ImportModel
    @State private var showsFileImporter = false
    @State private var isDropTarget = false
    @State private var showsNewAccount = false
    @State private var rollbackBatchID: UUID?
    /// Ein item-basiertes Sheet statt mehrerer `isPresented`-Sheets
    /// (AGENTS: Ghost-Sheets).
    @State private var activeSheet: ImportSheet?

    private enum ImportSheet: Identifiable {
        case rowIssues(batchID: UUID, subtitle: String)
        case columns(ImportColumns)
        case transactions([Transaction], title: String, change: String)

        var id: String {
            switch self {
            case .columns(let choice): "columns-\(choice.id)"
            case .transactions: "transactions"
            case .rowIssues(let batchID, _): "rowIssues-\(batchID.uuidString)"
            }
        }
    }
    @State private var showsAllIssues = false
    /// „Letzte Imports" zeigt zunächst nur die neuesten Einträge.
    @State private var showsAllBatches = false
    private static let collapsedBatchCount = 5

    @State private var newAccountName = ""
    @Environment(PrivacyPresentationState.self) private var privacyState

    /// Datei, mit der der Import beginnt (aufs Fenster oder Dock gezogen).
    private let initialFile: URL?
    @State private var preparedInitialFile = false

    init(dependencies: Dependencies, initialFile: URL? = nil) {
        _model = State(initialValue: ImportModel(dependencies: dependencies))
        self.initialFile = initialFile
    }

    var body: some View {
        Form {
            switch model.phase {
            case .idle, .completed, .failed:
                // Nach dem Speichern ist das Ergebnis wichtiger als die
                // Auswahl der nächsten Datei.
                resultSection
                accountSection
                fileSection
                historySection
                hintSection
            case .choosingColumns:
                accountSection
                fileSection
            case .needsAccount, .preparing, .savingAccount, .committing, .reviewing:
                fileSection
            case .rollingBack:
                fileSection
                historySection
            }
        }
        .financeFormStyle()
        .loadingLine(while: model.phase.showsLoadingLine)
        // Spürbares Ende eines Imports: Erfolg oder Fehler.
        .sensoryFeedback(trigger: model.phase) { _, phase in
            switch phase {
            case .completed: .success
            case .failed: .error
            default: nil
            }
        }
        .navigationTitle("Import")
        .accessibilityIdentifier("screen-ready-import")
        // Datei aus dem Finder hineinziehen statt über den Dialog wählen.
        .dropDestination(for: URL.self) { urls, _ in
            guard model.canPickFile, urls.count == 1,
                  let url = urls.first, ImportFileInbox.isImportFile(url) else { return false }
            Task { await model.prepareFile(at: url) }
            return true
        } isTargeted: { hovering in
            isDropTarget = hovering
        }
        .fileImporter(
            isPresented: $showsFileImporter,
            allowedContentTypes: Self.supportedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else {
                    model.fileSelectionFailed()
                    return
                }
                Task { await model.prepareFile(at: url) }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { model.fileSelectionFailed() }
            }
        }
        .alert(
            "Import rückgängig machen?",
            isPresented: Binding(
                get: { rollbackBatchID != nil },
                set: { if !$0 { rollbackBatchID = nil } }
            )
        ) {
            Button("Rückgängig machen", role: .destructive) {
                guard let batchID = rollbackBatchID else { return }
                rollbackBatchID = nil
                Task { await model.rollback(batchID: batchID) }
            }
            Button("Abbrechen", role: .cancel) {
                rollbackBatchID = nil
            }
        } message: {
            Text("Neu importierte Transaktionen werden gelöscht, durch diesen Import aktualisierte auf ihren vorherigen Stand zurückgesetzt.")
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .columns(let choice):
                ImportColumnSheet(selection: choice) { selection in
                    Task { await model.applyColumns(selection) }
                }
            case .transactions(let transactions, let title, let change):
                ImportPreviewList(transactions: transactions, title: title) { txn in
                    previewRow(txn, change: change)
                }
            case .rowIssues(let batchID, let subtitle):
                ImportBatchIssuesSheet(batchID: batchID, subtitle: subtitle, model: model)
            }
        }
        .onDisappear { model.cancelPreparation() }
        .task {
            await model.loadAccounts()
            await model.loadHistory()
            // Erst nach den Konten: Die Vorschau braucht das Zielkonto.
            if let initialFile, !preparedInitialFile {
                preparedInitialFile = true
                await model.prepareFile(at: initialFile)
            }
        }
    }

    static let supportedContentTypes: [UTType] = {
        var types: [UTType] = [.commaSeparatedText, .text, .pdf]
        if let xlsx = UTType(filenameExtension: "xlsx") {
            types.append(xlsx)
        }
        return types
    }()

    @ViewBuilder
    private var accountSection: some View {
        if !model.accounts.isEmpty {
            Section {
                Picker("Zielkonto", selection: Binding(
                    get: { model.selectedAccountID ?? model.accounts.first?.id },
                    set: { model.selectTargetAccount($0) }
                )) {
                    ForEach(model.accounts) { account in
                        ColorMenuLabel(title: accountTitle(account), token: model.accountColors[account.id]).tag(Optional(account.id))
                    }
                }
                .accessibilityLabel("Zielkonto für den Import wählen")
                .accessibilityIdentifier("import-target-account")
                .disabled(!model.canChangeTargetAccount)
                DisclosureGroup("Neues Konto", isExpanded: $showsNewAccount) {
                    newAccountRow(buttonTitle: "Konto anlegen") { name in
                        if await model.createAccount(named: name) { showsNewAccount = false }
                    }
                }
            }
            .untitledSection()
        }
    }

    private func accountTitle(_ account: Account) -> String {
        [account.name, account.hasExternalIdentifier ? account.presentationIdentifier : nil, account.currency.rawValue]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func accountValue(_ title: String, id: UUID) -> some View {
        HStack(spacing: AppSpacing.s) {
            ColorDot(token: model.accountColors[id])
            Text(title).multilineTextAlignment(.trailing)
        }
    }

    @ViewBuilder
    private func reviewTarget(_ target: UUID) -> some View {
        let account = model.accounts.first { $0.id == target }
        let title = account.map(accountTitle) ?? String(localized: "Konto nicht verfügbar")
        if model.accounts.count > 1 {
            Menu {
                ForEach(model.accounts) { option in
                    Toggle(isOn: Binding(
                        get: { option.id == target },
                        set: { _ in Task { await model.changePreviewTarget(to: option.id) } }
                    )) {
                        ColorMenuLabel(title: accountTitle(option), token: model.accountColors[option.id])
                    }
                }
            } label: {
                LabeledContent("Zielkonto") { accountValue(title, id: target) }
            }
            .accessibilityLabel("Zielkonto ändern")
            .accessibilityValue(title)
            .accessibilityHint("Berechnet die Vorschau für das gewählte Konto neu.")
            .accessibilityIdentifier("import-change-target")
        } else {
            LabeledContent("Zielkonto") { accountValue(title, id: target) }
        }
    }

    /// Neues Zielkonto direkt beim Import anlegen (z. B. für eine Bank, die
    /// noch kein Konto in der App hat).
    private func newAccountRow(buttonTitle: LocalizedStringKey, create: @escaping (String) async -> Void) -> some View {
        ImportActionRow {
            TextField("Neues Konto", text: $newAccountName, prompt: Text("Name, z. B. deiner Bank"))
                .accessibilityLabel("Name des neuen Kontos")
                .onSubmit { submitNewAccount(create) }
            Button(buttonTitle) { submitNewAccount(create) }
                .disabled(newAccountName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func submitNewAccount(_ create: @escaping (String) async -> Void) {
        let name = newAccountName
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        newAccountName = ""
        Task { await create(name) }
    }

    @ViewBuilder
    private var fileSection: some View {
        Section {
            switch model.phase {
            case .idle:
                filePicker

            case .preparing(let progress):
                ImportProgressRow(progress: progress, cancel: model.cancelPreparation)
            case .savingAccount:
                ImportBusyRow("Konto wird gespeichert …")
            case .committing:
                ImportBusyRow("Änderungen werden gespeichert …")
            case .rollingBack:
                ImportBusyRow("Import wird rückgängig gemacht …")

            case .choosingColumns:
                Text("Mehrere Spalten kommen infrage. Wähle die passenden Spalten für die Vorschau.")
                    .foregroundStyle(.secondary)
                chooseColumnsButton
                Button("Andere Datei") { model.reset() }

            case .reviewing(let fileName, let providerName):
                reviewContent(fileName: fileName, providerName: providerName)

            case .needsAccount:
                Text("Für diese Datei gibt es noch kein Konto. Lege eines an, dann geht der Import weiter.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                newAccountRow(buttonTitle: "Konto anlegen und fortfahren") { name in
                    await model.createAccountAndContinue(named: name)
                }
                Button("Abbrechen") {
                    model.reset()
                }

            default:
                selectFileButton(title: "Neue Datei auswählen …")
            }
        } header: {
            switch model.phase {
            case .reviewing: Text("Vorschau")
            case .needsAccount: Text("Zielkonto")
            case .idle, .preparing, .committing, .choosingColumns: Text("Kontoauszug")
            case .savingAccount: Text("Zielkonto")
            case .rollingBack: EmptyView()
            case .completed, .failed: EmptyView()
            }
        }
    }

    private var filePicker: some View {
        VStack(alignment: .leading, spacing: AppSpacing.m) {
            #if os(macOS)
            HStack(spacing: AppSpacing.m) {
                Image(systemName: "doc.badge.arrow.up")
                    .font(.title)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: AppSpacing.xs) {
                    Text("Datei hierher ziehen").font(.headline)
                    Text("CSV, Excel oder PDF").font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                selectFileButton(title: "Datei auswählen …").primaryActionStyle()
                    .keyboardShortcut("i", modifiers: [.command])
            }
            .padding(AppSpacing.m)
            .background(Color.accentColor.opacity(isDropTarget ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isDropTarget ? Color.accentColor : Color.secondary.opacity(0.45),
                                  style: StrokeStyle(lineWidth: isDropTarget ? 2 : 1, dash: [5, 4]))
            }
            #else
            selectFileButton(title: "Datei auswählen …").primaryActionStyle()
                .keyboardShortcut("i", modifiers: [.command])
            Text("CSV, Excel oder PDF").font(.subheadline).foregroundStyle(.secondary)
            #endif
            Label("Die Datei wird auf diesem Gerät gelesen. Du prüfst die Vorschau vor dem Speichern.",
                  systemImage: "lock")
                .font(AppTypography.sectionSubtitle)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, AppSpacing.s)
    }

    private func selectFileButton(title: LocalizedStringKey) -> some View {
        Button {
            showsFileImporter = true
        } label: {
            Label(title, systemImage: "folder.badge.plus")
        }
        .accessibilityIdentifier("import-choose-file")
        .accessibilityHint("CSV, Excel oder PDF")
        .disabled(model.isRollingBack)
    }

    private var chooseColumnsButton: some View {
        Button {
            if let selection = model.columnSelection { activeSheet = .columns(selection) }
        } label: {
            Label("Spalten zuordnen", systemImage: "tablecells")
        }
        .accessibilityIdentifier("import-choose-columns")
    }

    @ViewBuilder
    private func reviewContent(fileName: String?, providerName: String) -> some View {
        if let prepared = model.preparedImport {
            if let fileName {
                Label(fileName, systemImage: "doc.text")
                    .font(.headline)
                    .lineLimit(2).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            reviewTarget(prepared.targetAccountID)
            ImportPreviewCounts(prepared: prepared)
            if prepared.inferredDirection {
                Label("Eingänge und Ausgänge wurden mit den laufenden Salden und der Kontoübersicht abgeglichen.", systemImage: "checkmark.shield")
                    .font(.callout)
            }
            if prepared.reviewTextLayout {
                Label("Buchungstag und Wertstellung wurden aus dem Text getrennt. Bitte prüfe Datum und Beträge.", systemImage: "doc.text.magnifyingglass")
                    .font(.callout).foregroundStyle(AppPalette.warning)
            }
            if !prepared.pages.isEmpty {
                ImportPageReview(pages: prepared.pages)
            }
            if let mapping = prepared.mapping {
                DisclosureGroup("Erkannte Spalten") {
                    LabeledContent("Datum", value: mapping.dateColumn)
                    if let debit = mapping.debitColumn { LabeledContent("Soll", value: debit) }
                    if let credit = mapping.creditColumn { LabeledContent("Haben", value: credit) }
                    if !mapping.amountColumn.isEmpty {
                        LabeledContent("Betrag", value: mapping.amountColumn)
                    }
                    if let column = mapping.currencyColumn { LabeledContent("Währung", value: column) }
                    if let column = mapping.statusColumn { LabeledContent("Status", value: column) }
                    if let column = mapping.descriptionColumn { LabeledContent("Beschreibung", value: column) }
                    chooseColumnsButton
                }
            }

            if prepared.usedSavedFormat {
                Button("Gespeichertes Datums- und Zahlenformat ändern") { Task { await model.resetFormatChoices() } }
                    .accessibilityIdentifier("import-reset-format")
            }
            if let example = prepared.ambiguousDateExample {
                ImportDateQuestion(example: example) { monthFirst in
                    Task { await model.applyDateOrder(monthFirst: monthFirst) }
                }
            }
            ForEach(prepared.reconciliation) { check in StatementTotalsView(check: check) }
            if prepared.resolvedPendingCount > 0 {
                LabeledContent("Vormerkungen zusammengeführt", value: "\(prepared.resolvedPendingCount)")
            }
            if prepared.isExactFileReplay {
                Label(
                    ImportDedupNotices.fileReplayDetail,
                    systemImage: "exclamationmark.triangle"
                )
                .font(.callout)
                .foregroundStyle(AppPalette.warning)
                .accessibilityLabel(ImportDedupNotices.fileAlreadyImported)
            }

            if let fileCurrency = prepared.foreignFileCurrency,
               let account = model.accounts.first(where: { $0.id == prepared.targetAccountID }) {
                VStack(alignment: .leading, spacing: AppSpacing.s) {
                    InlineNotice(
                        message: prepared.targetAccountIsEmpty
                            ? String(localized: "Die Transaktionen dieser Datei sind in \(fileCurrency.rawValue), das Konto „\(account.name)“ führt \(account.currency.rawValue). Stell das Konto vor dem Import auf \(fileCurrency.rawValue) um, sonst zählen sie nicht in seinem Stand.")
                            : String(localized: "Die Transaktionen dieser Datei sind in \(fileCurrency.rawValue), das Konto „\(account.name)“ führt \(account.currency.rawValue). Sie zählen nicht in seinem Stand; Summen rechnen sie zum Tageskurs um. Passt die Datei zu einem anderen Konto?"),
                        tone: .warning
                    )
                    if prepared.targetAccountIsEmpty {
                        Button("Konto auf \(fileCurrency.rawValue) umstellen") {
                            Task { await model.switchTargetAccountCurrency(to: fileCurrency) }
                        }
                        .accessibilityIdentifier("import-switch-account-currency")
                    }
                }
            }

            if prepared.withheldBalance {
                Label("Der Kontostand wird wegen fehlender oder widersprüchlicher Angaben nicht gespeichert.", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(AppPalette.warning)
            }
            if let balance = prepared.reportedBalance {
                Label {
                    let amount = PrivacyAwareMoney.string(balance.amount, privacy: privacyState)
                    let day = AppDateFormatter.day(balance.asOf)
                    Text(prepared.reportedBalanceIsNew
                        ? String(localized: "Kontostand laut Datei: \(amount), Stand \(day)")
                        : String(localized: "Kontostand laut Datei: \(amount), Stand \(day). Ein gleich alter oder neuerer Stand ist schon gespeichert."))
                } icon: {
                    Image(systemName: "banknote")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("import-reported-balance")
            }

            // Rückfrage zu unbekannten Arten vor der Bestätigung, damit sie
            // auch bei langen Dateien nicht unter der Vorschau verschwindet.
            if !prepared.unknownTypes.isEmpty {
                UnknownTypesSection(unknownTypes: prepared.unknownTypes) { choices in
                    Task { await model.applyTypeMeanings(choices) }
                }
                .id(prepared.unknownTypes)
            }

            if prepared.assumedDecimalSeparator != nil, let example = prepared.ambiguousAmountExample {
                DecimalSeparatorQuestion(example: example) { separator in
                    Task { await model.applyDecimalSeparator(separator) }
                }
            }

            if !prepared.crossSourceDuplicates.isEmpty {
                VStack(alignment: .leading, spacing: AppSpacing.s) {
                    Label(
                        prepared.crossSourceDuplicates.count == 1
                            ? String(localized: "1 Transaktion liegt schon aus einer anderen Quelle auf dem Konto und wird übersprungen")
                            : String(localized: "\(prepared.crossSourceDuplicates.count) Transaktionen liegen schon aus einer anderen Quelle auf dem Konto und werden übersprungen"),
                        systemImage: "doc.on.doc"
                    )
                    .font(.subheadline.weight(.medium))

                    DisclosureGroup("Übersprungene Transaktionen anzeigen") {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(prepared.crossSourceDuplicates, id: \.self) { issue in
                                Text(issue.displayMessage)
                                    .font(AppTypography.metadata)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }

                    Button("Trotzdem importieren") {
                        Task { await model.includeCrossSourceDuplicates() }
                    }
                    .accessibilityHint("Importiert auch die Transaktionen, die schon aus einer anderen Quelle vorhanden sind")
                }
                .padding(.vertical, 4)
            }

            if !prepared.crossSourceHints.isEmpty {
                VStack(alignment: .leading, spacing: AppSpacing.s) {
                    Label(
                        "\(prepared.crossSourceHints.count) mögliche doppelte Transaktionen aus anderer Quelle (kein automatischer Abgleich)",
                        systemImage: "arrow.triangle.2.circlepath"
                    )
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppPalette.warning)
                    .accessibilityLabel("Mögliche doppelte Transaktionen aus anderer Quelle zur Prüfung")

                    DisclosureGroup("Betroffene Transaktionen anzeigen") {
                        LazyVStack(alignment: .leading, spacing: AppSpacing.xs) {
                            ForEach(prepared.crossSourceHints, id: \.self) { hint in
                                Text(hint.displayMessage)
                                    .font(AppTypography.metadata)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button("Bereits vorhandene wieder überspringen") {
                        Task { await model.retryLastFile() }
                    }
                    .accessibilityIdentifier("import-skip-existing")
                }
                .padding(.vertical, 4)
            }

            if !prepared.issues.isEmpty {
                VStack(alignment: .leading, spacing: AppSpacing.s) {
                    Label(prepared.issues.count == 1 ? String(localized: "1 Zeile braucht Aufmerksamkeit") : String(localized: "\(prepared.issues.count) Zeilen brauchen Aufmerksamkeit"), systemImage: "exclamationmark.triangle")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppPalette.warning)

                    DisclosureGroup("Alle Zeilenhinweise anzeigen", isExpanded: $showsAllIssues) {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(prepared.issues, id: \.self) { issue in
                                Text(issue.displayMessage)
                                    .font(AppTypography.metadata)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            if !prepared.transactions.isEmpty || !prepared.updates.isEmpty { previewTable(prepared) }
            if prepared.needsReview && prepared.hasChanges {
                Toggle("Ich habe die markierten Angaben mit dem Original verglichen.", isOn: Binding(
                    get: { prepared.reviewConfirmed }, set: model.confirmReview
                ))
                .accessibilityIdentifier("import-review-confirmed")
            }
            if prepared.hasChanges {
                confirmationActions(prepared)
            } else {
                if prepared.failedCount == 0 && !prepared.requiresFormatChoice {
                    Label("Keine neuen Transaktionen für dieses Konto", systemImage: "checkmark.circle")
                        .font(.callout.weight(.medium))
                }
                selectFileButton(title: "Andere Datei")
                    .secondaryActionStyle()
            }
        }
    }

    private func confirmationActions(_ prepared: PreparedImport) -> some View {
        ImportActionRow {
            Button {
                Task { await model.confirmImport() }
            } label: {
                if prepared.transactions.isEmpty, prepared.updates.isEmpty, prepared.reportedBalanceIsNew {
                    Label("Kontostand übernehmen", systemImage: "checkmark.circle.fill")
                } else if prepared.transactions.count + prepared.updates.count == 1 {
                    Label("1 Änderung übernehmen", systemImage: "checkmark.circle.fill")
                } else {
                    Label(
                        "\(prepared.transactions.count + prepared.updates.count) Änderungen übernehmen",
                        systemImage: "checkmark.circle.fill"
                    )
                }
            }
            .primaryActionStyle()
            .disabled(!prepared.hasChanges || !prepared.canCommit)
            .accessibilityIdentifier("import-confirm")
            .accessibilityLabel(
                "Import bestätigen: \(prepared.transactions.count) neue Transaktionen und \(prepared.updates.count) Aktualisierungen"
            )

            if prepared.reportedBalanceIsNew, !(prepared.transactions.isEmpty && prepared.updates.isEmpty) {
                Button("Nur Kontostand übernehmen") {
                    Task { await model.confirmBalanceOnly() }
                }
                .secondaryActionStyle()
                .disabled(!prepared.canCommit)
                .accessibilityIdentifier("import-confirm-balance")
                .help(String(localized: "Übernimmt den Kontostand aus der Datei, ohne ihre Transaktionen zu importieren."))
            }

            selectFileButton(title: "Andere Datei")
                .secondaryActionStyle()
        }
    }

    @ViewBuilder
    private func previewTable(_ prepared: PreparedImport) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if !prepared.transactions.isEmpty {
                previewRows(
                    model.previewTransactions,
                    title: String(localized: "Neue Transaktionen"),
                    changeDescription: String(localized: "Wird neu importiert")
                )
            }

            if !prepared.updates.isEmpty {
                previewRows(
                    model.previewUpdates,
                    title: String(localized: "Aktualisierungen"),
                    changeDescription: String(localized: "Wird aktualisiert")
                )
            }
        }
        .padding(.vertical, 6)
    }

    /// Datum, Art (außer bei gewöhnlichen Käufen und Unbekanntem) und was
    /// mit der Zeile passiert: So sieht man, als was eine Buchung zählt.
    private func previewSubtitle(_ txn: Transaction, changeDescription: String) -> String {
        var parts = [AppDateFormatter.day(txn.displayDate)]
        if txn.kind != .purchase && txn.kind != .unknown {
            parts.append(txn.kind.displayName)
        }
        if txn.status != .booked || model.previewUpdateNotes[txn.id] != nil { parts.append(txn.status.displayName) }
        parts.append(model.previewUpdateNotes[txn.id] ?? changeDescription)
        return parts.joined(separator: " · ")
    }

    private func previewRows(
        _ transactions: [Transaction],
        title: String,
        changeDescription: String
    ) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            Text("\(title) (\(transactions.count))")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            ForEach(transactions.prefix(3)) { txn in
                previewRow(txn, change: changeDescription)
                Divider()
            }
            if transactions.count > 3 {
                Button("Alle \(transactions.count) Transaktionen prüfen") {
                    activeSheet = .transactions(transactions, title: title, change: changeDescription)
                }
                .accessibilityIdentifier("import-preview-all")
            }
        }
    }

    private func previewRow(_ txn: Transaction, change: String) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(ImportPreviewPresentation.title(for: txn)).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: AppSpacing.s)
                    MoneyText(money: txn.amount, signed: true).fixedSize()
                }
                VStack(alignment: .leading) {
                    Text(ImportPreviewPresentation.title(for: txn))
                        .fixedSize(horizontal: false, vertical: true)
                    MoneyText(money: txn.amount, signed: true)
                }
            }
            .font(.callout)
            if let value = txn.originalAmount, let currency = txn.originalCurrency {
                LabeledContent("Originalbetrag") { MoneyText(money: Money(amount: value, currency: currency)) }
                    .font(AppTypography.metadata)
            }
            if let cashback = txn.cashbackAmount, let currency = txn.cashbackCurrency {
                LabeledContent("Cashback") { MoneyText(money: Money(amount: cashback, currency: currency), signed: true) }
                    .font(AppTypography.metadata)
            }
            Text(previewSubtitle(txn, changeDescription: change))
                .font(AppTypography.metadata).foregroundStyle(.secondary)
        }
        .padding(.vertical, AppSpacing.xs)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var resultSection: some View {
        switch model.phase {
        case .completed(let result):
            Section("Ergebnis") {
                if let balance = result.savedBalance {
                    LabeledContent(
                        "Kontostand übernommen",
                        value: "\(PrivacyAwareMoney.string(balance.amount, privacy: privacyState)) · \(AppDateFormatter.day(balance.asOf))"
                    )
                }
                if let account = model.lastCompletedAccount {
                    LabeledContent("Konto") { accountValue(account.name, id: account.id) }
                }
                if let earliest = result.earliestTransactionDate, let latest = result.latestTransactionDate {
                    let rangeText = Calendar.current.isDate(earliest, inSameDayAs: latest)
                        ? AppDateFormatter.day(earliest)
                        : "\(AppDateFormatter.day(earliest)) – \(AppDateFormatter.day(latest))"
                    LabeledContent("Zeitraum", value: rangeText)
                }
                LabeledContent("Datensätze", value: "\(result.totalRows)")
                LabeledContent("Importiert", value: "\(result.importedCount)")
                if result.updatedCount > 0 {
                    LabeledContent("Aktualisiert", value: "\(result.updatedCount)")
                }
                if result.resolvedPendingCount > 0 {
                    LabeledContent("Vormerkungen zusammengeführt", value: "\(result.resolvedPendingCount)")
                }
                // Konsistent mit ImportResult.summaryMessage (#5).
                LabeledContent(ImportResult.duplicateLabel, value: "\(result.duplicateCount)")
                if result.failedCount > 0 {
                    LabeledContent("Fehlgeschlagen", value: "\(result.failedCount)")
                }
                if result.crossSourceDuplicateCount > 0 {
                    LabeledContent("Bereits vorhanden (andere Quelle)", value: "\(result.crossSourceDuplicateCount)")
                }
                if result.crossSourceHintCount > 0 {
                    LabeledContent("Prüfhinweise (andere Quelle)", value: "\(result.crossSourceHintCount)")
                }
                if result.isExactFileReplay {
                    Label(
                        ImportDedupNotices.fileAlreadyImported,
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.callout)
                    .foregroundStyle(AppPalette.warning)
                    .accessibilityLabel(ImportDedupNotices.fileAlreadyImported)
                }

                if !model.lastCommittedIssues.isEmpty {
                    Label(model.lastCommittedIssueCount == 1 ? String(localized: "1 Zeile braucht Aufmerksamkeit") : String(localized: "\(model.lastCommittedIssueCount) Zeilen brauchen Aufmerksamkeit"), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(AppPalette.warning)
                    DisclosureGroup("Alle Zeilenhinweise anzeigen", isExpanded: $showsAllIssues) {
                        ForEach(model.lastCommittedIssues, id: \.self) { issue in
                            Text(issue.displayMessage)
                                .font(AppTypography.metadata)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button("Zeilenhinweise ausblenden") { model.dismissCommittedIssues() }
                }
                if let batchID = model.lastCompletedBatchID {
                    Button(role: .destructive) {
                        rollbackBatchID = batchID
                    } label: {
                        Label("Diesen Import rückgängig machen", systemImage: "arrow.uturn.backward.circle")
                    }
                    .disabled(model.isRollingBack)
                    .accessibilityLabel("Zuletzt importierte Transaktionen wieder löschen")
                }
            }
        case .failed(let message):
            Section {
                Text(message)
                    .foregroundStyle(AppPalette.critical)
                if model.columnSelection != nil { chooseColumnsButton }
                if model.canRetryLastFile {
                    Button("Erneut versuchen") { Task { await model.retryLastFile() } }
                        .accessibilityLabel("Dieselbe Datei erneut vorbereiten")
                }
            }
            .untitledSection()
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var historySection: some View {
        if let message = model.historyLoadState.failureMessage {
            Section("Letzte Imports") {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(AppPalette.warning)
                    .accessibilityIdentifier("import-history-error")
            }
        }
        if !model.recentBatches.isEmpty {
            Section("Letzte Imports") {
                ForEach(showsAllBatches ? model.recentBatches : Array(model.recentBatches.prefix(Self.collapsedBatchCount))) { batch in
                    historyRow(batch)
                }
                if model.recentBatches.count > Self.collapsedBatchCount {
                    Button(showsAllBatches
                        ? String(localized: "Nur die neuesten anzeigen")
                        : String(localized: "Alle \(model.recentBatches.count) Imports anzeigen")) {
                        showsAllBatches.toggle()
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("import-history-toggle")
                }
            }
        }
    }

    private func historyRow(_ batch: ImportBatch) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                let source = model.displayName(forProviderIdentifier: batch.providerIdentifier)
                Text(batch.fileName ?? source)
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
                    .truncationMode(.middle)
                Text([AppDateFormatter.day(batch.completedAt), batch.fileName == nil ? nil : source]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(AppTypography.metadata.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(summaryLine(for: batch))
                    .font(AppTypography.sectionSubtitle)
                    .foregroundStyle(batch.failedCount > 0 ? AppPalette.warning : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if batch.failedCount > 0 {
                    Button {
                        activeSheet = .rowIssues(batchID: batch.id, subtitle: issuesSubtitle(for: batch))
                    } label: {
                        Label("Fehler ansehen", systemImage: "list.bullet.rectangle")
                            .font(.callout)
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Gründe der fehlgeschlagenen Zeilen dieses Imports anzeigen")
                    .accessibilityValue(issuesSubtitle(for: batch))
                    .accessibilityIdentifier("import-history-issues")
                }
            }

            Spacer()

            Button(role: .destructive) {
                rollbackBatchID = batch.id
            } label: {
                Image(systemName: "arrow.uturn.backward.circle")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(model.isRollingBack)
            .accessibilityLabel("Diesen Import rückgängig machen")
            .accessibilityValue(issuesSubtitle(for: batch))
            .help("Diesen Import rückgängig machen")
        }
        .padding(.vertical, 2)
    }

    private func issuesSubtitle(for batch: ImportBatch) -> String {
        [
            model.displayName(forProviderIdentifier: batch.providerIdentifier),
            AppDateFormatter.day(batch.completedAt),
            batch.fileName,
        ]
        .compactMap { $0 }
        .joined(separator: " · ")
    }

    private func summaryLine(for batch: ImportBatch) -> String {
        var parts = [String(localized: "\(batch.importedCount) importiert")]
        if batch.updatedCount > 0 { parts.append(String(localized: "\(batch.updatedCount) aktualisiert")) }
        if batch.duplicateCount > 0 { parts.append(String(localized: "\(batch.duplicateCount) Duplikate")) }
        if batch.failedCount > 0 { parts.append(String(localized: "\(batch.failedCount) Fehler")) }
        return parts.joined(separator: " · ")
    }

    private var hintSection: some View {
        Section {
            DisclosureGroup("Unterstützte Formate") {
                Text("CSV, Excel und PDF mit Buchungsdatum und Betrag oder getrennten Soll- und Haben-Spalten. Scans werden lokal erkannt. Prüfe die Vorschau vor dem Speichern.")
                    .font(AppTypography.sectionSubtitle)
                    .foregroundStyle(.secondary)
                Text("Erkannte Duplikate werden übersprungen. Prüfe bei Überschneidungen mit einem Bankabruf auch die Hinweise zu möglichen doppelten Transaktionen.")
                    .font(AppTypography.sectionSubtitle)
                    .foregroundStyle(.secondary)
            }
        }
        .untitledSection()
    }
}

/// Die Datei verrät nicht, ob ein Betrag wie „1.000" tausend oder eins
/// heißt. Der Import wartet auf die Antwort, die App merkt sie sich für das
/// Konto. Gefragt wird mit einem Betrag aus der Datei selbst und beide
/// Lesarten stehen ausgeschrieben da („zweitausendfünfhundert" / „zwei
/// Komma fünf"), weil Ziffern hier gerade das Mehrdeutige sind.
struct DecimalSeparatorQuestion: View {
    let example: String
    let apply: (Character) -> Void
    @Environment(PrivacyPresentationState.self) private var privacy

    var body: some View {
        let readings = ImportNumberChoice.readings(of: example)
        let shown = privacy.hidesAmounts ? (example.contains(",") ? "•,•••" : "•.•••") : example
        VStack(alignment: .leading, spacing: AppSpacing.s) {
            Label("Wie ist der Betrag „\(shown)“ gemeint?", systemImage: "questionmark.circle")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppPalette.warning)
            Text("Die Auswahl gilt für dieses Konto und Tabellenformat.")
                .font(AppTypography.metadata)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: AppSpacing.s) {
                Button(privacy.hidesAmounts ? String(localized: "Tausendertrennzeichen") : readings.asThousands.text) { apply(readings.asThousands.decimalSeparator) }
                    .accessibilityIdentifier("import-decimal-thousands")
                Button(privacy.hidesAmounts ? String(localized: "Dezimaltrennzeichen") : readings.asDecimal.text) { apply(readings.asDecimal.decimalSeparator) }
                    .accessibilityIdentifier("import-decimal-fraction")
            }
        }
        .padding(.vertical, AppSpacing.xs)
        .accessibilityElement(children: .contain)
    }
}

/// Buchungsarten, die die App nicht kennt: einmal zuordnen, die App merkt
/// sich das für das Konto.
private struct UnknownTypesSection: View {
    let unknownTypes: [UnknownTransactionType]
    let apply: ([String: TransactionTypeMeaning]) -> Void

    @State private var choices: [String: TransactionTypeMeaning] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.s) {
            Label(
                unknownTypes.count == 1
                    ? String(localized: "1 Buchungsart ist unbekannt")
                    : String(localized: "\(unknownTypes.count) Buchungsarten sind unbekannt"),
                systemImage: "questionmark.circle"
            )
            .font(.subheadline.weight(.medium))
            .foregroundStyle(AppPalette.warning)

            Text("Bis du sie zuordnest, zählen Abgänge als Ausgabe und Zugänge als Einnahme. Die Zuordnung gilt für künftige Importe in dieses Konto.")
                .font(AppTypography.metadata)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(unknownTypes) { type in
                Picker(selection: binding(for: type.key)) {
                    Text("Nach Vorzeichen").tag(TransactionTypeMeaning?.none)
                    ForEach(TransactionTypeMeaning.allCases) { meaning in
                        Text(meaning.displayName).tag(TransactionTypeMeaning?.some(meaning))
                    }
                } label: {
                    Text("„\(type.label)“ (\(type.count)×)")
                }
                .accessibilityLabel("Buchungsart \(type.label) zuordnen")
            }

            Button("Zuordnung übernehmen") {
                apply(choices)
            }
            .disabled(choices.isEmpty)
        }
        .padding(.vertical, 4)
    }

    private func binding(for key: String) -> Binding<TransactionTypeMeaning?> {
        Binding(
            get: { choices[key] },
            set: { choices[key] = $0 }
        )
    }
}

