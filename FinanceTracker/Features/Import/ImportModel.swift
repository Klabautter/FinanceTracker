import Foundation

@MainActor
@Observable
final class ImportModel {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasImportBatchRepository & HasImportProviders & HasMerchantRepository & HasPreferences & HasRuleRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionRepository & HasUndoService & HasUserDefaults

    enum Phase: Equatable {
        case idle
        case preparing(ImportProgress)
        case savingAccount
        case committing
        case rollingBack(UUID)
        case choosingColumns
        case reviewing(fileName: String?, providerName: String)
        case needsAccount(suggestedName: String)
        case completed(ImportResult)
        case failed(String)

        /// Läuft ohne bekannten Fortschritt; sonst steht dort ein Balken.
        var showsLoadingLine: Bool {
            switch self {
            case .preparing(.reading), .preparing(.parsing), .savingAccount, .committing, .rollingBack: true
            default: false
            }
        }

        /// Vorbereitungen kann man ersetzen. Einen begonnenen Schreibvorgang
        /// muss erst das Repository abschließen, auch bei einem zweiten Klick.
        var isWriting: Bool {
            switch self {
            case .savingAccount, .committing, .rollingBack: true
            default: false
            }
        }

        var allowsRollback: Bool {
            switch self {
            case .idle, .completed, .failed: true
            default: false
            }
        }

        var allowsColumnChoice: Bool {
            switch self {
            case .choosingColumns, .reviewing, .failed: true
            default: false
            }
        }
    }

    private let dependencies: Dependencies

    private(set) var phase: Phase = .idle
    private(set) var accounts: [Account] = []
    private(set) var accountColors = AccountColors()
    private(set) var preparedImport: PreparedImport?
    /// Session-local diagnostics survive commit; no schema change or retained file required.
    private(set) var lastCommittedIssues: [ImportRowIssue] = []
    var lastCommittedIssueCount: Int { lastCommittedIssues.count }

    func dismissCommittedIssues() { lastCommittedIssues = [] }

    private(set) var lastCompletedBatchID: UUID?
    private(set) var lastCompletedAccount: Account?
    private(set) var recentBatches: [ImportBatch] = []
    /// Laden des Import-Verlaufs (AGENTS #37). Ein Fehler erscheint als
    /// Hinweis, nicht als „keine Importe".
    private(set) var historyLoadState: LoadState = .idle
    var isRollingBack: Bool {
        if case .rollingBack = phase { return true }
        return false
    }

    /// Zeilengründe eines gespeicherten Imports (Verlauf → Sheet). Eigenes
    /// Laden, damit der Stand nach Neustart oder Sync frisch aus dem Store
    /// kommt (AGENTS #37).
    private(set) var issueDetailBatch: ImportBatch?
    private(set) var issueDetailLoadState: LoadState = .idle

    var selectedAccountID: UUID?
    /// Merkt sich, ob der Nutzer das Zielkonto bewusst im Picker umgestellt hat.
    private var hasExplicitAccountSelection = false

    func selectTargetAccount(_ accountID: UUID?) {
        guard !phase.isWriting, progress == nil else { return }
        selectedAccountID = accountID
        hasExplicitAccountSelection = accountID != nil
    }

    /// Die vorhandene Vorschau bleibt an ihr ursprüngliches Konto gebunden.
    /// Bei einer bewussten Zieländerung alle kontospezifischen Entscheidungen
    /// mit der bereits eingelesenen Datei neu prüfen, auch Duplikate und Salden.
    func changePreviewTarget(to id: UUID) async {
        guard case .reviewing = phase, let preparedImport,
              id != preparedImport.targetAccountID, lastPreparation != nil,
              accounts.contains(where: { $0.id == id && $0.isActive }) else { return }
        selectTargetAccount(id)
        await retryLastFile()
    }

    var preparedTargetAccountName: String? {
        guard let targetAccountID = preparedImport?.targetAccountID else { return nil }
        return accounts.first(where: { $0.id == targetAccountID })?.name
    }

    var canChangeTargetAccount: Bool {
        preparedImport == nil && canPickFile
    }

    var canPickFile: Bool { !phase.isWriting && progress == nil }

