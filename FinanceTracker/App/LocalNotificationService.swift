import Foundation
import UserNotifications

/// Plattform-Anbindung für lokale Mitteilungen (Opt-in, lesend).
///
/// Die Regel-Auswertung (`NotificationScheduler`, Domain) bleibt rein und
/// testbar; hier liegt nur die `UserNotifications`-Übermittlung an der
/// App-Grenze (#9: `#if os` nur hier, nicht in Domain/Data).
protocol LocalNotificationScheduling: Sendable {
    /// Fragt die System-Freigabe an (nur nach explizitem Opt-in aufgerufen).
    func requestAuthorization() async -> Bool
    /// Ersetzt alles Eingeplante durch die übergebenen Hinweise und stellt
    /// Hinweise ohne Zeitpunkt sofort zu. Bereits Zugestelltes bleibt.
    /// Liefert die IDs der Hinweise, die das System angenommen hat; ohne
    /// Freigabe in den Systemeinstellungen ist das keiner.
    func replaceScheduled(with notifications: [PendingLocalNotification]) async -> Set<PendingLocalNotification.ID>
    /// Nimmt Eingeplantes und Zugestelltes zurück.
    func clearAll() async
}

struct LocalNotificationService: LocalNotificationScheduling, Sendable {
    func requestAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        } catch {
            return false
        }
    }

    func replaceScheduled(with notifications: [PendingLocalNotification]) async -> Set<PendingLocalNotification.ID> {
        let center = UNUserNotificationCenter.current()
        // Nur Terminierte: Ein gerade zugestellter Hinweis ohne Zeitpunkt darf
        // nicht verloren gehen.
        let scheduled = await center.pendingNotificationRequests().filter { $0.trigger != nil }
        center.removePendingNotificationRequests(withIdentifiers: scheduled.map(\.identifier))
        switch await center.notificationSettings().authorizationStatus {
        case .notDetermined, .denied: return []
        default: break
        }
        var accepted: Set<PendingLocalNotification.ID> = []
        for notification in notifications {
            let content = UNMutableNotificationContent()
            content.title = notification.title
            content.body = notification.body
            content.sound = .default
            var trigger: UNNotificationTrigger?
            if let fireDate = notification.fireDate, fireDate > Date() {
                let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
                trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
            }
            let request = UNNotificationRequest(
                identifier: notification.id,
                content: content,
                trigger: trigger
            )
            do {
                try await center.add(request)
                accepted.insert(notification.id)
            } catch {
                // Abgelehnt: fehlt in `accepted` und kommt beim nächsten Lauf wieder.
            }
        }
        return accepted
    }

    func clearAll() async {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }
}
