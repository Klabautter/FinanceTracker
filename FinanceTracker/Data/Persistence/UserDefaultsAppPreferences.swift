import Foundation

/// `AppPreferences` auf UserDefaults: Schlüssel bleiben stabil, Werte sind
/// keine Secrets.
final class UserDefaultsAppPreferences: AppPreferences, @unchecked Sendable {
    static let cashWithdrawalTargetKey = "cashWithdrawalTargetAccountID"
    static let automaticBankSyncKey = "automaticBankSyncEnabled"
    static let iCloudSyncKey = "iCloudSyncEnabled"
    static let iCloudBankCredentialsSyncKey = "iCloudBankCredentialsSyncEnabled"
    static let plannedSpendingKey = "plannedSpending"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var cashWithdrawalTargetAccountID: UUID? {
        defaults.string(forKey: Self.cashWithdrawalTargetKey).flatMap(UUID.init(uuidString:))
    }

    func setCashWithdrawalTargetAccountID(_ id: UUID?) {
        if let id {
            defaults.set(id.uuidString, forKey: Self.cashWithdrawalTargetKey)
        } else {
            defaults.removeObject(forKey: Self.cashWithdrawalTargetKey)
        }
    }

    /// Ohne gespeicherten Wert gilt der Standard: an.
    var automaticBankSyncEnabled: Bool {
        defaults.object(forKey: Self.automaticBankSyncKey) as? Bool ?? true
    }

    func setAutomaticBankSyncEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.automaticBankSyncKey)
    }

    /// Ohne gespeicherten Wert gilt der Standard: aus (explizites Opt-in).
    var iCloudSyncEnabled: Bool {
        defaults.object(forKey: Self.iCloudSyncKey) as? Bool ?? false
    }

    func setICloudSyncEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.iCloudSyncKey)
    }

    /// Standard: an (wirkt nur bei aktivem iCloud-Sync).
    var iCloudBankCredentialsSyncEnabled: Bool {
        defaults.object(forKey: Self.iCloudBankCredentialsSyncKey) as? Bool ?? true
    }

    func setICloudBankCredentialsSyncEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.iCloudBankCredentialsSyncKey)
    }

    var plannedSpending: Money? { plannedSpendingChange?.amount }

    /// Betrag (exakter Dezimaltext), Währung und Änderungszeitpunkt in einem
    /// Eintrag, damit nie das eine ohne das andere gilt. Ein entfernter Betrag
    /// behält nur den Zeitpunkt. Unlesbares zählt als nie festgelegt.
    var plannedSpendingChange: PlannedSpendingChange? {
        guard let stored = defaults.dictionary(forKey: Self.plannedSpendingKey) else { return nil }
        let changedAt = stored["changedAt"] as? Date
        guard stored["amount"] != nil || stored["currency"] != nil else {
            return changedAt.map { PlannedSpendingChange(amount: nil, changedAt: $0) }
        }
        guard let text = stored["amount"] as? String,
              let amount = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")), amount > 0,
              let currency = stored["currency"] as? String, !currency.isEmpty else { return nil }
        return PlannedSpendingChange(
            amount: Money(amount: amount, currency: CurrencyCode(currency)),
            changedAt: changedAt ?? .distantPast
        )
    }

    func setPlannedSpendingChange(_ change: PlannedSpendingChange) {
        var stored: [String: Any] = ["changedAt": change.changedAt]
        if let amount = change.amount {
            stored["amount"] = amount.amount.description
            stored["currency"] = amount.currency.rawValue
        }
        defaults.set(stored, forKey: Self.plannedSpendingKey)
    }
}
