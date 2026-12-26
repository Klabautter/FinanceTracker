import Foundation
import os

/// Koordiniert den Ende-zu-Ende-verschlüsselten iCloud-Sync für die UI und
/// den App-Lebenszyklus (kein Singleton: eine Instanz pro `AppDependencies`).
@MainActor
@Observable
final class CloudSyncCoordinator {
    typealias Dependencies = any HasAccountRepository & HasBankSyncCoordinator & HasBudgetRepository & HasCategoryRepository & HasChangeTracker & HasConnectionRepository & HasEnableBankingCredentialStore & HasImportBatchRepository & HasMerchantRepository & HasPreferences & HasRecurringCommitmentRepository & HasRuleRepository & HasSharedExpenseShareRepository & HasTagRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionCollectionOverrideRepository & HasTransactionCollectionRepository & HasTransactionRepository & HasTransactionSplitRepository
    typealias BankAndCloudDependencies = any HasAccountRepository & HasBankProviderFactory & HasBankSyncCoordinator & HasBaseCurrency & HasBudgetRepository & HasCategoryRepository & HasChangeTracker & HasConnectionRepository & HasEnableBankingCredentialStore & HasImportBatchRepository & HasMerchantRepository & HasPreferences & HasRecurringCommitmentRepository & HasRuleRepository & HasSharedExpenseShareRepository & HasTagRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionCollectionOverrideRepository & HasTransactionCollectionRepository & HasTransactionRepository & HasTransactionSplitRepository

    private nonisolated static let logger = Logger(subsystem: "de.klabautter.FinanceTracker", category: "cloud-sync")

    private(set) var status: CloudSyncStatus = .disabled
    private(set) var isEnabled: Bool = false
    private(set) var syncBankCredentialsEnabled: Bool = true
    private(set) var lastSyncedAt: Date?
    private(set) var lastSummary: SyncSummary?
    /// Ein selbst gestarteter Bankabruf läuft, samt dem iCloud-Abgleich davor.
    private(set) var isRefreshingBanks = false

    @ObservationIgnored private let stateStore: SyncStateStore
    @ObservationIgnored private let keyStore: any SyncKeyStoring
    @ObservationIgnored private let transport: any CloudSyncTransporting

    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var isSyncing = false
    /// Wartet auf das Ende eines laufenden Abgleichs (`waitUntilIdle`).
    @ObservationIgnored private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    /// Verhindert eine Rückkopplung, wenn der Sync selbst `changeTracker.markChanged()`
    /// nach dem Einspielen entfernter Daten aufruft.
    @ObservationIgnored private var lastRevisionFromRemoteSync: Int?

    nonisolated init(
        stateStore: SyncStateStore = SyncStateStore(),
        keyStore: any SyncKeyStoring = KeychainSyncKeyStore(),
        transport: (any CloudSyncTransporting)? = nil
    ) {
        self.stateStore = stateStore
        self.keyStore = keyStore
        self.transport = transport ?? CloudKitSyncTransport(stateStore: stateStore)
    }

    func configure(with dependencies: Dependencies) async {
        isEnabled = dependencies.preferences.iCloudSyncEnabled
        syncBankCredentialsEnabled = dependencies.preferences.iCloudBankCredentialsSyncEnabled
        let savedState = await stateStore.load()
        lastSyncedAt = savedState.lastSyncedAt
        status = isEnabled ? .idle(lastSyncedAt: lastSyncedAt) : .disabled
    }

    func startIfEnabled(dependencies: Dependencies) async {
        await configure(with: dependencies)
        guard isEnabled else { return }
        await syncNow(dependencies: dependencies)
    }

    func setEnabled(_ enabled: Bool, dependencies: Dependencies) async {
        dependencies.preferences.setICloudSyncEnabled(enabled)
        isEnabled = enabled
        debounceTask?.cancel()
        debounceTask = nil

        if !enabled {
            status = .disabled
            await transport.stop()
            return
        }

        await syncNow(dependencies: dependencies)
    }

    /// Trennt dieses Gerät vom Sync, bevor lokal alles gelöscht wird. Sonst
    /// ginge das Löschen als Änderung an alle anderen Geräte.
    func disconnectBeforeReset(dependencies: Dependencies) async throws {
        await setEnabled(false, dependencies: dependencies)
        try await stateStore.reset()
        lastSyncedAt = nil
    }

    func setSyncBankCredentialsEnabled(_ enabled: Bool, dependencies: Dependencies) async {
        dependencies.preferences.setICloudBankCredentialsSyncEnabled(enabled)
        syncBankCredentialsEnabled = enabled
        guard isEnabled else { return }
        if enabled {
            await syncBankCredentials(dependencies: dependencies)
        } else {
            let store = dependencies.enableBankingCredentialStore
            await Task.detached(priority: .utility) {
                store.deleteCloudKeychainCopy()
            }.value
        }
    }

