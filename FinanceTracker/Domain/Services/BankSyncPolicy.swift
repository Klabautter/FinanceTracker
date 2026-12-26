import Foundation

/// Entscheidet, welche Bankverbindungen ein Sammelabruf anfasst (rein, kein
/// I/O, kein Singleton).
///
/// Banken erlauben ohne anwesenden Nutzer meist nur etwa vier Abrufe pro Tag
/// und Konto (PSD2 RTS Art. 36 Abs. 5), und Mac und iPhone teilen sich
/// dieses Kontingent. Der automatische Abruf läuft deshalb höchstens etwa
/// dreimal am Tag (8 h Abstand), ein Klick fragt eine Bank erst wieder an,
/// wenn ihr letzter Abruf zwei Stunden her ist. Der Zeitpunkt kommt über
/// iCloud auch vom anderen Gerät.
struct BankSyncPolicy: Sendable {
    enum Trigger: Equatable, Sendable {
        /// App-Start, Rückkehr in die App, Zeitprüfung im Hintergrund.
        case automatic
        /// „Alle aktualisieren“ durch den Nutzer.
        case manual
    }

    enum Decision: Equatable, Sendable {
        case sync
        /// Automatik: letzter Abruf oder Fehlversuch liegt zu kurz zurück.
        case notDue
        /// Zustimmung abgelaufen oder widerrufen: erst neu freigeben.
        case needsReauthorization
        /// Kein Abruf möglich oder gewollt (lokal, getrennt, Freigabe offen).
        case notSyncable
    }

    /// Warum ein Abrufversuch gescheitert ist (für die Wartezeit danach).
    enum AttemptFailure: Equatable, Sendable {
        /// Kein Netz (offline, gerade aufgewacht): bald erneut versuchen.
        case offline
        /// Bank oder Anbieter kurz gestört (5xx, 429, unlesbare Antwort).
        case transient
        /// Zugang abgelaufen, widerrufen oder Zugangsdaten fehlen: Von
        /// selbst wird das nicht besser.
        case needsUserAction
    }

    /// Mindestabstand zum letzten erfolgreichen Abruf (Automatik).
    let minimumInterval: TimeInterval = 8 * 60 * 60
    /// Mindestabstand für einen Klick („Alle aktualisieren“, Herunterziehen).
    let manualMinimumInterval: TimeInterval = 2 * 60 * 60
    /// Wartezeit nach dem ersten Fehlversuch (nur Automatik), damit ein
    /// Limit der Bank nicht bei jedem Fensterwechsel erneut getroffen wird.
    let retryInterval: TimeInterval = 60 * 60
    /// Wartezeit, wenn nur das Netz fehlte.
    let offlineRetryInterval: TimeInterval = 10 * 60

    /// Wartezeit bis zum nächsten automatischen Versuch. Scheitert eine Bank
    /// wiederholt, gilt der volle Mindestabstand: Auch Fehlversuche zählen
    /// bei der Bank als Abruf. `nil`: von selbst gar nicht mehr.
    func automaticRetryDelay(after failure: AttemptFailure, consecutiveFailures: Int) -> TimeInterval? {
        switch failure {
        case .offline: offlineRetryInterval
        case .transient: consecutiveFailures <= 1 ? retryInterval : max(retryInterval, minimumInterval)
        case .needsUserAction: nil
        }
    }

    /// - Parameter automaticNotBefore: Frühester Zeitpunkt für den nächsten
    ///   automatischen Versuch nach einem Fehlversuch.
    func decision(
        for connection: Connection,
        trigger: Trigger,
        automaticNotBefore: Date? = nil,
        now: Date = Date()
    ) -> Decision {
        guard connection.providerConnectionID != nil else { return .notSyncable }

        switch connection.status {
        case .disconnected, .pendingAuthorization:
            return .notSyncable
        case .expired, .revoked:
            return .needsReauthorization
        case .active:
            break
        }
        if let expiresAt = connection.consentExpiresAt, expiresAt < now {
            return .needsReauthorization
        }

        guard trigger == .automatic else {
            // Eben erst abgerufen (auch vom anderen Gerät): die Bank schonen.
            if let lastSync = connection.lastSuccessfulSyncAt,
               now.timeIntervalSince(lastSync) < manualMinimumInterval {
                return .notDue
            }
            return .sync
        }
        if let lastSync = connection.lastSuccessfulSyncAt,
           now.timeIntervalSince(lastSync) < minimumInterval {
            return .notDue
        }
        if let automaticNotBefore, now < automaticNotBefore {
            return .notDue
        }
        return .sync
    }
}
