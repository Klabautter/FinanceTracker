import Foundation

@MainActor
@Observable
final class ImportModel {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasImportBatchRepository & HasImportProviders & HasMerchantRepository & HasPreferences & HasRuleRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionRepository & HasUndoService & HasUserDefaults

    enum Phase: Equatable {
        case idle
        case running
        case reviewing(fileName: String?, providerName: String)
        case needsAccount(suggestedName: String)
        case completed(ImportResult)
        case failed(String)
    }

    private let dependencies: Dependencies

    private(set) var phase: Phase = .idle
    private(set) var accounts: [Account] = []
    private(set) var preparedImport: PreparedImport?
    /// Session-local diagnostics survive commit; no schema change or retained file required.
    private(set) var lastCommittedIssues: [ImportRowIssue] = []
    var lastCommittedIssueCount: Int { lastCommittedIssues.count }

    func dismissCommittedIssues() { lastCommittedIssues = [] }

    private(set) var lastCompletedBatchID: UUID?
    private(set) var lastCompletedAccountName: String?
    private(set) var recentBatches: [ImportBatch] = []
    /// Laden des Import-Verlaufs (AGENTS #37). Ein Fehler erscheint als
    /// Hinweis, nicht als „keine Importe".
    private(set) var historyLoadState: LoadState = .idle
    private(set) var isRollingBack = false

    /// Zeilengründe eines gespeicherten Imports (Verlauf → Sheet). Eigenes
    /// Laden, damit der Stand nach Neustart oder Sync frisch aus dem Store
    /// kommt (AGENTS #37).
    private(set) var issueDetailBatch: ImportBatch?
    private(set) var issueDetailLoadState: LoadState = .idle

    var selectedAccountID: UUID?
    /// Merkt sich, ob der Nutzer das Zielkonto bewusst im Picker umgestellt hat.
    private var hasExplicitAccountSelection = false

    func selectTargetAccount(_ accountID: UUID?) {
        selectedAccountID = accountID
        hasExplicitAccountSelection = accountID != nil
    }

    var preparedTargetAccountName: String? {
        guard let targetAccountID = preparedImport?.targetAccountID else { return nil }
        return accounts.first(where: { $0.id == targetAccountID })?.name
    }

    var canChangeTargetAccount: Bool {
        guard preparedImport == nil else { return false }
        if case .running = phase { return false }
        return true
    }

