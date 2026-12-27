import Foundation

/// Bargeldabhebung als Umbuchung: Die Bankbuchung (z. B. „GELDAUTOMAT −100")
/// wird zum Transfer, und das Bargeldkonto bekommt eine Gegenbuchung
/// (+100, Transfer). Die Bankbuchung bleibt Provider-Fakt: der Typ wird nur
/// per Annotation überstimmt, die Gegenbuchung ist manuell.
///
/// Zu einer Abhebung gibt es höchstens eine Gegenbuchung, egal in welchem
/// Bargeldkonto: Ihre Kennung entsteht aus der Abhebung, auf jedem Gerät
/// dieselbe. Erst gebuchte Abhebungen zählen; bei vorgemerkten kann die Bank
/// Betrag und Buchung noch austauschen.
struct MirrorCashWithdrawal: Sendable {
    enum Outcome: Equatable, Sendable {
        case created(Transaction)
        case alreadyMirrored
        case currencyMismatch
        case notEligible
    }

    static let merchantName = "Bargeldabhebung"

    let transactionRepository: any TransactionRepository
    let annotationRepository: any TransactionAnnotationRepository
    let accountRepository: any AccountRepository
    let preferences: any AppPreferences

    static func mirrorExternalID(for sourceID: UUID) -> String {
        "cash-mirror:\(sourceID.uuidString)"
    }

    /// Lässt sich diese Buchung als Abhebung gutschreiben? Eine Umbuchung
    /// hat ihre Gegenbuchung schon.
    static func isEligible(_ source: Transaction) -> Bool {
        source.amount.isNegative && source.status == .booked && source.kind != .transfer
    }

    /// Manuell ausgelöst (Kontextmenü): `source` muss eine Ausgabe auf einem
    /// anderen Konto sein; Erkennungs-Stichwörter sind hier nicht nötig.
    func mirror(_ source: Transaction, into cash: Account, sourceAccountName: String) async throws -> Outcome {
        guard try await !mirroredExternalIDs().contains(Self.mirrorExternalID(for: source.id)) else {
            return .alreadyMirrored
        }
        return try await create(for: source, in: cash, sourceAccountName: sourceAccountName)
    }

    /// Gegenbuchungen aller Bargeldkonten: Wer das Zielkonto wechselt, hat
    /// die bisherigen Abhebungen trotzdem schon gutgeschrieben.
    private func mirroredExternalIDs() async throws -> Set<String> {
        var query = TransactionQuery()
        query.sources = [.manual]
        return Set(try await transactionRepository.transactions(matching: query).compactMap(\.externalID))
    }

    private func create(for source: Transaction, in cash: Account, sourceAccountName: String) async throws -> Outcome {
        guard Self.isEligible(source), source.accountID != cash.id else { return .notEligible }
        guard source.amount.currency == cash.currency else { return .currencyMismatch }

        let amount = Money(amount: abs(source.amount.amount), currency: cash.currency)
        let date = source.displayDate
        let counterpart = Transaction(
            id: UUID(stableSeed: "financetracker.cashmirror|\(source.id.uuidString)", prefix: "000000CE"),
            accountID: cash.id,
            source: .manual,
            externalID: Self.mirrorExternalID(for: source.id),
            sourceFingerprint: TransactionFingerprinter.fingerprint(
                source: .manual,
                accountID: cash.id,
                bookingDate: date,
                amount: amount,
                merchantOrDescription: Self.merchantName
            ),
            status: .booked,
            kind: .transfer,
            amount: amount,
            bookedAt: date,
            rawDescription: "\(Self.merchantName) · \(sourceAccountName)",
            rawMerchantName: Self.merchantName,
            merchantDisplayName: Self.merchantName,
            categoryID: Category.transfers.id,
            paymentMethod: .cash
        )
        var annotation = try await annotationRepository.annotation(transactionID: source.id)
            ?? TransactionAnnotation.legacyFallback(for: source)
        annotation.manualKindOverride = .transfer
        annotation.updatedAt = Date()
        // Gegenbuchung und Typwechsel gehören zusammen: Mit nur einer von
        // beiden zählte die Abhebung weiter als Ausgabe.
        try await transactionRepository.save([counterpart], annotations: [annotation])
        return .created(counterpart)
    }

    /// Automatik nach Sync/Import: alle erkannten Abhebungen unter den
    /// `candidates` ins eingestellte Bargeldkonto spiegeln. Ohne Einstellung
    /// oder ohne aktives Bargeldkonto passiert nichts. Liefert die Anzahl
    /// neuer Gegenbuchungen.
    ///
    /// Über eine Buchung mit festgelegtem Typ ist schon entschieden: von der
    /// Automatik selbst oder vom Nutzer (#22). Eine gelöschte Gutschrift
    /// kommt deshalb nicht wieder.
    @discardableResult
    func mirrorDetectedWithdrawals(in candidates: [Transaction]) async throws -> Int {
        guard let targetID = preferences.cashWithdrawalTargetAccountID else { return 0 }
        let withdrawals = candidates.filter { Self.isEligible($0) && CashWithdrawalDetector.isWithdrawal($0) }
        guard !withdrawals.isEmpty else { return 0 }
        let accounts = try await accountRepository.accounts()
        guard let cash = accounts.first(where: { $0.id == targetID }), cash.isActive, cash.type == .cash else { return 0 }
        let namesByID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.name) })
        let decided = Set(
            try await annotationRepository.annotations(transactionIDs: Set(withdrawals.map(\.id)))
                .filter { $0.manualKindOverride != nil }
                .map(\.transactionID)
        )
        let mirrored = try await mirroredExternalIDs()
        var created = 0
        for withdrawal in withdrawals
        where !decided.contains(withdrawal.id) && !mirrored.contains(Self.mirrorExternalID(for: withdrawal.id)) {
            let name = namesByID[withdrawal.accountID] ?? "Konto"
            if case .created = try await create(for: withdrawal, in: cash, sourceAccountName: name) { created += 1 }
        }
        return created
    }
}
