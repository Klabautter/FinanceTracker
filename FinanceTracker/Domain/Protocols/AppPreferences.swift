import Foundation

/// Nutzereinstellungen außerhalb der Datenbank (kein Backup-Inhalt, kein
/// Singleton: wird über `AppDependencies` verdrahtet).
protocol AppPreferences: Sendable {
    /// Bargeldkonto, dem erkannte Abhebungen automatisch gutgeschrieben
    /// werden. `nil` = Automatik aus.
    var cashWithdrawalTargetAccountID: UUID? { get }
    func setCashWithdrawalTargetAccountID(_ id: UUID?)
    /// Verbundene Banken beim Öffnen der App und danach in Abständen von
    /// selbst abrufen. Standard: an.
    var automaticBankSyncEnabled: Bool { get }
    func setAutomaticBankSyncEnabled(_ enabled: Bool)
    /// Ende-zu-Ende-verschlüsselter iCloud-Sync zwischen Mac und iPhone.
    /// Standard: aus (explizites Opt-in).
    var iCloudSyncEnabled: Bool { get }
    func setICloudSyncEnabled(_ enabled: Bool)
    /// Enable-Banking-Zugangsdaten über den iCloud-Schlüsselbund zwischen
    /// eigenen Geräten teilen (wirkt nur bei aktivem iCloud-Sync). Standard: an.
    var iCloudBankCredentialsSyncEnabled: Bool { get }
    func setICloudBankCredentialsSyncEnabled(_ enabled: Bool)
    /// Betrag, den der Nutzer je Zeitraum im Plan ausgeben möchte; gilt, bis
    /// er ihn ändert. Mit Währung gespeichert: Wechselt die Basiswährung,
    /// gilt der Betrag als nicht gesetzt. `nil` = kein eigener Betrag.
    /// Wird bei aktivem iCloud-Sync verschlüsselt mit übertragen.
    var plannedSpending: Money? { get }
    /// Letzte Änderung des Betrags samt Zeitpunkt, auch wenn er entfernt
    /// wurde. `nil` = auf diesem Gerät noch nie festgelegt.
    var plannedSpendingChange: PlannedSpendingChange? { get }
    func setPlannedSpendingChange(_ change: PlannedSpendingChange)
}

extension AppPreferences {
    func setPlannedSpending(_ amount: Money?) {
        setPlannedSpendingChange(PlannedSpendingChange(amount: amount, changedAt: Date()))
    }
}

/// Festgelegter oder entfernter (`amount == nil`) Planbetrag. Der Zeitpunkt
/// entscheidet beim iCloud-Sync, welches Gerät den neueren Stand hat.
struct PlannedSpendingChange: Equatable, Sendable {
    let amount: Money?
    let changedAt: Date
}

/// Flüchtige Variante für Tests und Previews.
final class InMemoryAppPreferences: AppPreferences, @unchecked Sendable {
    private let lock = NSLock()
    private var cashTarget: UUID?
    private var automaticBankSync: Bool
    private var iCloudSync: Bool
    private var iCloudBankCredentialsSync: Bool
    private var spendingChange: PlannedSpendingChange?

    init(
        cashWithdrawalTargetAccountID: UUID? = nil,
        automaticBankSyncEnabled: Bool = true,
        iCloudSyncEnabled: Bool = false,
        iCloudBankCredentialsSyncEnabled: Bool = true,
        plannedSpending: Money? = nil
    ) {
        cashTarget = cashWithdrawalTargetAccountID
        automaticBankSync = automaticBankSyncEnabled
        iCloudSync = iCloudSyncEnabled
        iCloudBankCredentialsSync = iCloudBankCredentialsSyncEnabled
        spendingChange = plannedSpending.map { PlannedSpendingChange(amount: $0, changedAt: Date()) }
    }

    var cashWithdrawalTargetAccountID: UUID? {
        lock.lock(); defer { lock.unlock() }
        return cashTarget
    }

    func setCashWithdrawalTargetAccountID(_ id: UUID?) {
        lock.lock(); defer { lock.unlock() }
        cashTarget = id
    }

    var automaticBankSyncEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return automaticBankSync
    }

    func setAutomaticBankSyncEnabled(_ enabled: Bool) {
        lock.lock(); defer { lock.unlock() }
        automaticBankSync = enabled
    }

    var iCloudSyncEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return iCloudSync
    }

    func setICloudSyncEnabled(_ enabled: Bool) {
        lock.lock(); defer { lock.unlock() }
        iCloudSync = enabled
    }

    var iCloudBankCredentialsSyncEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return iCloudBankCredentialsSync
    }

    func setICloudBankCredentialsSyncEnabled(_ enabled: Bool) {
        lock.lock(); defer { lock.unlock() }
        iCloudBankCredentialsSync = enabled
    }

    var plannedSpending: Money? {
        lock.lock(); defer { lock.unlock() }
        return spendingChange?.amount
    }

    var plannedSpendingChange: PlannedSpendingChange? {
        lock.lock(); defer { lock.unlock() }
        return spendingChange
    }

    func setPlannedSpendingChange(_ change: PlannedSpendingChange) {
        lock.lock(); defer { lock.unlock() }
        spendingChange = change
    }
}