    private var pendingFile: StatementSource?
    var progress: ImportProgress? {
        guard case .preparing(let value) = phase else { return nil }
        return value
    }
    private(set) var previewTransactions: [Transaction] = []
    private(set) var previewUpdates: [Transaction] = []
    private(set) var previewUpdateNotes: [UUID: String] = [:]
    private(set) var preparationID = UUID()
    @ObservationIgnored private var cancelWorker: (() -> Void)?

    var columnSelection: ImportColumns? {
        guard let table = pendingFile?.table else { return nil }
        return ImportColumns(table: table, selected: preparedImport?.mapping)
    }

    func applyColumns(_ columns: ImportColumns) async {
        guard phase.allowsColumnChoice, let file = pendingFile, let mapping = columns.validated else { return }
        let provider = GenericCSVProvider(fallbackCurrency: targetCurrency, forcedMapping: mapping)
        do {
            try await runPreparation(file, providerDisplayName: provider.displayName, provider: provider)
        } catch is CancellationError {
            return
        } catch let error as ImportError {
            fail(error.userFacingMessage)
        } catch {
            fail(String(localized: "Die Datei konnte nicht erneut vorbereitet werden."))
        }
    }

    func confirmReview(_ confirmed: Bool) {
        guard case .reviewing = phase else { return }
        preparedImport?.reviewConfirmed = confirmed
    }

    func cancelPreparation() {
        guard progress != nil else { return }
        reset()
    }

    private func reporter(for id: UUID) -> StatementSource.Progress {
        { [weak self] value in
            Task { @MainActor in
                guard let self, self.preparationID == id, self.progress != nil else { return }
                self.phase = .preparing(value)
            }
        }
    }

