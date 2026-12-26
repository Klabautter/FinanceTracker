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
    /// Ein selbst gestarteter Bankabruf läuft, samt dem iCloud-Abgleich davor.
    private(set) var isRefreshingBanks = false

    @ObservationIgnored private let stateStore: SyncStateStore
    @ObservationIgnored private let keyStore: any SyncKeyStoring
    @ObservationIgnored private let transport: any CloudSyncTransporting

    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    /// Der laufende Abgleich samt dem, der wegen `syncRequested` noch folgt.
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    /// Seit dem Start des letzten Laufs wurde ein Abgleich angefordert.
    @ObservationIgnored private var syncRequested = false

    nonisolated init(
        stateStore: SyncStateStore = SyncStateStore(),
        keyStore: any SyncKeyStoring = KeychainSyncKeyStore(),
        transport: (any CloudSyncTransporting)? = nil
    ) {
        self.stateStore = stateStore
        self.keyStore = keyStore
        self.transport = transport ?? CloudKitSyncTransport(stateStore: stateStore)
    }

    /// Liest die gespeicherten Einstellungen. Der Status bleibt dabei stehen:
    /// Ihn ändern nur ein Abgleich und das Ein- oder Ausschalten.
    func configure(with dependencies: Dependencies) async {
        let savedState = await stateStore.load()
        syncBankCredentialsEnabled = dependencies.preferences.iCloudBankCredentialsSyncEnabled
        let enabled = dependencies.preferences.iCloudSyncEnabled
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        lastSyncedAt = savedState.lastSyncedAt
        status = enabled ? .idle(lastSyncedAt: lastSyncedAt) : .disabled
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

        if syncBankCredentialsEnabled {
            await startSharingBankCredentials(dependencies: dependencies)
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
            await startSharingBankCredentials(dependencies: dependencies)
        } else {
            let store = dependencies.enableBankingCredentialStore
            await Task.detached(priority: .utility) {
                store.deleteCloudKeychainCopy()
            }.value
        }
    }

    /// Reagiert auf lokale Datenänderungen mit 3 s Debounce.
    func handleLocalChange(dependencies: Dependencies) {
        guard isEnabled else { return }
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            // Ab hier bricht eine weitere Änderung den Abgleich nicht mehr ab.
            self.debounceTask = nil
            await self.syncNow(dependencies: dependencies)
        }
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
        await syncNow(dependencies: dependencies)
        let summary = await dependencies.bankSyncCoordinator.syncAll(
            trigger: trigger,
            dependencies: dependencies
        )
        if isEnabled, let summary, summary.importedCount + summary.updatedCount > 0 {
            await syncNow(dependencies: dependencies)
        }
    }

    /// Synchronisiert mit iCloud und kehrt nach dem Abgleich zurück; ist
    /// iCloud-Sync ausgeschaltet, sofort. Läuft bereits ein Abgleich, folgt
    /// ihm genau ein weiterer, gleich wie viele Anforderungen dazukommen:
    /// Der laufende hat den lokalen Stand womöglich schon erfasst.
    func syncNow(dependencies: Dependencies) async {
        guard isEnabled else { return }
        syncRequested = true
        status = .syncing
        if syncTask == nil {
            syncTask = Task { await self.runRequestedSyncs(dependencies: dependencies) }
        }
        await syncTask?.value
    }

    private func runRequestedSyncs(dependencies: Dependencies) async {
        defer { syncTask = nil }
        var outcome: CloudSyncStatus?
        while isEnabled, syncRequested {
            syncRequested = false
            outcome = await synchronize(dependencies: dependencies)
        }
        if isEnabled, let outcome { status = outcome }
    }

    /// Ein Durchlauf. `nil`: beim Warten abgeschaltet, nichts abgeglichen.
    private func synchronize(dependencies: Dependencies) async -> CloudSyncStatus? {
        if syncBankCredentialsEnabled {
            await syncBankCredentials(dependencies: dependencies)
        }

        let engine = CloudSyncEngine(
            dependencies: dependencies,
            stateStore: stateStore,
            keyStore: keyStore,
            transport: transport,
            onRemoteDataApplied: { [changeTracker = dependencies.changeTracker] in
                Task { @MainActor in changeTracker.markChangedByCloudSync() }
            }
        )

        do {
            let summary: SyncSummary? = try await dependencies.bankSyncCoordinator.runExclusively {
                // Beim Warten abgeschaltet (z. B. „Alle Daten löschen“).
                guard self.isEnabled else { return nil }
                return try await engine.synchronize()
            }
            guard let summary else { return nil }
            let savedState = await stateStore.load()
            lastSyncedAt = savedState.lastSyncedAt
            if summary.unreadableRemoteRecords > 0 {
                // Der Abgleich lief durch, aber einzelne Datensätze fehlen noch:
                // sichtbar melden statt als Erfolg ausweisen.
                return .failed(CloudKitSyncTransport.userFacingErrorMessage(
                    for: CloudKitSyncTransportError.unreadableRecords(count: summary.unreadableRemoteRecords)
                ))
            }
            return .idle(lastSyncedAt: lastSyncedAt)
        } catch let error as CloudSyncEngineError {
            switch error {
            case .unavailable(let reason):
                return .unavailable(reason)
            }
        } catch let error as SyncKeyStoreError {
            Self.logger.error("iCloud-Sync-Schlüsselbundfehler: \(String(reflecting: error), privacy: .private)")
            return .failed(error.localizedDescription)
        } catch let error as SyncEncryptionError {
            Self.logger.error("iCloud-Sync-Entschlüsselung fehlgeschlagen: \(String(reflecting: error), privacy: .private)")
            return .failed(error.localizedDescription)
        } catch {
            let nsError = error as NSError
            Self.logger.error("iCloud-Sync fehlgeschlagen: domain=\(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public)")
            return .failed(CloudKitSyncTransport.userFacingErrorMessage(for: error))
        }
    }

    private func syncBankCredentials(dependencies: Dependencies) async {
        await accessBankCredentials(dependencies: dependencies) { try $0.syncWithCloudKeychain() }
    }

    private func startSharingBankCredentials(dependencies: Dependencies) async {
        await accessBankCredentials(dependencies: dependencies) { try $0.startSharingWithCloudKeychain() }
    }

    private func accessBankCredentials(
        dependencies: Dependencies,
        _ access: @escaping @Sendable (any EnableBankingCredentialStoring) throws -> Void
    ) async {
        let store = dependencies.enableBankingCredentialStore
        await Task.detached(priority: .utility) {
            do {
                try access(store)
            } catch {
                // Bank-Schlüssel-Sync blockiert den Daten-Sync nicht; Fehler wird geloggt.
                Self.logger.error("Enable-Banking-Schlüsselbund-Sync fehlgeschlagen: \(String(reflecting: error), privacy: .private)")
            }
        }.value
    }
}
