import Foundation

/// Hält die Hinweise zu Budgets, fälligen Zahlungen und Bankverbindungen von
/// selbst aktuell: Die App ruft `refresh` nach jeder Datenänderung und nach
/// jedem automatischen Abruf auf. Wertet nur lokale Daten aus, kein
/// Bank-Abruf.
///
/// Jeder Hinweis kommt einmal je Anlass (`PendingLocalNotification.id`).
/// Dafür merkt sich die App je ID den Zustellzeitpunkt; liegt er in der
/// Zukunft, ist der Hinweis erst eingeplant und lässt sich noch ändern.
@MainActor
struct LocalNotificationRefresher {
    typealias Dependencies = any HasBaseCurrency & HasBudgetRepository & HasConnectionRepository & HasFxRateProvider & HasNotificationScheduler & HasRecurringCommitmentRepository & HasTransactionAnnotationRepository & HasTransactionRepository & HasTransactionSplitRepository & HasUserDefaults

    static let enabledKey = "localNotificationsEnabled"
    static let deliveredKey = "localNotificationsDelivered"
    /// So lange bleibt ein Anlass gemerkt: länger als jeder Budgetzeitraum.
    private static let memoryDuration: TimeInterval = 400 * 24 * 3600

    let dependencies: Dependencies
    var service: any LocalNotificationScheduling = LocalNotificationService()

    private var defaults: UserDefaults { dependencies.userDefaults }
    var isEnabled: Bool { defaults.bool(forKey: Self.enabledKey) }

    func refresh(now: Date = Date(), calendar: Calendar = .current) async throws {
        guard isEnabled else { return }
        let current = try await currentNotifications(now: now, calendar: calendar)
        // Während des Lesens ausgeschaltet: nichts mehr zustellen.
        guard isEnabled, !Task.isCancelled else { return }
        // Vormerken ohne Unterbrechung vor der Zustellung: Zwei Läufe
        // gleichzeitig stellen denselben Hinweis so nicht doppelt zu.
        // Gemerkt bleibt nur, was das System angenommen hat.
        let due = takeUndelivered(from: current, now: now)
        let accepted = await service.replaceScheduled(with: due)
        forget(Set(due.map(\.id)).subtracting(accepted))
    }

    /// Alles zurücknehmen und vergessen (ausgeschaltet oder Daten gelöscht).
    func clear() async {
        defaults.removeObject(forKey: Self.deliveredKey)
        await service.clearAll()
    }

    /// Eingeplantes zurückziehen, solange der Demo-Modus läuft. Der nächste
    /// `refresh` plant es neu; bereits Zugestelltes bleibt gemerkt.
    func suspend(now: Date = Date()) async {
        if let stored = defaults.dictionary(forKey: Self.deliveredKey) as? [String: Date] {
            defaults.set(stored.filter { $0.value <= now }, forKey: Self.deliveredKey)
        }
        _ = await service.replaceScheduled(with: [])
    }

    private func takeUndelivered(from current: [PendingLocalNotification], now: Date) -> [PendingLocalNotification] {
        let stored = defaults.dictionary(forKey: Self.deliveredKey) as? [String: Date] ?? [:]
        let currentIDs = Set(current.map(\.id))
        var delivered = stored.filter { id, date in
            guard date <= now, now.timeIntervalSince(date) < Self.memoryDuration else { return false }
            // Eine behobene Bankstörung darf sich beim nächsten Mal melden.
            return !id.hasPrefix(NotificationScheduler.syncIssueIDPrefix) || currentIDs.contains(id)
        }
        let due = current.filter { delivered[$0.id] == nil }
        for notification in due { delivered[notification.id] = notification.fireDate ?? now }
        defaults.set(delivered, forKey: Self.deliveredKey)
        return due
    }

    private func forget(_ ids: Set<PendingLocalNotification.ID>) {
        guard !ids.isEmpty, let stored = defaults.dictionary(forKey: Self.deliveredKey) else { return }
        defaults.set(stored.filter { !ids.contains($0.key) }, forKey: Self.deliveredKey)
    }

    /// Budgets mit ihren eingestellten Zeiträumen über dieselbe Berechnung
    /// wie Budgets und Auswertung (#28), Fixkosten mit dem nächsten Termin,
    /// abgelaufene oder gesperrte Verbindungen und Ablauf-Erinnerungen.
    private func currentNotifications(now: Date, calendar: Calendar) async throws -> [PendingLocalNotification] {
        let loader = LoadBudgetProgresses(
            budgetRepository: dependencies.budgetRepository,
            transactionRepository: dependencies.transactionRepository,
            annotationRepository: dependencies.transactionAnnotationRepository,
            splitRepository: dependencies.transactionSplitRepository,
            commitmentRepository: dependencies.recurringCommitmentRepository,
            fxRateProvider: dependencies.fxRateProvider
        )
        let budgets = try await loader.execute(now: now, calendar: calendar, baseCurrency: dependencies.baseCurrency)
        let connections = try await dependencies.connectionRepository.connections()
        let commitments = try await commitmentsWithNextDueDates(budgets.commitments, now: now, calendar: calendar)
        let healthEvaluator = ConnectionHealthEvaluator()
        let syncIssues = connections
            .filter { connection in
                // Selbst getrennt: kein Hinweis nötig.
                guard connection.status != .disconnected else { return false }
                switch healthEvaluator.health(for: connection, now: now, calendar: calendar) {
                case .expired, .blocked: return true
                case .noConsentInfo, .healthy, .expiring: return false
                }
            }
            .map { NotificationSyncIssue(connectionID: $0.id, providerDisplayName: $0.displayName) }
        let scheduler = dependencies.notificationScheduler
        return scheduler.makeNotifications(
            budgetProgresses: budgets.progresses,
            commitments: commitments,
            syncIssues: syncIssues,
            now: now,
            calendar: calendar
        ) + scheduler.consentReminders(for: connections, now: now, calendar: calendar)
    }

    /// Fixkosten mit dem Termin, den auch „Anstehend" zeigt: aus der letzten
    /// Zahlung fortgeschrieben. Die gespeicherte Planung bliebe sonst auf dem
    /// längst bezahlten Termin stehen und der Hinweis käme nie wieder.
    private func commitmentsWithNextDueDates(
        _ commitments: [RecurringCommitment],
        now: Date,
        calendar: Calendar
    ) async throws -> [RecurringCommitment] {
        let active = commitments.filter { $0.status == .active }
        guard !active.isEmpty,
              let historyStart = calendar.date(byAdding: .month, value: -6, to: now),
              let historyEnd = calendar.date(byAdding: .month, value: 1, to: now) else { return commitments }
        var query = TransactionQuery()
        query.dateInterval = DateInterval(start: historyStart, end: historyEnd)
        let rows = try await dependencies.transactionRepository.transactions(matching: query)
        let history = try await dependencies.transactionAnnotationRepository.applyingAnnotations(to: rows)
        let occurrencesByCommitment = Dictionary(
            grouping: try await dependencies.recurringCommitmentRepository.allOccurrences(),
            by: \.commitmentID
        )
        let resolver = RecurringOccurrenceResolver()
        return commitments.map { commitment in
            guard commitment.status == .active else { return commitment }
            var planned = commitment
            planned.nextExpectedDate = resolver.nextDueDate(
                commitment: commitment,
                explicitOccurrences: occurrencesByCommitment[commitment.id] ?? [],
                allTransactions: history,
                now: now,
                calendar: calendar
            )
            return planned
        }
    }
}