    /// Die Dateiarbeit ist abbrechbar. Ein spätes Ergebnis einer abgebrochenen
    /// Datei darf niemals die Vorschau der nächsten Datei überschreiben.
    private func work<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let id = preparationID
        // Vision arbeitet mit Standard-Priorität. Ein Ergebnisstrom hält
        // diese Arbeit von der Priorität des UI-Aufrufers getrennt und lässt
        // den Dialog auch während der Erkennung einer Seite sofort abbrechen.
        let (values, continuation) = AsyncThrowingStream<T, Error>.makeStream()
        let task = Task.detached(priority: .medium) {
            do {
                continuation.yield(try await operation())
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        cancelWorker = {
            task.cancel()
            continuation.finish(throwing: CancellationError())
        }
        defer {
            task.cancel()
            if preparationID == id {
                cancelWorker = nil
                if Task.isCancelled { reset() }
            }
        }
        var iterator = values.makeAsyncIterator()
        let result: T?
        do {
            result = try await iterator.next()
        } catch {
            // Auch ein schon eingetroffener Fehler einer alten Datei darf
            // eine jüngere Vorschau nicht mehr verändern.
            guard preparationID == id, !Task.isCancelled else { throw CancellationError() }
            if error is CancellationError { reset() }
            throw error
        }
        guard preparationID == id, !Task.isCancelled, let result else { throw CancellationError() }
        return result
    }

    /// Letzte Vorbereitung, damit „Trotzdem importieren“ dieselbe Datei mit
    /// demselben Format erneut vorbereiten kann.
    private var lastPreparation: (file: StatementSource, providerDisplayName: String, provider: any ImportProvider)?

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    /// Währung für Zeilen ohne eigene Währungsangabe: die des Zielkontos:
    /// Eine US-Datei in ein USD-Konto bleibt USD.
    private var targetCurrency: CurrencyCode {
        accounts.first { $0.id == selectedAccountID }?.currency ?? dependencies.baseCurrency
    }

    private var pipeline: ImportPipeline {
        let currency = targetCurrency
        return ImportPipeline(
            providers: dependencies.importProviders.map { provider in
                provider is GenericCSVProvider ? GenericCSVProvider(fallbackCurrency: currency) : provider
            },
            transactionRepository: dependencies.transactionRepository,
            ruleRepository: dependencies.ruleRepository,
            importBatchRepository: dependencies.importBatchRepository,
            merchantRepository: dependencies.merchantRepository,
            categoryRepository: dependencies.categoryRepository,
            accountRepository: dependencies.accountRepository
        )
    }

    func loadAccounts() async {
        do {
            // Getrennte (inaktive) Konten sind kein Importziel.
            let allAccounts = try await dependencies.accountRepository.accounts()
            accountColors = AccountColors(allAccounts)
            accounts = allAccounts.filter(\.isActive)
            if selectedAccountID == nil {
                selectedAccountID = accounts.first(where: { $0.type == .checking })?.id ?? accounts.first?.id
            }
        } catch {
            // Mitten in einer Vorschau bleibt die Vorschau; nur der leere
            // Einstieg zeigt den Fehler.
            if case .idle = phase {
                phase = .failed(String(localized: "Konten konnten nicht geladen werden."))
            }
        }
    }

    func loadHistory() async {
        do {
            // Alle Importe: Ein Fehlimport muss auch dann noch rückholbar
            // sein, wenn danach mehrere Bankabrufe liefen (die Ansicht zeigt
            // zunächst nur die neuesten).
            recentBatches = try await dependencies.importBatchRepository.batches()
            historyLoadState = .loaded
        } catch {
            // Die bisher gezeigte Liste bleibt stehen; der Fehler ist sichtbar.
            historyLoadState = .failed(String(localized: "Der Import-Verlauf konnte nicht geladen werden."))
        }
    }

    func loadIssueDetail(batchID: UUID) async {
        if issueDetailBatch?.id != batchID { issueDetailBatch = nil }
        issueDetailLoadState = .loading
        // Abgebrochen bleibt es `idle`, nie hängend auf `loading` (AGENTS #37).
        var outcome: LoadState = .idle
        defer { issueDetailLoadState = outcome }
        do {
            let batch = try await dependencies.importBatchRepository.batch(id: batchID)
            guard !Task.isCancelled else { return }
            issueDetailBatch = batch
            outcome = .loaded
        } catch {
            guard !Task.isCancelled else { return }
            // Ein Lesefehler ist ein Fehler, nicht „keine Gründe gespeichert" (§23).
            outcome = .failed(String(localized: "Die Zeilengründe dieses Imports konnten nicht geladen werden."))
        }
    }

    /// Benennt einen Import nach seinem Weg in die App (Datei oder
    /// Bankabruf), nicht nach dem Format der Datei.
    func displayName(forProviderIdentifier identifier: String) -> String {
        ImportBatchDisplayNames.fallback(for: identifier)
    }

    func prepareFile(at url: URL) async {
        guard !phase.isWriting else { return }
        reset()
        phase = .preparing(.reading)
        let id = preparationID
        let report = reporter(for: id)
        do {
            let candidates = hasExplicitAccountSelection ? [] : accounts
            let history = recentBatches
            let transactions = dependencies.transactionRepository
            let (file, matchedID) = try await work {
                let original = try await ImportFileLoader().load(at: url)
                try Task.checkCancellation()
                let source = try StatementSource(original, progress: report)
                let matched = ImportAccountMatcher.matchAccountID(for: original, accounts: candidates,
                    statementLines: source.pages.isEmpty ? [] : source.lines,
                    statedLast4: source.table?.accountLast4)
                if source.table?.accountLast4 != nil, matched != nil { return (source, matched) }
                let previous = try await ImportAccountMatcher.previousTarget(
                    fileHash: source.fileHash, accounts: candidates, batches: history, transactions: transactions
                )
                return (source, previous ?? matched)
            }
            pendingFile = file
            if let matchedID { selectedAccountID = matchedID }
            guard selectedAccountID != nil else {
                phase = .needsAccount(suggestedName: "")
                return
            }
            let pipelineSnapshot = pipeline
            let detected = try await work { try await pipelineSnapshot.detectProvider(for: file) }
            try await process(file: file, detectedProvider: detected)
        } catch is CancellationError {
            if preparationID == id { reset() }
        } catch let error as ImportError {
            phase = .failed(error.userFacingMessage)
        } catch {
            phase = .failed(String(localized: "Die Datei konnte nicht gelesen werden."))
        }
    }

    func fileSelectionFailed() {
        guard canPickFile else { return }
        reset()
        phase = .failed(String(localized: "Die Dateiauswahl ist fehlgeschlagen. Bitte versuche es erneut."))
    }

    /// Legt ein neues Zielkonto an und wählt es aus, z. B. für den ersten
    /// Export einer Bank, die noch kein Konto in der App hat.
    @discardableResult
    func createAccount(named name: String) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, canChangeTargetAccount else { return false }
        let previousPhase = phase
        phase = .savingAccount
        let account = Account(name: trimmed, type: .checking, currency: dependencies.baseCurrency, source: .csvImport)
        do {
            try await dependencies.accountRepository.upsert([account])
        } catch {
            phase = .failed(String(localized: "Das Konto konnte nicht angelegt werden."))
            return false
        }
        await loadAccounts()
        phase = previousPhase
        selectTargetAccount(account.id)
        dependencies.changeTracker.markChanged()
        return true
    }

