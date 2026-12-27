import Foundation
import os

struct BankSyncResult: Sendable {
    let accountsSynced: Int
    let importedCount: Int
    let updatedCount: Int
    let duplicateCount: Int
    /// Ältestes Buchungsdatum, das die Bank bei diesem Abruf geliefert hat.
    var earliestBookingDate: Date?
}

/// Bank-Sync ohne MainActor-Bindung: Fetch-Loop + Commit
/// laufen im Hintergrund (nonisolated + Task.detached); nur UI-relevante
/// State-Updates (DataChangeTracker) hüpfen auf den MainActor.
struct BankSyncService: Sendable {
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasConnectionRepository & HasImportBatchRepository & HasMerchantRepository & HasPreferences & HasRuleRepository & HasTransactionAnnotationRepository & HasTransactionRepository

    /// Console.app-Filter für einen echten Banklauf: subsystem
    /// de.klabautter.FinanceTracker, category "banking". Es werden nur
    /// Zähler, Status und gekürzte Kennungen protokolliert.
    static let logger = Logger(subsystem: "de.klabautter.FinanceTracker", category: "banking")

    private let dependencies: Dependencies
    private let provider: any BankDataProvider

    init(dependencies: Dependencies, provider: any BankDataProvider) {
        self.dependencies = dependencies
        self.provider = provider
    }

    func connect(
        institution: BankInstitution,
        providerConnectionID: String
    ) async throws -> Connection {
        let now = Date()
        let connection = Connection(
            id: UUID(),
            userID: Connection.localUserID,
            provider: .enablebanking,
            providerConnectionID: providerConnectionID,
            institutionID: institution.id,
            status: .active,
            consentExpiresAt: nil,
            lastSuccessfulSyncAt: nil,
            createdAt: now,
            updatedAt: now,
            institutionName: institution.name
        )

        try await dependencies.connectionRepository.upsert([connection])
        await MainActor.run { dependencies.changeTracker.markChanged() }
        return connection
    }

    func ensureBankAccount(
        remote: RemoteBankAccount,
        connection: Connection,
        fallbackName: String,
        alreadySyncedAccountIDs: Set<UUID> = []
    ) async throws -> Account {
        guard let remoteProviderAccountID = remote.providerAccountID else {
            throw ImportError.parsingFailed(stage: "bankSync", reason: String(localized: "Remote-Konto ohne Provider-Account-ID."))
        }

        // Dedup innerhalb derselben Verbindung, auch für Konten, die noch
        // unter der sitzungsgebundenen ID (`remote.id`) gespeichert sind; sie
        // bekommen dabei die stabile Kennung.
        for candidateID in Set([remoteProviderAccountID, remote.id]) {
            guard var existing = try await dependencies.accountRepository.account(
                providerAccountID: candidateID,
                connectionID: connection.id
            ) else { continue }
            var changed = false
            if existing.providerAccountID != remoteProviderAccountID {
                existing.providerAccountID = remoteProviderAccountID
                changed = true
            }
            if Self.hasAutomaticName(existing, remote: remote, bankName: connection.institutionName), existing.name != fallbackName {
                existing.name = fallbackName
                changed = true
            }
            if changed {
                try await dependencies.accountRepository.upsert([existing])
            }
            return existing
        }

        // WP-MacUX (doppelte Konten nach Re-Connect): Jede (Wieder-)
        // Verbindung erhält eine neue Connection-ID: das KONTO darf
        // trotzdem nur einmal pro Provider-Konto existieren. Existiert es
        // unter einer früheren Verbindung, wird es auf die neue Verbindung
        // umgehängt statt dupliziert (Dedup über Source + Provider-ID).
        let existingAccounts = try await dependencies.accountRepository.accounts()
        let bankAccounts = existingAccounts.filter { $0.source == .openBanking }
        let relink = bankAccounts.first {
            $0.providerAccountID == remoteProviderAccountID || $0.providerAccountID == remote.id
        } ?? Self.uniqueIBANMatch(
            for: remote,
            connection: connection,
            among: bankAccounts.filter { !alreadySyncedAccountIDs.contains($0.id) }
        )
        if let relink {
            var relinked = relink
            relinked.providerAccountID = remoteProviderAccountID
            relinked.connectionID = connection.id
            relinked.institutionID = connection.institutionID
            relinked.isActive = true
            // MacUX-Audit #5: Alte, unbrauchbare „Bankkonto"-Fallback-Namen
            // werden beim Sync mit dem besseren Namen ersetzt.
            if Self.hasAutomaticName(relinked, remote: remote, bankName: connection.institutionName) {
                relinked.name = fallbackName
            }
            try await dependencies.accountRepository.upsert([relinked])
            await MainActor.run { dependencies.changeTracker.markChanged() }
            return relinked
        }

        var masked = remote.maskedIBAN
        if masked == nil, let rawOwner = remote.ownerName { masked = rawOwner }
        let account = Account(
            id: UUID(),
            connectionID: connection.id,
            institutionID: connection.institutionID,
            name: fallbackName,
            type: .checking,
            currency: remote.currency,
            maskedIdentifier: masked ?? "••••",
            ibanLast4: (remote.maskedIBAN ?? "").suffix(4).isEmpty ? nil : String((remote.maskedIBAN ?? "").suffix(4)),
            providerAccountID: remoteProviderAccountID,
            source: .openBanking
        )
        try await dependencies.accountRepository.upsert([account])
        await MainActor.run { dependencies.changeTracker.markChanged() }
        return account
    }

