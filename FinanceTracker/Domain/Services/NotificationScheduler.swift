import Foundation

/// Art einer lokal geplanten Mitteilung (lesend, opt-in, kein Hintergrund-
/// Sync der Bank ohne Consent).
enum LocalNotificationKind: String, Sendable, Hashable, CaseIterable {
    case budgetWarning80
    case budgetExceeded100
    case commitmentDueSoon
    case syncIssue
    case consentExpiring
}

/// Rein berechnete, noch nicht übermittelte Mitteilung. Die Übermittlung
/// (`UNUserNotificationCenter`) liegt an der App-Grenze
/// (`App/LocalNotificationService`), hier entsteht nur Inhalt + stabile ID.
/// Die ID steht für den Anlass (Budget und Zeitraum, Zahlung und Termin):
/// Zu jedem Anlass gibt es einen Hinweis.
struct PendingLocalNotification: Sendable, Hashable, Identifiable {
    let id: String
    let kind: LocalNotificationKind
    let title: String
    let body: String
    /// Zustellzeitpunkt; `nil` = sofort.
    var fireDate: Date? = nil
}

/// Leichter Sync-Hinweis (kein Bank-Call, nur lokale Einstufung, z. B.
/// abgelaufene/blockierte Connection).
struct NotificationSyncIssue: Sendable, Hashable {
    let connectionID: UUID
    let providerDisplayName: String

    init(connectionID: UUID, providerDisplayName: String) {
        self.connectionID = connectionID
        self.providerDisplayName = providerDisplayName
    }
}

/// Reine, testbare Scheduler-Regeln (Sendable, kein Singleton):
/// - Budget 80 % (Warnung) / 100 % (überschritten) über dieselbe
///   `BudgetProgress`-Semantik wie Budgets/Analytics/Forecast (#28).
/// - Fixkosten drei Tage vor dem Termin um 10 Uhr, im Voraus eingeplant;
///   ist dieser Zeitpunkt vorbei, sofort (aktive Commitments mit
///   `nextExpectedDate`).
/// - Sync-Fehler als lokale Hinweise, mit dem Zusatz, dass ohne Zustimmung
///   kein Hintergrund-Sync stattfindet (#15 read-only).
struct NotificationScheduler: Sendable {
    /// Warnschwelle als Decimal (kein Double für Geld-/Schwellenlogik).
    var budgetWarningFraction: Decimal
    var commitmentDueWithinDays: Int

    init(budgetWarningFraction: Decimal = Decimal(string: "0.8")!, commitmentDueWithinDays: Int = 3) {
        self.budgetWarningFraction = budgetWarningFraction
        self.commitmentDueWithinDays = commitmentDueWithinDays
    }

