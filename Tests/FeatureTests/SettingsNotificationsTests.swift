import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("SettingsNotifications")
struct SettingsNotificationsTests {
    actor MockNotificationService: LocalNotificationScheduling {
        let granted: Bool
        private var accepts = true
        private(set) var scheduledBatches: [[PendingLocalNotification]] = []
        private(set) var clearedCount = 0

        init(granted: Bool) { self.granted = granted }

        func requestAuthorization() async -> Bool { granted }
        func setAccepts(_ accepts: Bool) { self.accepts = accepts }
        func replaceScheduled(with notifications: [PendingLocalNotification]) async -> Set<PendingLocalNotification.ID> {
            scheduledBatches.append(notifications)
            return accepts ? Set(notifications.map(\.id)) : []
        }
        func clearAll() async { clearedCount += 1 }
    }

    private func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "test-notifications-\(UUID().uuidString)")!
    }

    private func makeModel(granted: Bool, defaults: UserDefaults? = nil) throws -> (SettingsModel, MockNotificationService, UserDefaults) {
        let dependencies = try AppDependencies.inMemory()
        let service = MockNotificationService(granted: granted)
        let suite = defaults ?? isolatedDefaults()
        let model = SettingsModel(dependencies: dependencies, defaults: suite, notificationService: service)
        return (model, service, suite)
    }

    @Test("Opt-in ist standardmäßig aus")
    func defaultOff() throws {
        let (model, _, _) = try makeModel(granted: true)
        #expect(!model.notificationsEnabled)
    }

    @Test("Aktivieren mit Freigabe persistiert und wertet lokal aus (kein Bank-Call)")
    func enablePersists() async throws {
        let (model, service, suite) = try makeModel(granted: true)
        await model.setNotificationsEnabled(true)
        #expect(model.notificationsEnabled)
        #expect(suite.bool(forKey: LocalNotificationRefresher.enabledKey))
        #expect(await service.scheduledBatches.count == 1, "Was gerade ansteht, kommt gleich")
    }

    @Test("Aktivieren ohne System-Freigabe bleibt aus mit Hinweis")
    func deniedStaysOff() async throws {
        let (model, _, suite) = try makeModel(granted: false)
        await model.setNotificationsEnabled(true)
        #expect(!model.notificationsEnabled)
        #expect(!suite.bool(forKey: LocalNotificationRefresher.enabledKey))
        #expect(model.notificationMessage?.contains("System") == true)
    }

    @Test("Deaktivieren löscht geplante Hinweise")
    func disableClears() async throws {
        let (model, service, _) = try makeModel(granted: true)
        await model.setNotificationsEnabled(true)
        let clearedAfterEnable = await service.clearedCount
        await model.setNotificationsEnabled(false)
        #expect(!model.notificationsEnabled)
        #expect(await service.clearedCount > clearedAfterEnable)
    }

    @Test("Mitteilungen berücksichtigen abweichenden Budgetstart statt nur Kalendermonate")
    func customPeriodUsesSharedPipeline() async throws {
        let dependencies = try AppDependencies.inMemory()
        let calendar = Calendar.current
        let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 10))!
        let account = Account(name: "Test", type: .checking, currency: .eur, source: .manual)
        let categoryID = UUID()
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.budgetRepository.upsert([
            Budget(name: "Monat ab dem 15.", amount: 100, periodPolicy: .calendarMonth(startDay: 15), categoryIDs: [categoryID], createdAt: now)
        ])
        try await dependencies.transactionRepository.upsert([
            Transaction(accountID: account.id, source: .manual, status: .booked, kind: .purchase,
                        amount: Money(amount: -85, currency: .eur),
                        bookedAt: calendar.date(from: DateComponents(year: 2026, month: 8, day: 20)), categoryID: categoryID)
        ])
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: LocalNotificationRefresher.enabledKey)
        let service = MockNotificationService(granted: true)
        let refresher = LocalNotificationRefresher(dependencies: dependencies, defaults: defaults, service: service)
        try await refresher.refresh(now: now)
        #expect(await service.scheduledBatches.last?.map { $0.id.hasPrefix("budget-warning-") } == [true])

        // Jede weitere Änderung prüft neu, meldet dieselbe Warnung aber nicht noch einmal.
        try await refresher.refresh(now: now.addingTimeInterval(3600))
        #expect(await service.scheduledBatches.last?.isEmpty == true)

        // Das überschrittene Limit ist ein neuer Anlass, der nächste Zeitraum auch.
        try await dependencies.transactionRepository.upsert([
            Transaction(accountID: account.id, source: .manual, status: .booked, kind: .purchase,
                        amount: Money(amount: -20, currency: .eur), bookedAt: now, categoryID: categoryID),
            Transaction(accountID: account.id, source: .manual, status: .booked, kind: .purchase,
                        amount: Money(amount: -90, currency: .eur),
                        bookedAt: calendar.date(from: DateComponents(year: 2026, month: 9, day: 20)), categoryID: categoryID)
        ])
        try await refresher.refresh(now: now.addingTimeInterval(7200))
        #expect(await service.scheduledBatches.last?.map { $0.id.hasPrefix("budget-exceeded-") } == [true])
        try await refresher.refresh(now: try #require(calendar.date(from: DateComponents(year: 2026, month: 9, day: 21))))
        #expect(await service.scheduledBatches.last?.map { $0.id.hasPrefix("budget-warning-") } == [true])

        // Ausgeschaltet passiert nichts.
        let count = await service.scheduledBatches.count
        defaults.set(false, forKey: LocalNotificationRefresher.enabledKey)
        try await refresher.refresh(now: now)
        #expect(await service.scheduledBatches.count == count)
    }

    @Test("Fixkosten-Hinweis folgt dem nächsten Termin aus der letzten Zahlung, nicht der veralteten Planung")
    func commitmentNoticeUsesNextDueDateFromPayments() async throws {
        let dependencies = try AppDependencies.inMemory()
        let calendar = Calendar.current
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 13, hour: 9))!
        let lastPayment = calendar.date(from: DateComponents(year: 2026, month: 10, day: 15, hour: 12))!
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        // Die gespeicherte Planung zeigt noch auf den bezahlten Oktober-Termin;
        // nichts schaltet sie weiter. Fällig ist der 15.11., in zwei Tagen.
        try await dependencies.recurringCommitmentRepository.upsert([
            RecurringCommitment(
                name: "Netflix",
                merchantKey: "NETFLIX",
                direction: .expense,
                cadence: .monthly,
                amountPolicy: .fixed,
                expectedAmount: 13,
                currency: .eur,
                nextExpectedDate: lastPayment,
                status: .active
            )
        ])
        try await dependencies.transactionRepository.upsert([
            Transaction(accountID: account.id, source: .manual, status: .booked, kind: .purchase,
                        amount: Money(amount: -13, currency: .eur), bookedAt: lastPayment,
                        rawDescription: "Netflix", rawMerchantName: "Netflix", merchantDisplayName: "Netflix")
        ])
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: LocalNotificationRefresher.enabledKey)
        let service = MockNotificationService(granted: true)
        let refresher = LocalNotificationRefresher(dependencies: dependencies, defaults: defaults, service: service)

        // Eine Woche vorher: für den 12.11. um 10 Uhr eingeplant, bei jedem Lauf aufs Neue.
        let planned = calendar.date(from: DateComponents(year: 2026, month: 11, day: 12, hour: 10))
        for day in [6, 7] {
            try await refresher.refresh(now: try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: 9))))
            #expect(await service.scheduledBatches.last?.map(\.fireDate) == [planned])
        }
        // Am 13.11. ist er zugestellt und kommt kein zweites Mal.
        try await refresher.refresh(now: now)
        #expect(await service.scheduledBatches.last?.isEmpty == true)

        // Erst jetzt eingeschaltet: sofort, mit den verbleibenden Tagen.
        await refresher.clear()
        try await refresher.refresh(now: now)
        let due = try #require(await service.scheduledBatches.last?.first)
        #expect(due.fireDate == nil)
        #expect(due.body == "„Netflix“ ist in 2 Tagen fällig.")
    }

    @Test("Eine Bankstörung meldet sich einmal und nach der Behebung erneut; selbst getrennt bleibt still")
    func syncIssueOncePerOccurrence() async throws {
        let dependencies = try AppDependencies.inMemory()
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: LocalNotificationRefresher.enabledKey)
        let service = MockNotificationService(granted: true)
        let refresher = LocalNotificationRefresher(dependencies: dependencies, defaults: defaults, service: service)
        let now = Date()
        let id = UUID()
        func areSyncIssues(status: ConnectionStatus) async throws -> [Bool]? {
            try await dependencies.connectionRepository.upsert([Connection(
                id: id, userID: UUID(), provider: .enablebanking, providerConnectionID: "s", institutionID: "DE|Testbank",
                status: status, consentExpiresAt: nil, lastSuccessfulSyncAt: now, createdAt: now, updatedAt: now
            )])
            try await refresher.refresh(now: now)
            return await service.scheduledBatches.last?.map { $0.id.hasPrefix(NotificationScheduler.syncIssueIDPrefix) }
        }
        #expect(try await areSyncIssues(status: .revoked) == [true])
        #expect(try await areSyncIssues(status: .revoked) == [])
        #expect(try await areSyncIssues(status: .active) == [])
        #expect(try await areSyncIssues(status: .revoked) == [true])
        #expect(try await areSyncIssues(status: .disconnected) == [])
    }

    @Test("Vom System abgelehnte Hinweise gelten nicht als zugestellt")
    func rejectedNoticeComesAgain() async throws {
        let dependencies = try AppDependencies.inMemory()
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: LocalNotificationRefresher.enabledKey)
        let service = MockNotificationService(granted: true)
        let refresher = LocalNotificationRefresher(dependencies: dependencies, defaults: defaults, service: service)
        let now = Date()
        try await dependencies.connectionRepository.upsert([Connection(
            id: UUID(), userID: UUID(), provider: .enablebanking, providerConnectionID: "s", institutionID: "DE|Testbank",
            status: .revoked, consentExpiresAt: nil, lastSuccessfulSyncAt: now, createdAt: now, updatedAt: now
        )])

        await service.setAccepts(false)
        try await refresher.refresh(now: now)
        #expect(await service.scheduledBatches.last?.count == 1)

        // Wieder erlaubt: Der Hinweis kommt nach, dann nicht noch einmal.
        await service.setAccepts(true)
        try await refresher.refresh(now: now)
        #expect(await service.scheduledBatches.last?.count == 1)
        try await refresher.refresh(now: now)
        #expect(await service.scheduledBatches.last?.isEmpty == true)
    }

    @Test("Budgetstart am 31. beginnt im Februar am letzten Tag")
    func clampedPeriodStart() {
        let calendar = Calendar(identifier: .gregorian)
        let now = calendar.date(from: DateComponents(year: 2026, month: 2, day: 28))!
        let interval = BudgetPeriodResolver().calendarMonthInterval(startDay: 31, containing: now, calendar: calendar)
        #expect(interval.start == now)
        #expect(interval.containsHalfOpen(now))
        #expect(calendar.component(.day, from: interval.end) == 31)
    }

    @Test("Bargeld-Automatik: Ein Lesefehler lässt das Ziel stehen, ein gelöschtes Konto schaltet sie aus")
    func cashTargetSurvivesFailedRead() async throws {
        let base = try AppDependencies.inMemory()
        let cash = Account(name: "Geldbeutel", type: .cash, currency: .eur, source: .manual)
        try await base.accountRepository.upsert([cash])
        let accounts = SwitchableAccountRepository(base: base.accountRepository, failsReads: true)
        let dependencies = base.replacing(accounts: accounts)
        dependencies.preferences.setCashWithdrawalTargetAccountID(cash.id)
        let model = SettingsModel(
            dependencies: dependencies, defaults: isolatedDefaults(),
            notificationService: MockNotificationService(granted: false)
        )

        await model.loadCashAccounts()
        #expect(model.cashAccountsLoadState.failureMessage != nil)
        #expect(dependencies.preferences.cashWithdrawalTargetAccountID == cash.id)

        accounts.failsReads = false
        await model.loadCashAccounts()
        #expect(model.cashAccounts.map(\.id) == [cash.id])
        #expect(dependencies.preferences.cashWithdrawalTargetAccountID == cash.id)

        try await dependencies.accountRepository.deleteAccountWithTransactions(id: cash.id)
        await model.loadCashAccounts()
        #expect(dependencies.preferences.cashWithdrawalTargetAccountID == nil)
    }
}