    static func defaultAccountName(bankName: String?, remote: RemoteBankAccount, sharesConnection: Bool) -> String {
        let last4 = String((remote.maskedIBAN ?? "").suffix(4)).trimmingCharacters(in: .whitespaces)
        if let bankName, !bankName.isEmpty {
            guard sharesConnection else { return bankName }
            // Mehrere Konten einer Verbindung: per IBAN-Ende unterscheiden,
            // ohne IBAN (Währungstöpfe wie bei Revolut) per Währung.
            return last4.isEmpty ? "\(bankName) \(remote.currency.rawValue)" : "\(bankName) ••\(last4)"
        }
        if let owner = remote.ownerName, !owner.isEmpty { return owner }
        if let providerID = remote.providerAccountID, providerID.count >= 4 {
            return "Konto ••\(String(providerID.suffix(4)))"
        }
        return "Konto \(remote.id.suffix(4))"
    }

    /// Vom Nutzer umbenannte Konten bleiben unangetastet; ersetzt werden nur
    /// die früheren Automatik-Namen (Kontoinhaber, „Bankkonto …").
    static func hasAutomaticName(_ account: Account, remote: RemoteBankAccount, bankName: String? = nil) -> Bool {
        if account.name.hasPrefix("Bankkonto") { return true }
        // Früher hießen mehrere Konten einer Verbindung nur nach der Bank.
        if let bankName, !bankName.isEmpty, account.name == bankName { return true }
        if let owner = remote.ownerName, !owner.isEmpty, account.name == owner { return true }
        return false
    }

    /// Hat die Bank dem Konto eine neue Kennung gegeben, erkennen es die
    /// letzten vier Stellen der IBAN wieder. Vier Stellen sind kein Beweis:
    /// nur bei derselben Bank und Währung und nur, wenn genau ein Konto passt.
    /// In derselben Verbindung zählt das nur für alte, sitzungsgebundene
    /// Kennungen (UUID); feste Kennungen gehören dort zu zwei Konten.
    private static func uniqueIBANMatch(
        for remote: RemoteBankAccount,
        connection: Connection,
        among accounts: [Account]
    ) -> Account? {
        let last4 = String((remote.maskedIBAN ?? "").suffix(4))
        guard last4.count == 4, last4.allSatisfy(\.isNumber) else { return nil }
        let matches = accounts.filter {
            $0.currency == remote.currency && $0.ibanLast4 == last4
                && ($0.institutionID == nil || $0.institutionID == connection.institutionID)
                && ($0.connectionID != connection.id
                    || $0.providerAccountID.flatMap(UUID.init(uuidString:)) != nil)
        }
        return matches.count == 1 ? matches.first : nil
    }

