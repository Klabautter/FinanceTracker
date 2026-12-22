import Foundation

enum CaptureWalletPaymentOutcome: Equatable, Sendable {
    case processed(RecordWalletPaymentOutcome)
    /// Noch keinem Konto zugeordnet. Die Zahlung steht im Protokoll und wird
    /// gebucht, sobald der Nutzer die Karte zuordnet.
    case unknownCard(String)
}

/// Nimmt eine Zahlung aus dem Kurzbefehl an: protokolliert den Aufruf, sucht
/// das Konto zur Karte und bucht über `RecordWalletPayment`.
///
/// Reihenfolge: Konto im Kurzbefehl, Zuordnung des Nutzers, Kontoname (AGENTS #22).
struct CaptureWalletPayment: Sendable {
    let recorder: RecordWalletPayment
    let store: any WalletCaptureStore

    func execute(_ input: RecordWalletPayment.Input) async throws -> CaptureWalletPaymentOutcome {
        let entry = WalletCaptureEntry(
            id: UUID(),
            receivedAt: input.occurredAt,
            cardTitle: Self.trimmed(input.cardName),
            merchant: Self.trimmed(input.merchant),
            amountText: Self.trimmed(input.amountText),
            notificationText: Self.trimmed(input.notificationText),
            status: .received,
            accountName: nil
        )
        // Vor dem Buchen speichern: Bricht das System den Aufruf ab, bleibt
        // er sichtbar. Ein defektes Protokoll darf keine Zahlung kosten.
        try? await store.save(entry)
        return try await process(entry, input: input)
    }

    /// Merkt sich das Konto einer Karte und bucht die Zahlungen nach, die
    /// wegen der fehlenden Zuordnung liegen geblieben sind.
    func assign(cardTitle: String, to accountID: UUID?) async throws {
        try await store.setLink(cardTitle: cardTitle, accountID: accountID)
        guard accountID != nil else { return }
        let key = WalletCardLink.key(cardTitle)
        let waiting = try await store.entries()
            .filter { $0.status == .unknownCard && $0.cardTitle.map(WalletCardLink.key) == key }
            .sorted { $0.receivedAt < $1.receivedAt }
        var firstError: (any Error)?
        for entry in waiting {
            do {
                _ = try await process(entry, input: .init(
                    amountText: entry.amountText,
                    notificationText: entry.notificationText,
                    merchant: entry.merchant,
                    cardName: entry.cardTitle,
                    occurredAt: entry.receivedAt
                ))
            } catch {
                // Die übrigen Zahlungen trotzdem buchen.
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }

    private func process(
        _ entry: WalletCaptureEntry,
        input: RecordWalletPayment.Input
    ) async throws -> CaptureWalletPaymentOutcome {
        var entry = entry
        do {
            let outcome = try await recorder.execute(.init(
                accountID: try await accountID(for: input),
                amountText: input.amountText,
                notificationText: input.notificationText,
                merchant: input.merchant,
                cardName: input.cardName,
                occurredAt: input.occurredAt
            ))
            switch outcome {
            case .recorded(_, let name): (entry.status, entry.accountName) = (.recorded, name)
            case .duplicateTrigger(_, let name): (entry.status, entry.accountName) = (.duplicate, name)
            case .alreadyConfirmed(_, let name): (entry.status, entry.accountName) = (.alreadyConfirmed, name)
            case .ignoredNotification(let name): (entry.status, entry.accountName) = (.ignored, name)
            }
            try? await store.save(entry)
            return .processed(outcome)
        } catch RecordWalletPaymentError.accountAmbiguous {
            guard let title = entry.cardTitle else {
                entry.status = .missingCard
                try? await store.save(entry)
                throw RecordWalletPaymentError.accountAmbiguous
            }
            entry.status = .unknownCard
            // Hier muss das Speichern gelingen: Sonst wäre die Zahlung weg,
            // obwohl die Meldung ein späteres Nachbuchen verspricht.
            try await store.save(entry)
            return .unknownCard(title)
        } catch {
            entry.status = switch error as? RecordWalletPaymentError {
            case .accountNotFound: .accountNotFound
            case .accountInactive: .accountInactive
            case .invalidAmount: .invalidAmount
            case .accountAmbiguous, nil: .failed
            }
            try? await store.save(entry)
            throw error
        }
    }

    private func accountID(for input: RecordWalletPayment.Input) async throws -> UUID? {
        if let accountID = input.accountID { return accountID }
        guard let title = Self.trimmed(input.cardName) else { return nil }
        let key = WalletCardLink.key(title)
        guard let linked = try await store.links().first(where: { WalletCardLink.key($0.cardTitle) == key }) else {
            return nil
        }
        // Ein gelöschtes Konto zählt als nicht zugeordnet.
        let accounts = try await recorder.accountRepository.accounts()
        return accounts.contains { $0.id == linked.accountID } ? linked.accountID : nil
    }

    private static func trimmed(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}