    private var pendingFile: ImportFile?
    /// Letzte Vorbereitung, damit „Trotzdem importieren“ dieselbe Datei mit
    /// demselben Format erneut vorbereiten kann.
    private var lastPreparation: (file: ImportFile, providerDisplayName: String, provider: any ImportProvider)?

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
            accounts = try await dependencies.accountRepository.accounts().filter(\.isActive)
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
        dismissCommittedIssues()
        phase = .running
        preparedImport = nil
        lastCompletedBatchID = nil
        do {
            // Datei-I/O + Provider-Erkennung + Parsing laufen
            // im Hintergrund (Task.detached); das Model bleibt @MainActor
            // für State (phase/preparedImport), Loading-State via .running.
            let file = try await Task.detached(priority: .userInitiated) {
                try await ImportFileLoader().load(at: url)
            }.value
            pendingFile = file

            // Wenn der Nutzer noch kein Zielkonto ausdrücklich gewählt hat,
            // ordnet die App die Datei eindeutig über Endziffern oder Namen zu.
            if !hasExplicitAccountSelection {
                let candidateAccounts = accounts
                let matchedAccountID = await Task.detached(priority: .userInitiated) {
                    ImportAccountMatcher.matchAccountID(for: file, accounts: candidateAccounts)
                }.value
                if let matchedAccountID {
                    selectedAccountID = matchedAccountID
                }
            }

            let pipelineSnapshot = pipeline
            let detected = try await Task.detached(priority: .userInitiated) {
                try await pipelineSnapshot.detectProvider(for: file)
            }.value

            guard selectedAccountID != nil else {
                phase = .needsAccount(
                    suggestedName: ""
                )
                return
            }

            try await process(file: file, detectedProvider: detected)
        } catch let error as ImportError {
            phase = .failed(error.userFacingMessage)
        } catch {
            phase = .failed(String(localized: "Die Datei konnte nicht gelesen werden."))
        }
    }

    func fileSelectionFailed() {
        preparedImport = nil
        lastCompletedBatchID = nil
        phase = .failed(String(localized: "Die Dateiauswahl ist fehlgeschlagen. Bitte versuche es erneut."))
    }

    /// Legt ein neues Zielkonto an und wählt es aus, z. B. für den ersten
    /// Export einer Bank, die noch kein Konto in der App hat.
    @discardableResult
    func createAccount(named name: String) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, canChangeTargetAccount else { return false }
        let account = Account(name: trimmed, type: .checking, currency: dependencies.baseCurrency, source: .csvImport)
        do {
            try await dependencies.accountRepository.upsert([account])
        } catch {
            phase = .failed(String(localized: "Das Konto konnte nicht erstellt werden."))
            return false
        }
        await loadAccounts()
        selectedAccountID = account.id
        dependencies.changeTracker.markChanged()
        return true
    }

    func createAccountAndContinue(named name: String) async {
        guard let file = pendingFile else { return }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // Bleibt in `.needsAccount`, bis das Konto steht; kein Umweg über idle.
        guard await createAccount(named: name) else { return }
        phase = .running

        do {
            let pipelineSnapshot = pipeline
            let detected = try await Task.detached(priority: .userInitiated) {
                try await pipelineSnapshot.detectProvider(for: file)
            }.value
            try await process(file: file, detectedProvider: detected)
        } catch let error as ImportError {
            phase = .failed(error.userFacingMessage)
        } catch {
            phase = .failed(String(localized: "Die Datei konnte nicht verarbeitet werden."))
        }
    }

    private func process(file: ImportFile, detectedProvider: (any ImportProvider)?) async throws {
        if let provider = detectedProvider {
            try await runPreparation(file, providerDisplayName: provider.displayName, provider: provider)
            return
        }

        // Klare Akzeptanzgrenze (Option A): Keine manuelle Spaltenzuordnung;
        // Dateien ohne eindeutig erkennbare Datums- und Betragsspalte werden
        // nachvollziehbar abgelehnt statt geraten (#17).
        pendingFile = nil
        phase = .failed(
            String(localized: "Diese Datei wurde nicht als unterstützter Kontoauszug erkannt. Unterstützt werden CSV-, Excel- und textbasierte PDF-Exporte mit eindeutiger Datums- und Betragsspalte.")
        )
    }

    /// Bedeutung unbekannter Buchungsarten, die der Nutzer pro Konto
    /// festgelegt hat (Schlüssel: Konto-ID, darin normalisierte Art).
    private static let typeMeaningsDefaultsKey = "importTypeMeaningsByAccount"

    func savedTypeMeanings(for accountID: UUID) -> [String: TransactionTypeMeaning] {
        let stored = dependencies.userDefaults.dictionary(forKey: Self.typeMeaningsDefaultsKey) as? [String: [String: String]]
        return (stored?[accountID.uuidString] ?? [:]).compactMapValues(TransactionTypeMeaning.init(rawValue:))
    }

    /// Dezimaltrenner, den der Nutzer für mehrdeutige Beträge dieses Kontos
    /// bestätigt hat („1.000" = tausend oder eins).
    private static let decimalSeparatorDefaultsKey = "importDecimalSeparatorByAccount"

    func savedDecimalSeparator(for accountID: UUID) -> Character? {
        let stored = dependencies.userDefaults.dictionary(forKey: Self.decimalSeparatorDefaultsKey) as? [String: String]
        return stored?[accountID.uuidString]?.first
    }

    /// Merkt sich die Antwort für das Konto und liest die Datei damit neu.
    func applyDecimalSeparator(_ separator: Character) async {
        guard let accountID = preparedImport?.targetAccountID ?? selectedAccountID else { return }
        var stored = dependencies.userDefaults.dictionary(forKey: Self.decimalSeparatorDefaultsKey) as? [String: String] ?? [:]
        stored[accountID.uuidString] = String(separator)
        dependencies.userDefaults.set(stored, forKey: Self.decimalSeparatorDefaultsKey)

        guard let last = lastPreparation else { return }
        do {
            try await runPreparation(last.file, providerDisplayName: last.providerDisplayName, provider: last.provider)
        } catch let error as ImportError {
            fail(error.userFacingMessage)
        } catch {
            fail(String(localized: "Die Datei konnte nicht erneut vorbereitet werden."))
        }
    }

    /// Speichert die Zuordnung für das Zielkonto und bereitet die Datei neu
    /// vor; beim nächsten Import desselben Kontos fragt die Vorschau nicht
    /// mehr.
    func applyTypeMeanings(_ choices: [String: TransactionTypeMeaning]) async {
        guard let accountID = preparedImport?.targetAccountID ?? selectedAccountID, !choices.isEmpty else { return }
        var stored = dependencies.userDefaults.dictionary(forKey: Self.typeMeaningsDefaultsKey) as? [String: [String: String]] ?? [:]
        var forAccount = stored[accountID.uuidString] ?? [:]
        for (key, meaning) in choices { forAccount[key] = meaning.rawValue }
        stored[accountID.uuidString] = forAccount
        dependencies.userDefaults.set(stored, forKey: Self.typeMeaningsDefaultsKey)

        guard let last = lastPreparation else { return }
        do {
            try await runPreparation(last.file, providerDisplayName: last.providerDisplayName, provider: last.provider)
        } catch let error as ImportError {
            fail(error.userFacingMessage)
        } catch {
            fail(String(localized: "Die Datei konnte nicht erneut vorbereitet werden."))
        }
    }

    /// Übernimmt auch die Zeilen, die schon aus einer anderen Quelle auf dem
    /// Konto liegen (die Vorschau hatte sie übersprungen).
    /// Stellt ein noch leeres Zielkonto auf die Währung der Datei um und
    /// bereitet die Vorschau neu vor (z. B. Dollar-Export auf ein neu
    /// angelegtes Euro-Konto).
    func switchTargetAccountCurrency(to currency: CurrencyCode) async {
        guard let last = lastPreparation, let accountID = selectedAccountID,
              preparedImport?.targetAccountIsEmpty == true,
              var account = accounts.first(where: { $0.id == accountID }) else { return }
        do {
            account.currency = currency
            try await dependencies.accountRepository.upsert([account])
            dependencies.changeTracker.markChanged()
            await loadAccounts()
            selectedAccountID = accountID
            let provider = (last.provider as? GenericCSVProvider)?.with(fallbackCurrency: currency) ?? last.provider
            try await runPreparation(last.file, providerDisplayName: last.providerDisplayName, provider: provider)
        } catch let error as ImportError {
            fail(error.userFacingMessage)
        } catch {
            fail(String(localized: "Die Kontowährung konnte nicht umgestellt werden."))
        }
    }

    func includeCrossSourceDuplicates() async {
        guard let last = lastPreparation else { return }
        do {
            try await runPreparation(
                last.file,
                providerDisplayName: last.providerDisplayName,
                provider: last.provider,
                importCrossSourceDuplicates: true
            )
        } catch let error as ImportError {
            fail(error.userFacingMessage)
        } catch {
            fail(String(localized: "Die Datei konnte nicht erneut vorbereitet werden."))
        }
    }

    private func runPreparation(
        _ file: ImportFile,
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
            effectiveProvider = generic
                .with(typeMeanings: savedTypeMeanings(for: accountID))
                .with(decimalSeparatorChoice: savedDecimalSeparator(for: accountID))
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

        phase = .running
        // prepare (Spreadsheet-Normalisierung via
        // XLSXConverter.csvText, CSVReader.parse, Fingerprint-/Rule-Loop)
        // läuft im Hintergrund; State-Updates bleiben auf dem MainActor.
        let prepared = try await Task.detached(priority: .userInitiated) {
            try await singleProviderPipeline.prepare(
                file,
                into: accountID,
                importCrossSourceDuplicates: importCrossSourceDuplicates
            )
        }.value

        // Nur Duplikate und nichts Neues: direkt zum Ergebnis. Bringt die
        // Datei einen neueren Kontostand mit, bleibt die Vorschau, damit er
        // sich übernehmen lässt.
        if prepared.transactions.isEmpty
            && prepared.updates.isEmpty
            && prepared.duplicateCount > 0
            && !prepared.reportedBalanceIsNew {
            phase = .completed(
                ImportResult(
                    providerIdentifier: provider.identifier,
                    totalRows: prepared.totalRows,
                    importedCount: 0,
                    updatedCount: 0,
                    duplicateCount: prepared.duplicateCount,
                    failedCount: prepared.failedCount,
                    isExactFileReplay: prepared.isExactFileReplay,
                    crossSourceHintCount: prepared.crossSourceHints.count,
                    crossSourceDuplicateCount: prepared.crossSourceDuplicates.count
                )
            )
            lastCommittedIssues = prepared.issues
            pendingFile = nil
            preparedImport = nil
            await loadHistory()
            return
        }

        preparedImport = prepared
        phase = .reviewing(fileName: file.fileName, providerName: providerDisplayName)
    }

    /// Nur den Kontostand aus der Datei übernehmen, keine Buchungen.
    func confirmBalanceOnly() async {
        guard let prepared = preparedImport else { return }
        // Mehrdeutige Beträge erst nach der Antwort übernehmen (#17).
        guard prepared.assumedDecimalSeparator == nil else { return }
        phase = .running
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
        pendingFile = nil
        preparedImport = nil
    }

    func confirmImport() async {
        guard let prepared = preparedImport else { return }
        phase = .running
        do {
            let result = try await pipeline.commit(prepared)
            lastCompletedAccountName = accounts.first(where: { $0.id == prepared.targetAccountID })?.name
            lastCommittedIssues = prepared.issues
            phase = .completed(result)
            if let batch = prepared.batch {
                lastCompletedBatchID = batch.id
                await mirrorCashWithdrawals(importBatchID: batch.id)
            }
            dependencies.changeTracker.markChanged()
            await loadHistory()
            pendingFile = nil
            preparedImport = nil
        } catch {
            // Vorbereitung bleibt: „Erneut versuchen“ bereitet die Datei neu vor.
            preparedImport = nil
            phase = .failed(String(localized: "Der Import ist fehlgeschlagen."))
        }
    }

    /// Nach einem Fehler dieselbe Datei noch einmal vorbereiten.
    var canRetryLastFile: Bool { lastPreparation != nil }

    func retryLastFile() async {
        guard let last = lastPreparation else { return }
        phase = .running
        do {
            try await runPreparation(last.file, providerDisplayName: last.providerDisplayName, provider: last.provider)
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
        guard !isRollingBack else { return }
        isRollingBack = true
        defer { isRollingBack = false }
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
                if case .completed = phase {
                    phase = .idle
                }
            }
            await loadHistory()
        } catch {
            // Eine laufende Vorschau bleibt erhalten.
            switch phase {
            case .idle, .completed, .failed:
                phase = .failed(String(localized: "Der Import konnte nicht rückgängig gemacht werden."))
            default:
                break
            }
        }
    }

    func rollbackLastImport() async {
        guard let batchID = lastCompletedBatchID else { return }
        await rollback(batchID: batchID)
    }

    var canRollbackLastImport: Bool {
        lastCompletedBatchID != nil
    }

    func reset() {
        dismissCommittedIssues()
        pendingFile = nil
        preparedImport = nil
        lastPreparation = nil
        lastCompletedBatchID = nil
        lastCompletedAccountName = nil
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
