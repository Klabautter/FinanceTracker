import Foundation

/// Ein Aufruf des Kurzbefehls „Kartenzahlung erfassen“ mit den empfangenen
/// Werten und dem Ergebnis. Kurzbefehle zeigen Fehler nur flüchtig; das
/// Protokoll macht sichtbar, ob und womit die App erreicht wurde.
/// Bleibt lokal auf dem Gerät (kein Sync, kein Export).
struct WalletCaptureEntry: Identifiable, Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        /// Angekommen, aber noch ohne Ergebnis. Bleibt es dabei, wurde der
        /// Aufruf vom System abgebrochen.
        case received
        case recorded
        case duplicate
        case alreadyConfirmed
        case ignored
        /// Kein Konto zu dieser Karte; wird nach der Zuordnung nachgebucht.
        case unknownCard
        case missingCard
        case accountNotFound
        case accountInactive
        case invalidAmount
        case failed
    }

    let id: UUID
    let receivedAt: Date
    let cardTitle: String?
    let merchant: String?
    let amountText: String?
    let notificationText: String?
    var status: Status
    var accountName: String?
}

/// Vom Nutzer festgelegtes Konto zu einem Kartennamen aus Wallet.
struct WalletCardLink: Codable, Equatable, Sendable {
    let cardTitle: String
    let accountID: UUID

    /// Vergleichsschlüssel ohne Groß-/Kleinschreibung, Akzente und Satzzeichen.
    static func key(_ title: String) -> String {
        WalletAccountMatcher.compactAlphanumeric(title)
    }
}
