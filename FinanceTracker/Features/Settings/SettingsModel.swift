import Foundation

@MainActor
@Observable
final class SettingsModel {
    typealias Dependencies = any HasAccountRepository & HasBackupRestoreService & HasBankProviderFactory & HasBankSyncCoordinator & HasBaseCurrency & HasBudgetRepository & HasCategoryRepository & HasChangeTracker & HasCloudSyncCoordinator & HasConnectionRepository & HasEnableBankingCredentialStore & HasFxRateProvider & HasImportBatchRepository & HasMerchantRepository & HasNotificationScheduler & HasPreferences & HasRecurringCommitmentRepository & HasRuleRepository & HasSharedExpenseShareRepository & HasTagRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionCollectionOverrideRepository & HasTransactionCollectionRepository & HasTransactionRepository & HasTransactionSplitRepository & HasUndoService & HasUserDefaults & HasWalletCaptureStore

    private let dependencies: Dependencies
    private var defaults: UserDefaults { dependencies.userDefaults }
    private let notificationService: any LocalNotificationScheduling
    private let notificationRefresher: LocalNotificationRefresher

    private(set) var isPreparingExport = false
    private(set) var isRestoring = false
    private(set) var preparedRestore: PreparedBackupRestore?
    /// Ein mit Passwort geschütztes Backup, das auf sein Passwort wartet.
    struct LockedBackup: Equatable {
        let fileName: String
        let data: Data
    }
    private(set) var lockedRestore: LockedBackup?
    /// Fehler der Passworteingabe beim Wiederherstellen (falsches Passwort).
    private(set) var restorePasswordError: String?
    private(set) var isUnlockingRestore = false
    private(set) var dataMessage: String?
    /// Sicherheitskopie vor der letzten Wiederherstellung (zum Anzeigen im Finder).
    private(set) var lastSafetyBackupURL: URL?
    var isBusyWithData: Bool { isPreparingExport || isRestoring }

    func prepareCSVExport() async -> TransactionsCSVDocument? {
        guard !isBusyWithData else { return nil }
        isPreparingExport = true
        dataMessage = nil
        defer { isPreparingExport = false }
        do {
            // Kein Bankabruf währenddessen: Das seitenweise Lesen sähe sonst
            // Buchungen doppelt oder gar nicht, wenn der Abruf dazwischen schreibt.
            let dependencies = dependencies
            let csv = try await dependencies.bankSyncCoordinator.runExclusively {
                try await CSVExportService.makeDocument(dependencies: dependencies)
            }
            return TransactionsCSVDocument(csv: csv)
        } catch {
            dataMessage = String(localized: "Export konnte nicht erstellt werden.")
            return nil
        }
    }

    /// - Parameter password: Mit Passwort wird das fertige Archiv
    ///   verschlüsselt (Roadmap 9.3). Das Passwort wird nicht gespeichert.
    func prepareBackupExport(includeAttachments: Bool = true, password: String? = nil) async -> BackupPackageDocument? {
        guard !isBusyWithData else { return nil }
        isPreparingExport = true
        dataMessage = nil
        defer { isPreparingExport = false }
        do {
            // Kein Bankabruf währenddessen: sonst könnten Zeilen zwischen den
            // einzelnen Ladeschritten fehlen oder doppelt sein.
            let dependencies = dependencies
            let package = try await dependencies.bankSyncCoordinator.runExclusively {
                try await BackupService.makeBackupPackage(dependencies: dependencies, includeAttachments: includeAttachments)
            }
            guard let password else { return BackupPackageDocument(data: package) }
            // Schlüsselableitung und Verschlüsselung dauern spürbar: nicht auf dem MainActor.
            let data = try await Task.detached(priority: .userInitiated) {
                try BackupEncryption.encrypt(package, password: password)
            }.value
            return BackupPackageDocument(data: data)
        } catch { dataMessage = String(localized: "Backup konnte nicht erstellt werden: \(error.localizedDescription)"); return nil }
    }