    func createAccountAndContinue(named name: String) async {
        guard case .needsAccount = phase, let file = pendingFile else { return }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard await createAccount(named: name) else { return }
        phase = .preparing(.parsing)

        do {
            let pipelineSnapshot = pipeline
            let detected = try await work { try await pipelineSnapshot.detectProvider(for: file) }
            try await process(file: file, detectedProvider: detected)
        } catch is CancellationError {
            return
        } catch let error as ImportError {
            phase = .failed(error.userFacingMessage)
        } catch {
            phase = .failed(String(localized: "Die Datei konnte nicht verarbeitet werden."))
        }
    }

    private func process(file: StatementSource, detectedProvider: (any ImportProvider)?) async throws {
        if let provider = detectedProvider {
            try await runPreparation(file, providerDisplayName: provider.displayName, provider: provider)
            return
        }

        if file.table != nil {
            phase = .choosingColumns
            return
        }
        pendingFile = nil
        phase = .failed(String(localized: "Diese Datei wurde nicht als Kontoauszug erkannt. Wähle eine CSV-, Excel- oder PDF-Datei mit Buchungsdaten und Beträgen."))
    }

    private func dateKey(_ source: StatementSource, accountID: UUID, mapping: GenericCSVMapping?) -> String? {
        guard let shape = source.formatKey, let date = mapping?.dateColumn,
              let index = source.table?.document.headers.firstIndex(of: date) else { return nil }
        return "importMonthFirst.\(accountID.uuidString).\(shape).\(index)"
    }

    func applyDateOrder(monthFirst: Bool) async {
        guard case .reviewing = phase, let last = lastPreparation, let prepared = preparedImport,
              let key = dateKey(last.file, accountID: prepared.targetAccountID, mapping: prepared.mapping) else { return }
        dependencies.userDefaults.set(monthFirst, forKey: key)
        await retryLastFile()
    }

    /// Bedeutung unbekannter Buchungsarten, die der Nutzer pro Konto
    /// festgelegt hat (Schlüssel: Konto-ID, darin normalisierte Art).
    private static let typeMeaningsDefaultsKey = "importTypeMeaningsByAccount"

    func savedTypeMeanings(for accountID: UUID) -> [String: TransactionTypeMeaning] {
        let stored = dependencies.userDefaults.dictionary(forKey: Self.typeMeaningsDefaultsKey) as? [String: [String: String]]
        return (stored?[accountID.uuidString] ?? [:]).compactMapValues(TransactionTypeMeaning.init(rawValue:))
    }

    /// Die Antwort gilt für ein bestimmtes Format desselben Zielkontos.
    /// Bei einer anderen Betrags-/Saldozuordnung erneut nachfragen.
    private func decimalKey(_ source: StatementSource, accountID: UUID, mapping: GenericCSVMapping?) -> String? {
        guard let shape = source.formatKey, let mapping, let headers = source.table?.document.headers else { return nil }
        let fields = [mapping.amountColumn, mapping.debitColumn, mapping.creditColumn, mapping.balanceColumn]
        let indices = fields.map { name in
            name.flatMap { headers.firstIndex(of: $0) }.map(String.init) ?? "_"
        }.joined(separator: "-")
        return "importDecimal.\(accountID.uuidString).\(shape).\(indices)"
    }

