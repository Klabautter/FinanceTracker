import Foundation

/// `AppPreferences` auf UserDefaults: Schlüssel bleiben stabil, Werte sind
/// keine Secrets.
final class UserDefaultsAppPreferences: AppPreferences, @unchecked Sendable {
    static let cashWithdrawalTargetKey = "cashWithdrawalTargetAccountID"
    static let automaticBankSyncKey = "automaticBankSyncEnabled"
    static let iCloudSyncKey = "iCloudSyncEnabled"
    static let iCloudBankCredentialsSyncKey = "iCloudBankCredentialsSyncEnabled"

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
}