    /// Reagiert auf lokale Datenänderungen mit 3 s Debounce.
    func handleLocalChange(revision: Int, dependencies: Dependencies) {
        guard isEnabled else { return }
        if revision == lastRevisionFromRemoteSync { return }
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            await self.syncNow(dependencies: dependencies)
        }
    }

    /// Synchronisiert still mit iCloud, sofern aktiviert. Ist iCloud-Sync
    /// ausgeschaltet oder läuft bereits ein Sync, kehrt der Aufruf sofort
    /// ohne Fehler oder Nebeneffekte zurück (z. B. für Pull-to-Refresh).
    func syncIfEnabled(dependencies: Dependencies) async {
        guard isEnabled, !isSyncing else { return }
        await syncNow(dependencies: dependencies)
    }

    /// Gemeinsamer Aktualisierungs-Ablauf für „Alle aktualisieren“:
    /// Synchronisiert zuerst iCloud (sofern aktiviert), ruft dann alle Banken ab
    /// und schiebt neu geladene Buchungen direkt wieder in die iCloud. Ohne
    /// aktiviertes iCloud-Sync läuft ausschließlich der reguläre Bankabruf.
    func syncWithBanks(
        trigger: BankSyncPolicy.Trigger,
        dependencies: BankAndCloudDependencies
    ) async {
        if trigger == .manual { isRefreshingBanks = true }
        defer { if trigger == .manual { isRefreshingBanks = false } }
        // Erst den iCloud-Stand holen, auch wenn gerade ein Abgleich läuft:
        // Nur so sieht dieses Gerät, dass das andere die Banken eben erst
        // abgerufen hat, und lässt sie in Ruhe (Abruflimit der Banken).
        await waitUntilIdle()
        await syncIfEnabled(dependencies: dependencies)
        let summary = await dependencies.bankSyncCoordinator.syncAll(
            trigger: trigger,
            dependencies: dependencies
        )
        if isEnabled, let summary, summary.importedCount + summary.updatedCount > 0 {
            await syncIfEnabled(dependencies: dependencies)
        }
    }

    func syncNow(dependencies: Dependencies) async {
        guard isEnabled, !isSyncing else { return }
        isSyncing = true
        status = .syncing
        defer {
            isSyncing = false
            let waiters = idleWaiters
            idleWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        if syncBankCredentialsEnabled {
            await syncBankCredentials(dependencies: dependencies)
        }

        let engine = CloudSyncEngine(
            dependencies: dependencies,
            stateStore: stateStore,
            keyStore: keyStore,
            transport: transport,
            onRemoteDataApplied: { [weak self, dependencies] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    dependencies.changeTracker.markChanged()
                    self.lastRevisionFromRemoteSync = dependencies.changeTracker.revision
                }
            }
        )

        do {
            let summary: SyncSummary? = try await dependencies.bankSyncCoordinator.runExclusively {
                // Beim Warten abgeschaltet (z. B. „Alle Daten löschen“).
                guard await self.isEnabled else { return nil }
                return try await engine.synchronize()
            }
            guard let summary else {
                status = .disabled
                return
            }
            lastSummary = summary
            let savedState = await stateStore.load()
            lastSyncedAt = savedState.lastSyncedAt
            if summary.unreadableRemoteRecords > 0 {
                // Der Abgleich lief durch, aber einzelne Datensätze fehlen noch:
                // sichtbar melden statt als Erfolg ausweisen.
                status = .failed(CloudKitSyncTransport.userFacingErrorMessage(
                    for: CloudKitSyncTransportError.unreadableRecords(count: summary.unreadableRemoteRecords)
                ))
            } else {
                status = .idle(lastSyncedAt: lastSyncedAt)
            }
        } catch let error as CloudSyncEngineError {
            switch error {
            case .unavailable(let reason):
                status = .unavailable(reason)
            }
        } catch let error as SyncKeyStoreError {
            Self.logger.error("iCloud-Sync-Schlüsselbundfehler: \(String(reflecting: error), privacy: .private)")
            status = .failed(error.localizedDescription)
        } catch let error as SyncEncryptionError {
            Self.logger.error("iCloud-Sync-Entschlüsselung fehlgeschlagen: \(String(reflecting: error), privacy: .private)")
            status = .failed(error.localizedDescription)
        } catch {
            let nsError = error as NSError
            Self.logger.error("iCloud-Sync fehlgeschlagen: domain=\(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public)")
            status = .failed(CloudKitSyncTransport.userFacingErrorMessage(for: error))
        }
    }

    /// Kehrt zurück, sobald kein Abgleich mehr läuft.
    func waitUntilIdle() async {
        guard isSyncing else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    private func syncBankCredentials(dependencies: Dependencies) async {
        let store = dependencies.enableBankingCredentialStore
        await Task.detached(priority: .utility) {
            do {
                _ = try store.pullFromCloudKeychainIfNeeded()
                try store.pushToCloudKeychainIfPresent()
            } catch {
                // Bank-Schlüssel-Sync blockiert den Daten-Sync nicht; Fehler wird geloggt.
                Self.logger.error("Enable-Banking-Schlüsselbund-Sync fehlgeschlagen: \(String(reflecting: error), privacy: .private)")
            }
        }.value
    }
}