    func applyDecimalSeparator(_ separator: Character) async {
        guard case .reviewing = phase, separator == "." || separator == ",",
              let last = lastPreparation, let prepared = preparedImport,
              let key = decimalKey(last.file, accountID: prepared.targetAccountID, mapping: prepared.mapping) else { return }
        dependencies.userDefaults.set(String(separator), forKey: key)
        await retryLastFile()
    }

    func resetFormatChoices() async {
        guard case .reviewing = phase, let last = lastPreparation, let prepared = preparedImport else { return }
        let keys = [dateKey(last.file, accountID: prepared.targetAccountID, mapping: prepared.mapping),
                    decimalKey(last.file, accountID: prepared.targetAccountID, mapping: prepared.mapping)]
        for key in keys.compactMap({ $0 }) { dependencies.userDefaults.removeObject(forKey: key) }
        await retryLastFile()
    }

    /// Speichert die Zuordnung für das Zielkonto und bereitet die Datei neu
    /// vor; beim nächsten Import desselben Kontos fragt die Vorschau nicht
    /// mehr.
    func applyTypeMeanings(_ choices: [String: TransactionTypeMeaning]) async {
        guard case .reviewing = phase, let accountID = preparedImport?.targetAccountID, !choices.isEmpty else { return }
        var stored = dependencies.userDefaults.dictionary(forKey: Self.typeMeaningsDefaultsKey) as? [String: [String: String]] ?? [:]
        var forAccount = stored[accountID.uuidString] ?? [:]
        for (key, meaning) in choices { forAccount[key] = meaning.rawValue }
        stored[accountID.uuidString] = forAccount
        dependencies.userDefaults.set(stored, forKey: Self.typeMeaningsDefaultsKey)

        guard let last = lastPreparation else { return }
        do {
            try await runPreparation(last.file, providerDisplayName: last.providerDisplayName, provider: last.provider)
        } catch is CancellationError {
            return
        } catch let error as ImportError {
            fail(error.userFacingMessage)
        } catch {
            fail(String(localized: "Die Datei konnte nicht erneut vorbereitet werden."))
        }
    }

    /// Stellt ein noch leeres Zielkonto auf die Währung der Datei um und
    /// bereitet die Vorschau neu vor (z. B. Dollar-Export auf ein neu
    /// angelegtes Euro-Konto).
    func switchTargetAccountCurrency(to currency: CurrencyCode) async {
        guard case .reviewing = phase, let last = lastPreparation,
              let accountID = preparedImport?.targetAccountID, preparedImport?.targetAccountIsEmpty == true,
              var account = accounts.first(where: { $0.id == accountID }) else { return }
        phase = .savingAccount
        do {
            account.currency = currency
            try await dependencies.accountRepository.upsert([account])
            dependencies.changeTracker.markChanged()
            await loadAccounts()
            selectedAccountID = accountID
            let provider = (last.provider as? GenericCSVProvider)?.with(fallbackCurrency: currency) ?? last.provider
            try await runPreparation(last.file, providerDisplayName: last.providerDisplayName, provider: provider)
        } catch is CancellationError {
            if case .savingAccount = phase {
                fail(String(localized: "Die Kontowährung konnte nicht umgestellt werden."))
            }
            return
        } catch let error as ImportError {
            fail(error.userFacingMessage)
        } catch {
            fail(String(localized: "Die Kontowährung konnte nicht umgestellt werden."))
        }
    }

    /// Die Ausnahme gilt nur für die aktuelle Vorschau und ist umkehrbar.
    func includeCrossSourceDuplicates() async {
        guard case .reviewing = phase, let last = lastPreparation else { return }
        do {
            try await runPreparation(
                last.file,
                providerDisplayName: last.providerDisplayName,
                provider: last.provider,
                importCrossSourceDuplicates: true
            )
        } catch is CancellationError {
            return
        } catch let error as ImportError {
            fail(error.userFacingMessage)
        } catch {
            fail(String(localized: "Die Datei konnte nicht erneut vorbereitet werden."))
        }
    }