    func makeNotifications(
        budgetProgresses: [BudgetProgress],
        commitments: [RecurringCommitment],
        syncIssues: [NotificationSyncIssue],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [PendingLocalNotification] {
        var result: [PendingLocalNotification] = []
        result.append(contentsOf: budgetNotifications(for: budgetProgresses, calendar: calendar))
        result.append(contentsOf: commitmentNotifications(for: commitments, now: now, calendar: calendar))
        result.append(contentsOf: syncIssues.map(syncNotification(for:)))
        return result
    }

    // MARK: - Budgets

    private func budgetNotifications(for progresses: [BudgetProgress], calendar: Calendar) -> [PendingLocalNotification] {
        var result: [PendingLocalNotification] = []
        for progress in progresses {
            let limit = progress.effectiveLimit
            guard limit > 0 else { continue }
            let name = progress.budget.name
            let occasion = "\(progress.budget.id.uuidString)-\(dayKey(progress.period.start, calendar: calendar))"
            if progress.spent >= limit {
                result.append(PendingLocalNotification(
                    id: "budget-exceeded-\(occasion)",
                    kind: .budgetExceeded100,
                    title: String(localized: "Budget überschritten"),
                    body: String(localized: "„\(name)“ hat das Limit erreicht.")
                ))
            } else if progress.spent >= limit * budgetWarningFraction {
                let percent = warningPercentLabel
                result.append(PendingLocalNotification(
                    id: "budget-warning-\(occasion)",
                    kind: .budgetWarning80,
                    title: String(localized: "Budget fast ausgeschöpft"),
                    body: String(localized: "„\(name)“ ist zu \(percent) ausgeschöpft.")
                ))
            }
        }
        return result
    }

    private var warningPercentLabel: String {
        let percent = (NSDecimalNumber(decimal: budgetWarningFraction).doubleValue * 100).rounded()
        return "\(Int(percent)) %"
    }

    // MARK: - Fixkosten

    private func commitmentNotifications(
        for commitments: [RecurringCommitment],
        now: Date,
        calendar: Calendar
    ) -> [PendingLocalNotification] {
        let startToday = calendar.startOfDay(for: now)
        return commitments.compactMap { commitment in
            guard commitment.status == .active else { return nil }
            guard let due = commitment.nextExpectedDate else { return nil }
            let days = calendar.dateComponents([.day], from: startToday, to: calendar.startOfDay(for: due)).day ?? Int.max
            guard days >= 0 else { return nil }
            let reminder = calendar.date(byAdding: .day, value: -commitmentDueWithinDays, to: calendar.startOfDay(for: due))
                .flatMap { calendar.date(bySettingHour: 10, minute: 0, second: 0, of: $0) }
            let fireDate = reminder.flatMap { $0 > now ? $0 : nil }
            let title = commitment.direction == .expense ? String(localized: "Fixkosten fällig") : String(localized: "Wiederkehrende Einnahme erwartet")
            let body: String
            switch fireDate == nil ? days : commitmentDueWithinDays {
            case 0: body = String(localized: "„\(commitment.name)“ ist heute fällig.")
            case 1: body = String(localized: "„\(commitment.name)“ ist morgen fällig.")
            case let days: body = String(localized: "„\(commitment.name)“ ist in \(days) Tagen fällig.")
            }
            return PendingLocalNotification(
                id: "commitment-due-\(commitment.id.uuidString)-\(dayKey(due, calendar: calendar))",
                kind: .commitmentDueSoon,
                title: title,
                body: body,
                fireDate: fireDate
            )
        }
    }

    // MARK: - Bankzugang läuft ab

    static let consentReminderIDPrefix = "consent-"

    /// Terminierte Erinnerungen vor dem Ablauf der Bank-Zustimmung: sieben
    /// Tage vorher und am Ablauftag, jeweils um 10 Uhr. Nur künftige
    /// Termine; ein bereits abgelaufener Zugang läuft über `syncIssue`.
    func consentReminders(
        for connections: [Connection],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [PendingLocalNotification] {
        connections.flatMap { connection -> [PendingLocalNotification] in
            guard connection.status == .active, let expiry = connection.consentExpiresAt else { return [] }
            let expiryDay = calendar.startOfDay(for: expiry)
            let name = connection.displayName
            let candidates: [(days: Int, body: String)] = [
                (7, String(localized: "Der Lesezugriff auf „\(name)“ läuft in 7 Tagen ab. Erneuere ihn in FinanceTracker unter Konten, damit der Abruf weiterläuft.")),
                (0, String(localized: "Der Lesezugriff auf „\(name)“ läuft heute ab. Erneuere ihn in FinanceTracker unter Konten."))
            ]
            return candidates.compactMap { candidate in
                guard let day = calendar.date(byAdding: .day, value: -candidate.days, to: expiryDay),
                      let fireDate = calendar.date(bySettingHour: 10, minute: 0, second: 0, of: day),
                      fireDate > now, fireDate < expiry || candidate.days == 0 else { return nil }
                return PendingLocalNotification(
                    id: "\(Self.consentReminderIDPrefix)\(connection.id.uuidString)-\(dayKey(expiry, calendar: calendar))-\(candidate.days)",
                    kind: .consentExpiring,
                    title: String(localized: "Bankzugang läuft ab"),
                    body: candidate.body,
                    fireDate: fireDate
                )
            }
        }
    }

    // MARK: - Sync

    /// ID-Präfix der Bankstörungen: Sie haben keinen Termin und dürfen sich
    /// nach einer Behebung erneut melden.
    static let syncIssueIDPrefix = "sync-"

    private func syncNotification(for issue: NotificationSyncIssue) -> PendingLocalNotification {
        PendingLocalNotification(
            id: "\(Self.syncIssueIDPrefix)\(issue.connectionID.uuidString)",
            kind: .syncIssue,
            title: String(localized: "Bank-Sync braucht Aufmerksamkeit"),
            body: String(localized: "„\(issue.providerDisplayName)“ konnte nicht synchronisiert werden. Öffne die App und erneuere den Zugang: ohne deine Zustimmung findet kein Hintergrund-Sync statt.")
        )
    }

    private func dayKey(_ date: Date, calendar: Calendar) -> String {
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(day.year ?? 0)-\(day.month ?? 0)-\(day.day ?? 0)"
    }
}
