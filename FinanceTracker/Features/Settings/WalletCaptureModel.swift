import Foundation

/// Einstellungen → Apple Pay: welche Karte auf welches Konto bucht und was
/// der Kurzbefehl zuletzt übergeben hat.
@MainActor
@Observable
final class WalletCaptureModel {
    typealias Dependencies = any HasAccountRepository & HasTransactionRepository & HasCategoryRepository & HasRuleRepository & HasMerchantRepository & HasImportBatchRepository & HasWalletPaymentGate & HasWalletCaptureStore & HasChangeTracker

    struct Card: Identifiable, Equatable {
        let title: String
        let accountID: UUID?
        var id: String { WalletCardLink.key(title) }
    }

    private let dependencies: Dependencies

    private(set) var loadState: LoadState = .idle
    private(set) var actionError: String?
    private(set) var entries: [WalletCaptureEntry] = []
    private(set) var cards: [Card] = []
    private(set) var accounts: [Account] = []
    private(set) var accountColors = AccountColors()
    private(set) var isAssigning = false

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var hasContent: Bool { !entries.isEmpty || !cards.isEmpty }

    func load() async {
        loadState = .loading
        defer { if loadState == .loading { loadState = .idle } }
        do {
            let entries = try await dependencies.walletCaptureStore.entries()
            let links = try await dependencies.walletCaptureStore.links()
            let allAccounts = try await dependencies.accountRepository.accounts()
            let accounts = allAccounts
                .filter(\.isActive)
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            self.entries = entries
            self.accounts = accounts
            accountColors = AccountColors(allAccounts)
            cards = Self.cards(entries: entries, links: links, accounts: accounts)
            loadState = .loaded
        } catch is CancellationError {
            return
        } catch {
            loadState = .failed(String(localized: "Das Protokoll konnte nicht gelesen werden."))
        }
    }

    func assign(_ card: Card, to accountID: UUID?) async {
        guard !isAssigning, card.accountID != accountID else { return }
        isAssigning = true
        actionError = nil
        defer { isAssigning = false }
        do {
            try await CaptureWalletPayment(dependencies: dependencies).assign(cardTitle: card.title, to: accountID)
        } catch {
            actionError = String(localized: "Nicht alle wartenden Zahlungen konnten erfasst werden. Der Grund steht im Protokoll.")
        }
        // Auch nach einem Teilfehler können Buchungen dazugekommen sein.
        dependencies.changeTracker.markChanged()
        await load()
    }

    func clearEntries() async {
        actionError = nil
        do {
            if loadState.failureMessage == nil {
                try await dependencies.walletCaptureStore.clearEntries()
            } else {
                try await dependencies.walletCaptureStore.deleteAll()
            }
        } catch {
            actionError = String(localized: "Das Protokoll konnte nicht geleert werden.")
        }
        await load()
    }

    /// Alle Karten, die je angekommen oder zugeordnet sind. Karten ohne
    /// Konto stehen oben.
    static func cards(entries: [WalletCaptureEntry], links: [WalletCardLink], accounts: [Account]) -> [Card] {
        var seen = Set<String>()
        let titles = (links.map(\.cardTitle) + entries.compactMap(\.cardTitle))
            .filter { seen.insert(WalletCardLink.key($0)).inserted }
        return titles.map { title in
            let key = WalletCardLink.key(title)
            let linked = links.first { WalletCardLink.key($0.cardTitle) == key }?.accountID
            let accountID = accounts.first { $0.id == linked }?.id
                ?? (linked == nil ? WalletAccountMatcher.matchAccount(for: title, among: accounts)?.id : nil)
            return Card(title: title, accountID: accountID)
        }
        .sorted {
            if ($0.accountID == nil) != ($1.accountID == nil) { return $0.accountID == nil }
            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
    }
}

extension WalletCaptureEntry {
    var needsAttention: Bool {
        switch status {
        case .recorded, .duplicate, .alreadyConfirmed, .ignored: false
        case .received, .unknownCard, .missingCard, .accountNotFound, .accountInactive, .invalidAmount, .failed: true
        }
    }

    var statusText: String {
        let account = accountName ?? ""
        return switch status {
        case .received: String(localized: "Angekommen, aber abgebrochen")
        case .recorded: String(localized: "Gebucht auf \(account)")
        case .duplicate: String(localized: "Schon erfasst auf \(account)")
        case .alreadyConfirmed: String(localized: "Liegt auf \(account) schon vor")
        case .ignored: String(localized: "Kein Einkauf, nicht erfasst")
        case .unknownCard: String(localized: "Karte noch keinem Konto zugeordnet")
        case .missingCard: String(localized: "Kein Kartenname übergeben")
        case .accountNotFound: String(localized: "Konto im Kurzbefehl gibt es nicht mehr")
        case .accountInactive: String(localized: "Konto ist deaktiviert")
        case .invalidAmount: String(localized: "Betrag nicht lesbar")
        case .failed: String(localized: "Speichern fehlgeschlagen")
        }
    }

    /// Der Betrag, wie er ankam. Bei ganzen Sätzen steht er nur im Text.
    var receivedText: String? { amountText ?? notificationText }
}