    private func runPreparation(
        _ file: StatementSource,
        providerDisplayName: String,
        provider: any ImportProvider,
        importCrossSourceDuplicates: Bool = false
    ) async throws {
        lastPreparation = (file, providerDisplayName, provider)
        guard let accountID = selectedAccountID else {
            phase = .needsAccount(suggestedName: "")
            return
        }

        // Gespeicherte Zuordnungen unbekannter Buchungsarten für dieses Konto.
        let effectiveProvider: any ImportProvider
        if let generic = provider as? GenericCSVProvider {
            let mapping = generic.forcedMapping ?? file.table?.mapping
            let key = dateKey(file, accountID: accountID, mapping: mapping)
            let monthFirst = key.flatMap { dependencies.userDefaults.object(forKey: $0) as? Bool }
            let separator = decimalKey(file, accountID: accountID, mapping: mapping)
                .flatMap { dependencies.userDefaults.string(forKey: $0) }
                .flatMap { $0 == "." || $0 == "," ? $0.first : nil }
            effectiveProvider = generic
                .with(fallbackCurrency: targetCurrency)
                .with(monthFirst: monthFirst)
                .with(typeMeanings: savedTypeMeanings(for: accountID))
                .with(decimalSeparatorChoice: separator)
        } else {
            effectiveProvider = provider
        }

        let singleProviderPipeline = ImportPipeline(
            providers: [effectiveProvider],
            transactionRepository: dependencies.transactionRepository,
            ruleRepository: dependencies.ruleRepository,
            importBatchRepository: dependencies.importBatchRepository,
            merchantRepository: dependencies.merchantRepository,
            categoryRepository: dependencies.categoryRepository,
            accountRepository: dependencies.accountRepository
        )

        phase = .preparing(.parsing)
        preparationID = UUID()
        let id = preparationID
        let report = reporter(for: id)
        preparedImport = nil
        let (prepared, rows, updates, notes) = try await work {
            let prepared = try await singleProviderPipeline.prepare(
                file, into: accountID, importCrossSourceDuplicates: importCrossSourceDuplicates, progress: report
            )
            let rows = prepared.transactions.sorted { $0.displayDate > $1.displayDate }
            let updates = prepared.updates.sorted { $0.displayDate > $1.displayDate }
            let notes = ImportPreviewPresentation.updateNotes(for: updates, mutations: prepared.mutations)
            return (prepared, rows, updates, notes)
        }
        previewTransactions = rows
        previewUpdates = updates
        previewUpdateNotes = notes

        // Nur Duplikate und nichts Neues: direkt zum Ergebnis. Bringt die
        // Datei einen neueren Kontostand mit, bleibt die Vorschau, damit er
        // sich übernehmen lässt.
        if prepared.transactions.isEmpty
            && prepared.updates.isEmpty
            && prepared.duplicateCount > 0
            && !prepared.reportedBalanceIsNew
            && prepared.failedCount == 0 && prepared.canCommit {
            phase = .completed(prepared.importResultPreview)
            lastCommittedIssues = prepared.issues
            releasePreview()
            await loadHistory()
            return
        }

        preparedImport = prepared
        phase = .reviewing(fileName: file.original.fileName, providerName: providerDisplayName)
    }

    /// Nur den Kontostand aus der Datei übernehmen, keine Buchungen.
    func confirmBalanceOnly() async {
        guard case .reviewing = phase, let prepared = preparedImport else { return }
        guard prepared.canCommit, prepared.reportedBalanceIsNew else { return }
        phase = .committing
        do {
            try await pipeline.commitBalanceOnly(prepared)
            phase = .completed(ImportResult(
                providerIdentifier: prepared.providerIdentifier,
                totalRows: prepared.totalRows,
                importedCount: 0,
                updatedCount: 0,
                duplicateCount: 0,
                failedCount: 0,
                savedBalance: prepared.reportedBalance
            ))
            dependencies.changeTracker.markChanged()
        } catch {
            phase = .failed(String(localized: "Der Kontostand konnte nicht gespeichert werden."))
        }
        releasePreview()
    }

