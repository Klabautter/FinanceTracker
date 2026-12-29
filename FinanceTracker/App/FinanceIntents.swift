import AppIntents
import Foundation

/// Zahlen des laufenden Monats für Kurzbefehle und Siri, berechnet wie auf
/// der Übersicht (dieselbe Cashflow-Regel, Umrechnung und derselbe Plan).
struct MonthSummary: Sendable {
    /// Bis einschließlich heute, wie die große Zahl der Übersicht.
    let spending: Decimal
    /// Dieselbe Zahl wie im Plan; `nil`, wenn Planungsdaten nicht vollständig
    /// geladen sind. Ohne eingetragenen Betrag ist nur `plan.free` leer.
    let plan: SpendingPlan?
    let currency: CurrencyCode

    @MainActor
    static func current(dependencies: AppDependencies, now: Date = Date()) async throws -> MonthSummary {
        let model = DashboardModel(dependencies: dependencies, now: { now })
        await model.load()
        guard model.loadState == .loaded, let pace = model.spendingPace else {
            throw FinanceIntentError.loadFailed
        }
        guard model.hasAnyTransactions else { throw FinanceIntentError.noData }
        return MonthSummary(
            spending: pace.currentTotal,
            plan: model.plan,
            currency: dependencies.baseCurrency
        )
    }

    /// Derselbe Formatierer wie in der App: gleiches Vorzeichen und
    /// typografisches Minus.
    func formatted(_ value: Decimal, locale: Locale = .current) -> String {
        MoneyFormatter.decimalString(value, currency: currency, locale: locale)
    }

    /// Antwort auf „Wie viel ist noch frei?".
    @MainActor
    var availableText: String {
        guard let plan else { return DashboardModel.incompletePlanningDataMessage }
        guard let free = plan.free else {
            return String(localized: "Im Plan ist kein Betrag eingetragen. Lege dort einen fest oder trage dein Gehalt ein.")
        }
        let amount = formatted(abs(free))
        let answer = if free < 0 {
            String(localized: "Du liegst \(amount) über deinem Betrag, offene Zahlungen eingerechnet.")
        } else if plan.period.kind == .calendarMonth {
            String(localized: "Diesen Monat sind noch etwa \(amount) frei.")
        } else {
            String(localized: "Bis zum Gehalt sind noch etwa \(amount) frei.")
        }
        return [answer, SpendingPlanPresentation.excluded(plan).map { $0 + "." }].compactMap(\.self).joined(separator: " ")
    }
}

/// Auskünfte und Widgets nennen dieselben Zahlen wie die App, im Demo-Modus
/// also die erfundenen.
enum ShownData {
    static let dependencyKey = "shown-data"
}

enum FinanceIntentError: Error, CustomLocalizedStringResourceConvertible {
    case loadFailed
    case noData
    case accountNotFound
    case accountInactive
    case accountAmbiguous
    case invalidAmount

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .loadFailed: "Die Auswertung konnte nicht geladen werden."
        case .noData: "Es gibt noch keine Transaktionen."
        case .accountNotFound: "Das gewählte Konto existiert nicht mehr."
        case .accountInactive: "Das gewählte Konto ist deaktiviert."
        case .accountAmbiguous: "Die Karte konnte keinem Konto eindeutig zugeordnet werden. Wähle das Konto direkt im Kurzbefehl aus."
        case .invalidAmount: "Der Betrag der Zahlung konnte nicht eindeutig gelesen werden."
        }
    }
}

struct AccountEntity: AppEntity, Sendable {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Konto"
    static let defaultQuery = AccountEntityQuery()

    let id: UUID
    let name: String
    let currencyCode: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: LocalizedStringResource(stringLiteral: name),
            subtitle: LocalizedStringResource(stringLiteral: currencyCode)
        )
    }
}

struct AccountEntityQuery: EntityQuery {
    @Dependency private var dependencies: AppDependencies

    func entities(for identifiers: [UUID]) async throws -> [AccountEntity] {
        let idSet = Set(identifiers)
        return try await dependencies.accountRepository.accounts()
            .filter { idSet.contains($0.id) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { AccountEntity(id: $0.id, name: $0.name, currencyCode: $0.currency.rawValue) }
    }

    func suggestedEntities() async throws -> [AccountEntity] {
        try await dependencies.accountRepository.accounts()
            .filter(\.isActive)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { AccountEntity(id: $0.id, name: $0.name, currencyCode: $0.currency.rawValue) }
    }
}

/// Nimmt eine Kartenzahlung aus einer iOS-Kurzbefehle-Automation entgegen –
/// sowohl vom Apple-Wallet-Auslöser „Transaktion“ (NFC im Laden) als auch vom
/// iOS-27-Mitteilungs-Auslöser (Push-Benachrichtigungen von Wallet, Bank- oder
/// Karten-Apps inkl. Online-/QR-Code-Zahlungen) – und merkt sie im Hintergrund
/// als `.pending` vor.
struct RecordWalletPaymentIntent: AppIntent {
    static let title: LocalizedStringResource = "Kartenzahlung erfassen"
    static let description = IntentDescription(
        "Merkt eine Kartenzahlung aus einer Kurzbefehle-Automation (Wallet-Transaktion oder Push-Mitteilung) vor."
    )
    static let openAppWhenRun: Bool = false

    @Parameter(
        title: "Konto",
        description: "Zielkonto in FinanceTracker. Leer lassen, um automatisch über „Karte oder Pass“ zuzuordnen."
    )
    var account: AccountEntity?