    /// Beginn des Umsatzabrufs: der ausdrücklich angefragte Beginn, sonst
    /// der letzte erfolgreiche Abruf mit sieben Tagen Überlappung, beim
    /// ersten Abruf `nil` (Standard der Bank). Auch der Vorabruf des
    /// Sammelabrufs fragt damit genau diesen Zeitraum an.
    ///
    /// Reicht eine offene Vormerkung weiter zurück (Hotel, Mietwagen),
    /// beginnt der Abruf vor ihr. Sonst erführe die App nie, dass sie
    /// weggefallen ist, und sie zählte neben der späteren Buchung weiter.
    static func fetchStart(
        for connection: Connection,
        historyStart: Date?,
        dependencies: any HasAccountRepository & HasTransactionRepository,
        calendar: Calendar = .current
    ) async throws -> Date? {
        guard let start = historyStart ?? overlapStart(afterLastSync: connection.lastSuccessfulSyncAt, calendar: calendar) else {
            return nil
        }
        var query = TransactionQuery()
        query.accountIDs = Set(try await dependencies.accountRepository.accounts()
            .filter { $0.connectionID == connection.id }.map(\.id))
        guard !query.accountIDs.isEmpty,
              let earliest = calendar.date(byAdding: .day, value: -longestPendingDays, to: start) else { return start }
        query.statuses = [.pending]
        query.sources = [.openBanking]
        let oldest = try await dependencies.transactionRepository.transactions(matching: query)
            .map(\.displayDate).filter { $0 >= earliest }.min()
        guard let oldest, let dayBefore = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: oldest)) else {
            return start
        }
        return min(start, dayBefore)
    }

    /// Weiter zurück fragt der Abruf nicht: Ohne neue Anmeldung geben Banken
    /// höchstens 90 Tage heraus.
    static let longestPendingDays = 80

    /// Letzter erfolgreicher Abruf minus sieben Tage Überlappung.
    static func overlapStart(afterLastSync lastSync: Date?, calendar: Calendar = .current) -> Date? {
        lastSync.flatMap { calendar.date(byAdding: .day, value: -7, to: $0) }
    }

    /// - Parameter historyStart: Ausdrücklich angefragter Beginn der Umsätze
    ///   (z. B. „ein Jahr zurück“ beim Verbinden). Ohne Angabe: seit dem
    ///   letzten Abruf mit Überlappung, beim ersten Abruf der Bank-Standard.
    func sync(connection: Connection, historyStart: Date? = nil) async throws -> BankSyncResult {
        guard let providerConnectionID = connection.providerConnectionID else {
            throw BankProviderError.missingCredentials
        }

        let state: RemoteConnectionState
        do {
            state = try await provider.connectionStatus(connectionID: providerConnectionID)
        } catch {
            Self.logger.error("Sync \(Self.short(connection.id), privacy: .private(mask: .hash)): Session-Status fehlgeschlagen: \(Self.describe(error), privacy: .public)")
            throw error
        }
        Self.logger.info("Sync \(Self.short(connection.id), privacy: .private(mask: .hash)): Status \(String(describing: state.authorization), privacy: .public), \(state.linkedAccountIDs.count, privacy: .public) Konten, Zustimmung bis \(state.consentValidUntil.map { AppDateFormatter.day($0) } ?? "unbekannt", privacy: .public)")
        guard state.authorization == .ready else {
            throw BankConnectionError.notAuthorized
        }
        let pipeline = ImportPipeline(
            providers: [],
            transactionRepository: dependencies.transactionRepository,
            ruleRepository: dependencies.ruleRepository,
            importBatchRepository: dependencies.importBatchRepository,
            merchantRepository: dependencies.merchantRepository,
            categoryRepository: dependencies.categoryRepository
        )

        // Fetch-Loop + Mapping + Commit laufen im Hintergrund
        // (Task.detached). Alle Captures sind Sendable (self, Connection,
        // ImportPipeline; AppDependencies ist vom Compiler geprüft
        // Sendable, der changeTracker ist MainActor-gebunden).
        // UI-relevante Updates (changeTracker, Connection-Upsert) bleiben
        // außerhalb bzw. hüpfen auf den MainActor.
        let calendar = Calendar.current
        let overlapStart = try await Self.fetchStart(
            for: connection, historyStart: historyStart, dependencies: dependencies, calendar: calendar
        )
        let (result, syncedAccountIDs) = try await Task.detached(priority: .userInitiated) {
            var imported = 0
            var updated = 0
            var duplicates = 0
            var synced = 0
            var syncedAccountIDs: [UUID] = []
            var earliest: Date?
            var hasStored = false
            do {
                for remoteAccountID in state.linkedAccountIDs {
                    let data: RemoteBankAccountData
                    let fetchedAt: Date
                    do {
                        data = try await provider.fetchAccountData(accountID: remoteAccountID, dateFrom: overlapStart)
                        fetchedAt = Date()
                    } catch {
                        Self.logger.error("Sync \(Self.short(connection.id), privacy: .private(mask: .hash)): Konto …\(remoteAccountID.suffix(4), privacy: .private(mask: .hash)) Abruf fehlgeschlagen: \(Self.describe(error), privacy: .public)")
                        throw error
                    }
                    Self.logger.info("Sync \(Self.short(connection.id), privacy: .private(mask: .hash)): Konto …\(remoteAccountID.suffix(4), privacy: .private(mask: .hash)) \(data.account.currency.rawValue, privacy: .public), \(data.transactions.count, privacy: .public) Umsätze ab \(overlapStart.map { AppDateFormatter.day($0) } ?? "Anfang", privacy: .public)")

                    guard !data.account.id.isEmpty else {
                        throw ImportError.parsingFailed(stage: "bankSync", reason: String(localized: "Konto \(remoteAccountID) lieferte keine Details."))
                    }

                    // Konten heißen nach ihrer Bank („DKB"), bei mehreren Konten
                    // derselben Verbindung mit IBAN-Ende. Ohne Banknamen wie bisher
                    // der Kontoinhaber, sonst das Kennungs-Ende.
                    let bankName = connection.institutionName
                        ?? connection.institutionID.flatMap { provider.institutionDisplayName(forInstitutionID: $0) }
                    let fallbackName = Self.defaultAccountName(
                        bankName: bankName,
                        remote: data.account,
                        sharesConnection: state.linkedAccountIDs.count > 1
                    )
                    hasStored = true
                    let account = try await ensureBankAccount(
                        remote: data.account,
                        connection: connection,
                        fallbackName: fallbackName,
                        alreadySyncedAccountIDs: Set(syncedAccountIDs)
                    )

                    if let accountEarliest = data.transactions.compactMap(\.bookingDate).min() {
                        earliest = min(earliest ?? accountEarliest, accountEarliest)
                    }
                    if provider.identifier == ConnectionProvider.enablebanking.rawValue {
                        // Doppelte derselben Bank-ID vor dem Abgleich zusammenführen:
                        // nur im Zeitraum dieser Antwort, denn nur dort kann der
                        // Abgleich auf sie treffen. Den ganzen Bestand prüft der
                        // Lauf beim App-Start.
                        let reportedDates = data.transactions.compactMap { $0.bookingDate ?? $0.valueDate }
                        if let first = reportedDates.min(), let last = reportedDates.max() {
                            try await EnableBankingExternalIDMigration(
                                transactionRepository: dependencies.transactionRepository
                            ).run(
                                accountID: account.id,
                                within: DateInterval(
                                    start: first.addingTimeInterval(-ImportPipeline.reconciliationMargin),
                                    end: last.addingTimeInterval(ImportPipeline.reconciliationMargin)
                                )
                            )
                        }
                    }
                    // Ein gebuchter Umsatz ohne Buchungs- und Wertstellungsdatum
                    // bekäme den Abrufzeitpunkt und landete im falschen Monat
                    // (Rule 17). Enable Banking weist solche Zeilen schon beim
                    // Lesen ab; diese Prüfung gilt für jeden Provider.
                    if data.transactions.contains(where: { $0.state == .booked && $0.bookingDate == nil && $0.valueDate == nil }) {
                        Self.logger.error("Sync \(Self.short(connection.id), privacy: .private(mask: .hash)): Konto …\(remoteAccountID.suffix(4), privacy: .private(mask: .hash)) gebuchter Umsatz ohne Datum, Abruf verworfen")
                        throw BankProviderError.invalidResponse(endpoint: "/transactions (booking_date fehlt)")
                    }
                    let ownerNames = [data.account.ownerName].compactMap { $0 }.filter { !$0.isEmpty }
                    let importedTxns: [ImportedTransaction] = data.transactions.compactMap { remoteTxn in
                        // Händler ist die Gegenseite, bei Gutschriften der Absender,
                        // nicht der Kontoinhaber selbst.
                        let counterparty = remoteTxn.counterparty
                        let merchantRaw = counterparty.name ?? remoteTxn.remittanceInformation
                        let counterpartyClass = CounterpartyClassifier.classify(
                            counterparty,
                            rawDescription: remoteTxn.remittanceInformation,
                            ownerNames: ownerNames
                        )
                        let status: TransactionStatus = remoteTxn.state == .pending ? .pending : .booked

                        return ImportedTransaction(
                            externalID: remoteTxn.externalID,
                            status: status,
                            kind: .unknown,
                            amount: Money(amount: remoteTxn.amount.amount, currency: remoteTxn.amount.currency),
                            // Gebucht ohne Buchungsdatum: Wertstellung statt Abrufzeit.
                            bookedAt: remoteTxn.bookingDate
                                ?? (remoteTxn.state == .pending ? nil : remoteTxn.valueDate),
                            authorizedAt: remoteTxn.state == .pending ? (remoteTxn.valueDate ?? remoteTxn.bookingDate) : nil,
                            rawDescription: remoteTxn.remittanceInformation ?? merchantRaw,
                            rawMerchantName: merchantRaw,
                            merchantDisplayName: merchantRaw,
                            counterpartyClass: counterpartyClass,
                            counterpartyLabel: counterpartyClass.map {
                                CounterpartyClassifier.displayName(
                                    for: $0,
                                    counterparty: counterparty,
                                    rawDescription: remoteTxn.remittanceInformation
                                )
                            }
                        )
                    }

                    let result = try await pipeline.commitParsedTransactions(
                        importedTxns,
                        source: .openBanking,
                        providerIdentifier: provider.identifier,
                        into: account.id,
                        // Die Antwort ist ab dem angefragten Beginn vollständig:
                        // Vormerkungen, die darin fehlen, gibt es nicht mehr.
                        pendingCompleteSince: overlapStart ?? .distantPast
                    )
                    if result.cancelledPendingCount > 0 {
                        Self.logger.info("Sync \(Self.short(connection.id), privacy: .private(mask: .hash)): Konto …\(remoteAccountID.suffix(4), privacy: .private(mask: .hash)) \(result.cancelledPendingCount, privacy: .public) Vormerkungen storniert (nicht mehr gemeldet)")
                    }

                    try await classifyEarlierTransfers(accountID: account.id, ownerNames: ownerNames)
                    if let balance = data.balance, balance.currency == account.currency {
                        try await dependencies.accountRepository.saveReportedBalance(
                            ReportedBalance(amount: balance, asOf: fetchedAt, source: .bank),
                            accountID: account.id
                        )
                    }

                    imported += result.importedCount
                    updated += result.updatedCount
                    duplicates += result.duplicateCount
                    synced += 1
                    syncedAccountIDs.append(account.id)
                }
            } catch {
                // Was dieser Abruf bis hier gespeichert hat, bleibt.
                if hasStored { await MainActor.run { dependencies.changeTracker.markChanged() } }
                throw error
            }
            return (
                BankSyncResult(
                    accountsSynced: synced,
                    importedCount: imported,
                    updatedCount: updated,
                    duplicateCount: duplicates,
                    earliestBookingDate: earliest
                ),
                syncedAccountIDs
            )
        }.value

        // Aktuellen Stand lesen und nur die Felder des Abrufs setzen: Wurde
        // die Verbindung währenddessen getrennt, legt der Abruf sie nicht
        // wieder an; andere Änderungen (z. B. der Bankname) bleiben.
        guard var updatedConnection = try await dependencies.connectionRepository.connection(id: connection.id) else {
            await MainActor.run { dependencies.changeTracker.markChanged() }
            Self.logger.info("Sync \(Self.short(connection.id), privacy: .private(mask: .hash)): Verbindung inzwischen getrennt, Stand nicht gespeichert")
            return result
        }
        updatedConnection.status = .active
        // Verbindungen von vor der Namensspeicherung bekommen ihren Banknamen.
        if updatedConnection.institutionName == nil, let institutionID = updatedConnection.institutionID {
            updatedConnection.institutionName = provider.institutionDisplayName(forInstitutionID: institutionID)
        }
        updatedConnection.lastSuccessfulSyncAt = Date()
        updatedConnection.updatedAt = Date()
        // Tatsächliches Zustimmungs-Ende vom Provider übernehmen, damit die
        // Ablauf-Warnung (T-10 Tage) vor der nötigen Re-Autorisierung greift.
        if let validUntil = state.consentValidUntil {
            updatedConnection.consentExpiresAt = validUntil
        }
        try await dependencies.connectionRepository.upsert([updatedConnection])
        if result.accountsSynced > 0 { await removeSupersededConnections(by: updatedConnection) }
        // Dasselbe Fenster wie der Abruf: Eine lange vorgemerkte Abhebung
        // kann erst jetzt gebucht sein. Nachgeladene ältere Umsätze zählen
        // nicht, dieses Bargeld ist längst ausgegeben.
        let mirrorStart = historyStart == nil
            ? overlapStart
            : Self.overlapStart(afterLastSync: connection.lastSuccessfulSyncAt, calendar: calendar)
        await mirrorCashWithdrawals(accountIDs: syncedAccountIDs, since: mirrorStart)
        await MainActor.run { dependencies.changeTracker.markChanged() }
        Self.logger.info("Sync \(Self.short(connection.id), privacy: .private(mask: .hash)) fertig: \(result.accountsSynced, privacy: .public) Konten, \(result.importedCount, privacy: .public) neu, \(result.updatedCount, privacy: .public) aktualisiert, \(result.duplicateCount, privacy: .public) Duplikate")

        return result
    }

    /// Ältere, noch offene Belastungen nachträglich einordnen: Umbuchungen
    /// aufs eigene Konto und Einzahlungen beim Broker. Sie zählen weiter als
    /// Ausgabe, bis die Gegenbuchung in der App ist (`LinkOwnTransfers`). Nur Belastungen:
    /// bei früher geladenen Gutschriften stand noch der Kontoinhaber statt
    /// des Absenders als Gegenseite. Vergebene Kategorien bleiben.
    func classifyEarlierTransfers(accountID: UUID, ownerNames: [String]) async throws {
        // Nur, was die Schleife unten überhaupt anfasst: Buchungen ohne
        // Kategorie und solche, die schon als Umbuchung oder Geldanlage
        // eingeordnet sind (Roadmap 3.3), nicht der ganze Kontobestand.
        let transactions = try await dependencies.transactionRepository.transactions(
            accountID: accountID,
            source: .openBanking,
            uncategorizedOrIn: [Category.transfers.id, Category.investments.id]
        )
        guard !transactions.isEmpty else { return }

        let categories = try await dependencies.categoryRepository.categories()
        let assignable = Set(CategoryHierarchy().assignableCategories(in: categories).map(\.id))
        var updates: [Transaction] = []
        for transaction in transactions {
            let counterparty = Counterparty(name: transaction.rawMerchantName)
            if transaction.categoryID == nil, transaction.amount.isNegative {
                guard let match = CounterpartyClassifier.classify(
                    counterparty,
                    rawDescription: transaction.rawDescription,
                    ownerNames: ownerNames
                ), assignable.contains(match.categoryID) else { continue }
                var updated = transaction
                updated.categoryID = match.categoryID
                updated.merchantDisplayName = CounterpartyClassifier.displayName(
                    for: match, counterparty: counterparty, rawDescription: transaction.rawDescription
                )
                updated.merchantID = nil
                updated.updatedAt = Date()
                updates.append(updated)
            } else if [Category.transfers.id, Category.investments.id].contains(transaction.categoryID),
                      ownerNames.contains(where: { CounterpartyClassifier.isSamePerson(transaction.effectiveMerchantName, $0) }) {
                // Früher eingeordnet, aber noch mit dem eigenen Namen als
                // Händler: lesbaren Namen nachziehen („Trade Republic").
                let kind: CounterpartyClass = transaction.categoryID == Category.investments.id ? .broker : .ownAccount
                var updated = transaction
                updated.merchantDisplayName = CounterpartyClassifier.displayName(
                    for: kind, counterparty: counterparty, rawDescription: transaction.rawDescription
                )
                updated.merchantID = nil
                updated.updatedAt = Date()
                updates.append(updated)
            }
        }
        guard !updates.isEmpty else { return }
        try await dependencies.transactionRepository.upsert(updates)
        try await LinkOwnTransfers(transactionRepository: dependencies.transactionRepository)
            .run(around: updates.map(\.displayDate))
        Self.logger.info("Sync: \(updates.count, privacy: .public) frühere Überweisungen eingeordnet")
    }

    /// Nach einer neuen Freigabe für dieselbe Bank hängen die Konten an der
    /// neuen Verbindung. Ältere Verbindungen dieser Bank, die kein Konto mehr
    /// haben, sind damit abgelöst; sie stünden sonst doppelt in der Liste und
    /// verlangten weiter eine Freigabe. Scheitert das, holt es der nächste
    /// Abruf nach.
    private func removeSupersededConnections(by connection: Connection) async {
        guard let institutionID = connection.institutionID else { return }
        do {
            let older = try await dependencies.connectionRepository.connections().filter {
                $0.provider == connection.provider && $0.institutionID == institutionID
                    && $0.createdAt < connection.createdAt
            }
            guard !older.isEmpty else { return }
            let usedIDs = Set(try await dependencies.accountRepository.accounts().compactMap(\.connectionID))
            for old in older where !usedIDs.contains(old.id) {
                try await dependencies.connectionRepository.delete(id: old.id)
                Self.logger.info("Sync \(Self.short(connection.id), privacy: .private(mask: .hash)): abgelöste Verbindung \(Self.short(old.id), privacy: .private(mask: .hash)) entfernt")
            }
        } catch {
            Self.logger.error("Abgelöste Verbindungen nicht entfernt: \(Self.describe(error), privacy: .public)")
        }
    }

    /// Bargeld-Automatik: erkannte Abhebungen im Sync-Fenster ins
    /// eingestellte Bargeldkonto spiegeln. Fehler brechen den Sync nicht ab.
    private func mirrorCashWithdrawals(accountIDs: [UUID], since: Date?) async {
        guard dependencies.preferences.cashWithdrawalTargetAccountID != nil, !accountIDs.isEmpty else { return }
        do {
            var query = TransactionQuery()
            query.accountIDs = Set(accountIDs)
            if let since {
                query.dateInterval = DateInterval(start: since, end: Date.distantFuture)
            }
            let candidates = try await dependencies.transactionRepository.transactions(matching: query)
            let created = try await MirrorCashWithdrawal(dependencies: dependencies).mirrorDetectedWithdrawals(in: candidates)
            if created > 0 {
                Self.logger.info("Bargeld-Automatik: \(created, privacy: .public) Abhebungen gutgeschrieben")
            }
        } catch {
            Self.logger.error("Bargeld-Automatik fehlgeschlagen: \(Self.describe(error), privacy: .public)")
        }
    }

    // MARK: - Logging-Helfer (keine Secrets, keine vollständigen Kennungen)

    private static func short(_ id: UUID) -> String {
        String(id.uuidString.prefix(8))
    }

    /// Pfad ohne Konto- und Sitzungskennungen (nur deren letzte vier
    /// Zeichen), damit Logs nichts enthalten, womit sich ein Konto abfragen
    /// ließe.
    /// - Parameter keepingSuffix: `false` für Texte, die öffentlich im Log
    ///   stehen: dann bleibt von einer Kennung gar nichts übrig.
    static func redacted(_ endpoint: String, keepingSuffix: Bool = true) -> String {
        endpoint.split(separator: "/", omittingEmptySubsequences: false).map { segment in
            guard segment.count >= 16 else { return String(segment) }
            return keepingSuffix ? "…" + segment.suffix(4) : "…"
        }.joined(separator: "/")
    }

    static func describe(_ error: Error) -> String {
        if case BankProviderError.requestFailed(let endpoint, let status, _) = error {
            return "HTTP \(status) bei \(redacted(endpoint, keepingSuffix: false))"
        }
        if case BankProviderError.invalidResponse(let endpoint) = error {
            return "unlesbare Antwort bei \(redacted(endpoint, keepingSuffix: false))"
        }
        if case BankProviderError.missingCredentials = error {
            return "keine Zugangsdaten"
        }
        return String(describing: type(of: error))
    }
}