    /// Vollständige Sicherheitskopie neben dem Anhangsordner.
    private static func writeSafetyBackup(prefix: String, dependencies: Dependencies) async throws -> URL {
        let data = try await BackupService.makeBackupPackage(dependencies: dependencies)
        guard let attachments = dependencies.attachmentsDirectory else {
            throw AttachmentService.AttachmentServiceError.applicationSupportUnavailable
        }
        let target = attachments.deletingLastPathComponent()
            .appendingPathComponent("RestoreSafety", isDirectory: true)
            .appendingPathComponent("\(prefix)\(UUID().uuidString).ftbackup")
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
        }.value
        return target
    }

    /// Löscht alle Finanzdaten dieses Macs. Vorher entsteht automatisch eine
    /// vollständige Sicherheitskopie; ohne sie wird nichts gelöscht. Der
    /// Bank-Schlüssel im Schlüsselbund bleibt (eigene Aktion unter Konten).
    func deleteAllData() async {
        guard !isBusyWithData else { return }
        isRestoring = true
        dataMessage = nil
        defer { isRestoring = false }
        var safetyURL: URL?
        do {
            let dependencies = dependencies
            try await dependencies.bankSyncCoordinator.runExclusively {
                safetyURL = try await Self.writeSafetyBackup(prefix: "FinanceTracker-vor-Loeschen-", dependencies: dependencies)
                try await dependencies.cloudSyncCoordinator.disconnectBeforeReset(dependencies: dependencies)
                dependencies.undoService.removeAll()
                try await LocalDataResetService(dependencies: dependencies).wipe()
            }
            lastSafetyBackupURL = safetyURL
            await notificationRefresher.clear()
            dataMessage = String(localized: "Alle Daten wurden gelöscht. Der vorherige Stand ist als Sicherheitskopie gespeichert.")
        } catch {
            lastSafetyBackupURL = safetyURL
            dataMessage = safetyURL == nil
                ? String(localized: "Löschen abgebrochen, es wurde nichts entfernt: \(error.localizedDescription)")
                : String(localized: "Löschen fehlgeschlagen: \(error.localizedDescription)")
                    + " " + String(localized: "Der vorherige Stand ist als Sicherheitskopie gespeichert.")
        }
    }

    func prepareRestore(from url: URL) async {
        guard !isBusyWithData else { return }
        isRestoring = true
        dataMessage = nil
        preparedRestore = nil
        lockedRestore = nil
        restorePasswordError = nil
        defer { isRestoring = false }
        do {
            let loaded: (prepared: PreparedBackupRestore?, locked: Data?) = try await Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard let size, size <= BackupRestoreService.maxArchiveBytes + BackupEncryption.overhead else {
                    throw BackupError.invalidRestore(String(localized: "Backup-Datei ist zu groß."))
                }
                let data = try Data(contentsOf: url)
                // Ein geschütztes Backup wird erst mit Passwort geprüft.
                if BackupEncryption.isEncrypted(data) { return (nil, data) }
                return (try BackupRestoreService.prepare(data), nil)
            }.value
            preparedRestore = loaded.prepared
            lockedRestore = loaded.locked.map { LockedBackup(fileName: url.lastPathComponent, data: $0) }
        } catch { dataMessage = String(localized: "Backup wurde nicht übernommen: \(error.localizedDescription)") }
    }

    /// Öffnet das wartende Backup mit dem Passwort und prüft es wie jedes
    /// andere. Liefert `true`, wenn es zur Bestätigung bereitsteht.
    func unlockRestore(password: String) async -> Bool {
        guard !isUnlockingRestore, let locked = lockedRestore else { return false }
        isUnlockingRestore = true
        restorePasswordError = nil
        defer { isUnlockingRestore = false }
        do {
            let data = locked.data
            preparedRestore = try await Task.detached(priority: .userInitiated) {
                try BackupRestoreService.prepare(BackupEncryption.decrypt(data, password: password))
            }.value
            lockedRestore = nil
            return true
        } catch let error as BackupEncryptionError {
            // Eingabefehler: bleibt im Passwort-Dialog, das Backup wartet weiter.
            restorePasswordError = error.localizedDescription
            return false
        } catch {
            lockedRestore = nil
            dataMessage = String(localized: "Backup wurde nicht übernommen: \(error.localizedDescription)")
            return false
        }
    }

    func cancelLockedRestore() {
        lockedRestore = nil
        restorePasswordError = nil
    }

    func cancelRestore() { preparedRestore = nil }

    func confirmRestore() async {
        guard !isBusyWithData, let preparedRestore else { return }
        isRestoring = true
        dataMessage = nil
        defer { isRestoring = false; self.preparedRestore = nil }
        var safetyURL: URL?
        do {
            // Sicherheitskopie UND Ersetzen ohne Bankabruf dazwischen: Ein
            // Abruf zwischen Kopie und Ersetzen fehlte in der Kopie, einer
            // während des Ersetzens schriebe alte Buchungen in den
            // wiederhergestellten Bestand.
            let dependencies = dependencies
            try await dependencies.bankSyncCoordinator.runExclusively {
                guard let attachments = dependencies.attachmentsDirectory else {
                    throw AttachmentService.AttachmentServiceError.applicationSupportUnavailable
                }
                safetyURL = try await Self.writeSafetyBackup(prefix: "FinanceTracker-", dependencies: dependencies)
                try await dependencies.backupRestoreService.replace(with: preparedRestore, attachmentsDirectory: attachments)
            }
            let catalog = SystemCatalogSeeder(dependencies: dependencies)
            catalog.adoptCatalog(of: preparedRestore.backup)
            await catalog.repairRestoredData()
            dependencies.undoService.removeAll()
            dependencies.changeTracker.markChanged()
            lastSafetyBackupURL = safetyURL
            dataMessage = String(localized: "Backup wiederhergestellt. Der vorherige Stand ist als Sicherheitskopie gespeichert.")
        } catch {
            lastSafetyBackupURL = safetyURL
            let failure = String(localized: "Wiederherstellung fehlgeschlagen: \(error.localizedDescription)")
            dataMessage = safetyURL == nil
                ? failure
                : failure + " " + String(localized: "Der vorherige Stand ist als Sicherheitskopie gespeichert.")
        }
    }

    var baseCurrency: CurrencyCode { dependencies.baseCurrency }

    // MARK: - Mitteilungen (P1, Opt-in, lokal, lesend)

    private(set) var notificationsEnabled: Bool
    private(set) var isUpdatingNotifications = false
    private(set) var notificationMessage: String?

    // MARK: - Wechselkurse (EZB, #19/#35)

    private(set) var fxSnapshot: FXRateSnapshot?
    private(set) var fxIsLoading = false

    init(
        dependencies: Dependencies,
        notificationService: any LocalNotificationScheduling = LocalNotificationService()
    ) {
        self.dependencies = dependencies
        self.notificationService = notificationService
        let refresher = LocalNotificationRefresher(dependencies: dependencies, service: notificationService)
        self.notificationRefresher = refresher
        self.notificationsEnabled = refresher.isEnabled
        self.cashWithdrawalTargetAccountID = dependencies.preferences.cashWithdrawalTargetAccountID
        self.automaticBankSyncEnabled = dependencies.preferences.automaticBankSyncEnabled
    }

    // MARK: - Automatischer Bankabruf

    /// Verbundene Banken von selbst abrufen; Änderungen landen sofort in
    /// den Einstellungen.
    var automaticBankSyncEnabled: Bool {
        didSet {
            guard automaticBankSyncEnabled != oldValue else { return }
            dependencies.preferences.setAutomaticBankSyncEnabled(automaticBankSyncEnabled)
        }
    }

    // MARK: - Bargeld-Automatik

    /// Aktive Bargeldkonten als Ziel für erkannte Abhebungen.
    private(set) var cashAccounts: [Account] = []
    private(set) var accountColors = AccountColors()
    private(set) var cashAccountsLoadState: LoadState = .idle

    /// Ziel der Bargeld-Automatik (nil = aus); Änderungen landen sofort in
    /// den Einstellungen.
    var cashWithdrawalTargetAccountID: UUID? {
        didSet {
            guard cashWithdrawalTargetAccountID != oldValue else { return }
            dependencies.preferences.setCashWithdrawalTargetAccountID(cashWithdrawalTargetAccountID)
        }
    }

    func loadCashAccounts() async {
        cashAccountsLoadState = .loading
        let accounts: [Account]
        do {
            accounts = try await dependencies.accountRepository.accounts()
            cashAccountsLoadState = .loaded
        } catch {
            cashAccountsLoadState = .failed(String(localized: "Konten konnten nicht geladen werden."))
            return
        }
        accountColors = AccountColors(accounts)
        cashAccounts = accounts
            .filter { $0.type == .cash && $0.isActive }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        // Ein gelöschtes oder deaktiviertes Zielkonto schaltet die Automatik aus.
        if let target = cashWithdrawalTargetAccountID, !cashAccounts.contains(where: { $0.id == target }) {
            cashWithdrawalTargetAccountID = nil
        }
    }

    /// Lädt den FX-Status für die Anzeige (EZB live → 24h-Cache → statische
    /// Referenzkurse). Blockiert nichts: Der Provider wirft bei
    /// Netzwerkfehlern nicht, sondern liefert den Fallback-Snapshot.
    /// Kein Secret-Logging: Snapshots enthalten nur öffentliche Kurse.
    func loadFXRates() async {
        await fetchFXRates(forceRefresh: false)
    }

    /// Explicit user refresh bypasses the fresh local cache and tries the ECB feed.
    func refreshFXRates() async {
        await fetchFXRates(forceRefresh: true)
    }

    private func fetchFXRates(forceRefresh: Bool) async {
        guard !fxIsLoading else { return }
        fxIsLoading = true
        defer { fxIsLoading = false }
        fxSnapshot = forceRefresh
            ? await dependencies.fxRateProvider.refresh()
            : await dependencies.fxRateProvider.snapshot()
    }

    /// Schaltet den Opt-in um. Aktivieren fragt die System-Freigabe an und
    /// zeigt gleich, was gerade ansteht; danach hält die App die Hinweise von
    /// selbst aktuell (`LocalNotificationRefresher`). Deaktivieren löscht sie.
    func setNotificationsEnabled(_ enabled: Bool) async {
        guard !isUpdatingNotifications else { return }
        isUpdatingNotifications = true
        notificationMessage = nil
        defer { isUpdatingNotifications = false }

        if enabled {
            let granted = await notificationService.requestAuthorization()
            guard granted else {
                defaults.set(false, forKey: LocalNotificationRefresher.enabledKey)
                notificationsEnabled = false
                notificationMessage = String(localized: "Mitteilungen wurden im System nicht erlaubt. Bitte in den Systemeinstellungen freigeben.")
                return
            }
            defaults.set(true, forKey: LocalNotificationRefresher.enabledKey)
            notificationsEnabled = true
            do {
                try await notificationRefresher.refresh()
            } catch {
                notificationMessage = String(localized: "Hinweise konnten nicht aktualisiert werden.")
            }
        } else {
            defaults.set(false, forKey: LocalNotificationRefresher.enabledKey)
            notificationsEnabled = false
            await notificationRefresher.clear()
        }
    }
}