    func confirmImport() async {
        guard case .reviewing = phase, let prepared = preparedImport,
              prepared.canCommit, prepared.hasChanges else { return }
        phase = .committing
        do {
            let result = try await pipeline.commit(prepared)
            lastCompletedAccount = accounts.first { $0.id == prepared.targetAccountID }
            lastCommittedIssues = prepared.issues
            if let batch = prepared.batch {
                lastCompletedBatchID = batch.id
                await mirrorCashWithdrawals(importBatchID: batch.id)
            }
            dependencies.changeTracker.markChanged()
            await loadHistory()
            releasePreview()
            phase = .completed(result)
        } catch {
            // Vorbereitung bleibt: „Erneut versuchen“ bereitet die Datei neu vor.
            preparedImport = nil
            phase = .failed(String(localized: "Der Import ist fehlgeschlagen."))
        }
    }

    /// Nach einem Fehler dieselbe Datei noch einmal vorbereiten.
    var canRetryLastFile: Bool { lastPreparation != nil }

    func retryLastFile() async {
        guard canPickFile, let last = lastPreparation else { return }
        do {
            try await runPreparation(last.file, providerDisplayName: last.providerDisplayName, provider: last.provider)
        } catch is CancellationError {
            return
        } catch let error as ImportError {
            fail(error.userFacingMessage)
        } catch {
            fail(String(localized: "Die Datei konnte nicht erneut vorbereitet werden."))
        }
    }

    /// Fehler einer Vorbereitung: keine veraltete Vorschau stehen lassen.
    private func fail(_ message: String) {
        preparedImport = nil
        phase = .failed(message)
    }

    /// Bargeld-Automatik nach dem Import: erkannte Abhebungen dieses Batches
    /// ins eingestellte Bargeldkonto spiegeln. Fehler ändern das
    /// Importergebnis nicht.
    private func mirrorCashWithdrawals(importBatchID: UUID) async {
        guard dependencies.preferences.cashWithdrawalTargetAccountID != nil,
              let accountID = selectedAccountID else { return }
        var query = TransactionQuery()
        query.accountIDs = [accountID]
        guard let rows = try? await dependencies.transactionRepository.transactions(matching: query) else { return }
        let candidates = rows.filter { $0.importBatchID == importBatchID }
        _ = try? await MirrorCashWithdrawal(dependencies: dependencies).mirrorDetectedWithdrawals(in: candidates)
    }

    func rollback(batchID: UUID) async {
        guard phase.allowsRollback else { return }
        var next = phase
        phase = .rollingBack(batchID)
        do {
            let batch = try await dependencies.importBatchRepository.batch(id: batchID)
            let insertedIDs = Set(batch?.mutations.filter { $0.kind == .inserted }.map(\.transactionID) ?? [])
            try await AttachmentCleanup.withAttachmentCleanup(of: insertedIDs, dependencies: dependencies) {
                try await self.dependencies.importBatchRepository.rollbackImportBatch(id: batchID)
                self.dependencies.changeTracker.markChanged()
            }
            dependencies.undoService.removeAll()
            if lastCompletedBatchID == batchID {
                dismissCommittedIssues()
                lastCompletedBatchID = nil
                lastCompletedAccount = nil
                next = .idle
            }
            await loadHistory()
            phase = next
        } catch {
            phase = .failed(String(localized: "Der Import konnte nicht rückgängig gemacht werden."))
        }
    }

    func rollbackLastImport() async {
        guard let batchID = lastCompletedBatchID else { return }
        await rollback(batchID: batchID)
    }

    var canRollbackLastImport: Bool {
        lastCompletedBatchID != nil
    }

    private func releasePreview() {
        pendingFile = nil
        lastPreparation = nil
        preparedImport = nil
        previewTransactions = []
        previewUpdates = []
        previewUpdateNotes = [:]
    }

    func reset() {
        guard !phase.isWriting else { return }
        preparationID = UUID()
        cancelWorker?()
        cancelWorker = nil
        dismissCommittedIssues()
        releasePreview()
        lastCompletedBatchID = nil
        lastCompletedAccount = nil
        phase = .idle
    }
}

enum ImportBatchDisplayNames {
    static func fallback(for identifier: String) -> String {
        switch identifier {
        case "etherfi_cash_csv", "metamask_card_csv", "generic_csv": String(localized: "Datei-Import")
        case "enablebanking": String(localized: "Bankabruf (Enable Banking)")
        case WalletPaymentOrigin.providerIdentifier: String(localized: "Apple Pay (Kurzbefehl)")
        default: identifier
        }
    }
}
