import SwiftUI
import UniformTypeIdentifiers

struct ImportView: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasImportBatchRepository & HasImportProviders & HasMerchantRepository & HasPreferences & HasRuleRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionRepository & HasUndoService & HasUserDefaults

    @State private var model: ImportModel
    @State private var showsFileImporter = false
    @State private var rollbackBatchID: UUID?
    /// Ein item-basiertes Sheet statt mehrerer `isPresented`-Sheets
    /// (AGENTS: Ghost-Sheets).
    @State private var activeSheet: ImportSheet?

    private enum ImportSheet: Identifiable {
        case rowIssues(batchID: UUID, subtitle: String)

        var id: String {
            switch self {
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
            accountSection
            fileSection
            resultSection
            historySection
            hintSection
        }
        .financeFormStyle()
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
            guard let url = urls.first(where: ImportFileInbox.isImportFile) else { return false }
            Task { await model.prepareFile(at: url) }
            return true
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
            case .failure:
                model.fileSelectionFailed()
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
            case .rowIssues(let batchID, let subtitle):
                ImportBatchIssuesSheet(batchID: batchID, subtitle: subtitle, model: model)
            }
        }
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

    private static let supportedContentTypes: [UTType] = {
        var types: [UTType] = [.commaSeparatedText, .text, .pdf]
        if let xlsx = UTType(filenameExtension: "xlsx") {
            types.append(xlsx)
        }
        return types
    }()

    private var accountSection: some View {
        Section("Ziel-Konto") {
            Picker("Konto", selection: Binding(
                get: { model.selectedAccountID ?? model.accounts.first?.id },
                set: { model.selectTargetAccount($0) }
            )) {
                ForEach(model.accounts) { account in
                    Text(account.hasExternalIdentifier ? "\(account.name) · \(account.presentationIdentifier)" : account.name)
                        .tag(Optional(account.id))
                }
            }
            .accessibilityLabel("Zielkonto für den Import wählen")
            .disabled(!model.canChangeTargetAccount)
            if model.canChangeTargetAccount, model.phase != .needsAccount(suggestedName: "") {
                newAccountRow(buttonTitle: "Konto anlegen") { name in
                    await model.createAccount(named: name)
                }
            }
        }
    }

    /// Neues Zielkonto direkt beim Import anlegen (z. B. für eine Bank, die
    /// noch kein Konto in der App hat).
    private func newAccountRow(buttonTitle: LocalizedStringKey, create: @escaping (String) async -> Void) -> some View {
        HStack(spacing: AppSpacing.s) {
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
        Section("Datei") {
            switch model.phase {
            case .idle:
                selectFileButton(title: "CSV, Excel oder PDF auswählen…")
                    .keyboardShortcut("i", modifiers: [.command])

            case .running:
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Import läuft…")
                }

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
                selectFileButton(title: "Neue Datei auswählen…")
            }
        }
    }

    private func selectFileButton(title: LocalizedStringKey) -> some View {
        Button {
            showsFileImporter = true
        } label: {
            Label(title, systemImage: "folder.badge.plus")
        }
    }

    @ViewBuilder
    private func reviewContent(fileName: String?, providerName: String) -> some View {
        if let prepared = model.preparedImport {
            LabeledContent("Datei", value: fileName ?? "–")
            LabeledContent("Importziel", value: model.preparedTargetAccountName ?? String(localized: "Konto nicht verfügbar"))
            LabeledContent("Zeilen in der Datei", value: "\(prepared.totalRows)")
            LabeledContent("Neue Transaktionen", value: "\(prepared.transactions.count)")
            if !prepared.updates.isEmpty {
                LabeledContent("Pending → Gebucht", value: "\(prepared.updates.count)")
            }
            // Konsistent mit ImportResult.summaryMessage (#5): identisches Label.
            LabeledContent(ImportResult.duplicateLabel, value: "\(prepared.duplicateCount)")
            if !prepared.crossSourceDuplicates.isEmpty {
                LabeledContent("Bereits vorhanden (andere Quelle)", value: "\(prepared.crossSourceDuplicates.count)")
            }
            if prepared.failedCount > 0 {
                LabeledContent("Nicht importierbare Zeilen", value: "\(prepared.failedCount)")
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

            if prepared.assumedDecimalSeparator != nil {
                DecimalSeparatorQuestion(example: prepared.ambiguousAmountExample ?? "1.000") { separator in
                    Task { await model.applyDecimalSeparator(separator) }
                }
            }

            // Die Bestätigung steht direkt unter der Zusammenfassung; unter der
            // Vorschau lag sie außerhalb des sichtbaren Bereichs. Auf dem
            // iPhone rutschen die Nebenaktionen unter die Bestätigung.
            ActionRow {
                Button {
                    Task { await model.confirmImport() }
                } label: {
                    if prepared.transactions.isEmpty, prepared.updates.isEmpty, prepared.reportedBalanceIsNew {
                        Label("Kontostand übernehmen", systemImage: "checkmark.circle.fill")
                    } else {
                        Label(
                            "\(prepared.transactions.count + prepared.updates.count) Änderungen übernehmen",
                            systemImage: "checkmark.circle.fill"
                        )
                    }
                }
                .primaryActionStyle()
                .disabled(!prepared.hasChanges || prepared.assumedDecimalSeparator != nil)
                .accessibilityLabel(
                    "Import bestätigen: \(prepared.transactions.count) neue Transaktionen und \(prepared.updates.count) Aktualisierungen"
                )

                if prepared.reportedBalanceIsNew, !(prepared.transactions.isEmpty && prepared.updates.isEmpty) {
                    Button("Nur Kontostand übernehmen") {
                        Task { await model.confirmBalanceOnly() }
                    }
                    .secondaryActionStyle()
                    .help(String(localized: "Übernimmt den Kontostand aus der Datei, ohne ihre Transaktionen zu importieren."))
                }

                Button("Andere Datei") {
                    model.reset()
                }
                .secondaryActionStyle()
            }

            previewTable(prepared)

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
                                    .font(.caption)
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
                        "\(prepared.crossSourceHints.count) mögliche Doppelbuchungen aus anderer Quelle (kein automatischer Abgleich)",
                        systemImage: "arrow.triangle.2.circlepath"
                    )
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppPalette.warning)
                    .accessibilityLabel("Mögliche Doppelbuchungen aus anderer Quelle zur Prüfung")

                    ForEach(prepared.crossSourceHints, id: \.self) { hint in
                        Text(hint.displayMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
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
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }

        }
    }

    @ViewBuilder
    private func previewTable(_ prepared: PreparedImport) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Vorschau")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)

            if !prepared.transactions.isEmpty {
                previewRows(
                    prepared.transactions,
                    title: String(localized: "Neue Transaktionen"),
                    changeDescription: String(localized: "Wird neu importiert")
                )
            }

            if !prepared.updates.isEmpty {
                previewRows(
                    prepared.updates,
                    title: String(localized: "Aktualisierungen"),
                    changeDescription: String(localized: "Pending wird als gebucht aktualisiert")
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
        parts.append(changeDescription)
        return parts.joined(separator: " · ")
    }

    private func previewRows(
        _ transactions: [Transaction],
        title: String,
        changeDescription: String
    ) -> some View {
        let sorted = transactions.sorted { $0.displayDate > $1.displayDate }
        return VStack(alignment: .leading, spacing: 3) {
            Text("\(title) (\(transactions.count))")
                .font(.caption.weight(.semibold))
            ForEach(sorted.prefix(50)) { txn in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(txn.effectiveMerchantName)
                            .lineLimit(1)
                        Text(previewSubtitle(txn, changeDescription: changeDescription))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: AppSpacing.s)
                    if let cashback = txn.cashbackAmount, let currency = txn.cashbackCurrency {
                        Text("+\(PrivacyAwareMoney.string(Money(amount: cashback, currency: currency), privacy: privacyState))")
                            .font(.caption2)
                            .foregroundStyle(AppPalette.positive)
                    }
                    MoneyText(money: txn.amount, signed: true)
                        .font(.callout)
                }
                .padding(.vertical, 3)
                .accessibilityElement(children: .combine)
                Divider()
            }
            if transactions.count > 50 {
                Text("… und \(transactions.count - 50) weitere")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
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
                if let accountName = model.lastCompletedAccountName {
                    LabeledContent("Konto", value: accountName)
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
                    LabeledContent("Aktualisiert (Pending→Booked)", value: "\(result.updatedCount)")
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
                                .font(.caption)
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
                if model.canRetryLastFile {
                    Button("Erneut versuchen") { Task { await model.retryLastFile() } }
                        .accessibilityLabel("Dieselbe Datei erneut vorbereiten")
                }
            }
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
            VStack(alignment: .leading, spacing: 2) {
                Text(AppDateFormatter.day(batch.completedAt))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(model.displayName(forProviderIdentifier: batch.providerIdentifier))
                    .font(.callout.weight(.medium))
                if let fileName = batch.fileName {
                    Text(fileName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(summaryLine(for: batch))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if batch.failedCount > 0 {
                    Button {
                        activeSheet = .rowIssues(batchID: batch.id, subtitle: issuesSubtitle(for: batch))
                    } label: {
                        Label("Fehlgeschlagene Zeilen anzeigen", systemImage: "list.bullet.rectangle")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Gründe der fehlgeschlagenen Zeilen dieses Imports anzeigen")
                    .accessibilityIdentifier("import-history-issues")
                }
            }

            Spacer()

            Button(role: .destructive) {
                rollbackBatchID = batch.id
            } label: {
                Image(systemName: "arrow.uturn.backward.circle")
                    .font(.title3)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(model.isRollingBack)
            .accessibilityLabel("Diesen Import rückgängig machen")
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
        Section("Unterstützte Formate") {
            Text("CSV- und Excel-Dateien sowie PDF-Kontoauszüge mit einer Datums- und einer Betragsspalte. Spalten und Buchungsarten werden auf Deutsch und Englisch erkannt.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("Transaktionen, die schon im Konto sind, werden nicht doppelt importiert, auch wenn sie aus einer anderen Datei oder dem Bankabruf stammen.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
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

    var body: some View {
        let readings = Self.readings(of: example)
        VStack(alignment: .leading, spacing: AppSpacing.s) {
            Label("Wie ist der Betrag „\(example)“ gemeint?", systemImage: "questionmark.circle")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppPalette.warning)
            Text("Die Datei verrät nicht, ob Punkt oder Komma das Dezimalzeichen ist. Die Antwort gilt für künftige Importe in dieses Konto.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(readings.asThousands.text) { apply(readings.asThousands.decimalSeparator) }
                    .accessibilityIdentifier("import-decimal-thousands")
                Button(readings.asDecimal.text) { apply(readings.asDecimal.decimalSeparator) }
                    .accessibilityIdentifier("import-decimal-fraction")
            }
        }
        .padding(.vertical, AppSpacing.xs)
        .accessibilityElement(children: .contain)
    }

    struct Reading: Equatable {
        /// Ausgeschriebene Zahl dieser Lesart.
        let text: String
        /// Dezimaltrenner, mit dem die Datei dann gelesen wird.
        let decimalSeparator: Character
    }

    /// Beide Lesarten eines Betrags mit genau einem Trenner vor drei Ziffern.
    /// Steht im Betrag ein Punkt, ist er in der Tausender-Lesart das
    /// Gruppenzeichen (Dezimaltrenner also das Komma) und umgekehrt.
    nonisolated static func readings(of example: String, locale: Locale = .current) -> (asThousands: Reading, asDecimal: Reading) {
        let separator: Character = example.contains(",") ? "," : "."
        let other: Character = separator == "," ? "." : ","
        func spelled(_ decimalSeparator: Character) -> String {
            let value = CSVMoneyParser.parse(example, decimalSeparator: decimalSeparator).map(abs) ?? 0
            let formatter = NumberFormatter()
            formatter.locale = locale
            formatter.numberStyle = .spellOut
            return formatter.string(from: value as NSDecimalNumber) ?? "\(value)"
        }
        return (
            Reading(text: spelled(other), decimalSeparator: other),
            Reading(text: spelled(separator), decimalSeparator: separator)
        )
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
                .font(.caption)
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