    @Parameter(
        title: "Betrag",
        description: "Betrag als Text aus der Wallet-Automation, zum Beispiel 12,50 €."
    )
    var amountText: String?

    @Parameter(
        title: "Mitteilungstext",
        description: "Text einer Push-Mitteilung (iOS-27-Mitteilungs-Automation), zum Beispiel „Du hast 12,50 € bei REWE bezahlt“."
    )
    var notificationText: String?

    @Parameter(
        title: "Händler",
        description: "Händlername aus der Wallet-Automation oder Titel der Push-Mitteilung."
    )
    var merchant: String?

    @Parameter(
        title: "Karte oder Pass",
        description: "Kartenname aus Wallet, bei Mitteilungen der Titel. Bestimmt das Konto, wenn oben keines gewählt ist."
    )
    var cardName: String?

    /// Zahlungen landen immer in den eigenen Daten, auch im Demo-Modus.
    @Dependency private var dependencies: AppDependencies
    @Dependency(key: ShownData.dependencyKey) private var shownDependencies: AppDependencies

    static var parameterSummary: some ParameterSummary {
        Summary("Erfasse Zahlung auf \(\.$account)") {
            \.$amountText
            \.$notificationText
            \.$merchant
            \.$cardName
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let useCase = CaptureWalletPayment(dependencies: dependencies)
        let input = RecordWalletPayment.Input(
            accountID: account?.id,
            amountText: amountText,
            notificationText: notificationText,
            merchant: merchant,
            cardName: cardName
        )

        let outcome: CaptureWalletPaymentOutcome
        do {
            outcome = try await useCase.execute(input)
        } catch let error as RecordWalletPaymentError {
            switch error {
            case .accountNotFound: throw FinanceIntentError.accountNotFound
            case .accountInactive: throw FinanceIntentError.accountInactive
            case .accountAmbiguous: throw FinanceIntentError.accountAmbiguous
            case .invalidAmount: throw FinanceIntentError.invalidAmount
            }
        }

        switch outcome {
        case .processed(.recorded(let transaction, let accountName)):
            dependencies.changeTracker.markChanged()
            // Der Kurzbefehl läuft meist ohne Fenster; dort hängt sonst das
            // Schreiben des Widget-Stands.
            if AppLaunchEnvironment.isRegularLaunch {
                await WidgetSnapshotPublisher.publish(dependencies: shownDependencies)
            }
            let formatted = MoneyFormatter.decimalString(abs(transaction.amount.amount), currency: transaction.amount.currency)
            if let merchantName = transaction.merchantDisplayName ?? transaction.rawMerchantName {
                return .result(dialog: "\(formatted) bei \(merchantName) auf \(accountName) vorgemerkt.")
            }
            return .result(dialog: "\(formatted) auf \(accountName) vorgemerkt.")
        case .processed(.duplicateTrigger(_, let accountName)):
            return .result(dialog: "Diese Zahlung auf \(accountName) wurde bereits erfasst.")
        case .processed(.alreadyConfirmed(_, let accountName)):
            return .result(dialog: "Diese Zahlung liegt auf \(accountName) bereits vor.")
        case .processed(.ignoredNotification):
            return .result(dialog: "Mitteilung enthält keinen Karteneinkauf und wurde ignoriert.")
        case .unknownCard(let title):
            return .result(dialog: "„\(title)“ ist noch keinem Konto zugeordnet. Öffne FinanceTracker unter Einstellungen, Apple Pay. Danach wird die Zahlung erfasst.")
        }
    }
}

struct MonthSpendingIntent: AppIntent {
    static let title: LocalizedStringResource = "Ausgaben diesen Monat"
    static let description = IntentDescription("Sagt, wie viel du im laufenden Monat ausgegeben hast.")

    @Dependency(key: ShownData.dependencyKey) private var dependencies: AppDependencies

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<Double> {
        let summary = try await MonthSummary.current(dependencies: dependencies)
        let text = summary.formatted(summary.spending)
        return .result(
            value: NSDecimalNumber(decimal: summary.spending).doubleValue,
            dialog: "Diesen Monat hast du bisher \(text) ausgegeben."
        )
    }
}

struct AvailableUntilMonthEndIntent: AppIntent {
    static let title: LocalizedStringResource = "Noch frei"
    static let description = IntentDescription("Sagt, wie viel von deinem Betrag im Plan noch frei ist.")

    @Dependency(key: ShownData.dependencyKey) private var dependencies: AppDependencies

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let summary = try await MonthSummary.current(dependencies: dependencies)
        return .result(dialog: IntentDialog(stringLiteral: summary.availableText))
    }
}

struct FinanceShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: MonthSpendingIntent(),
            phrases: ["Wie viel habe ich diesen Monat mit \(.applicationName) ausgegeben", "Ausgaben in \(.applicationName)"],
            shortTitle: "Ausgaben diesen Monat",
            systemImageName: "chart.bar"
        )
        AppShortcut(
            intent: AvailableUntilMonthEndIntent(),
            phrases: [
                "Wie viel ist in \(.applicationName) noch frei",
                // Bisherige Sätze bleiben gültig, damit gelernte Siri-Aufrufe weiter funktionieren.
                "Wie viel ist in \(.applicationName) noch verfügbar",
                "Verfügbar bis Monatsende in \(.applicationName)"
            ],
            shortTitle: "Noch frei",
            systemImageName: "calendar"
        )
    }
}
