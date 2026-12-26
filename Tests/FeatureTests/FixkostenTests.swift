import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("Fixkosten")
struct FixkostenTests {
    private func makeCommitment(
        name: String = "Spotify",
        direction: RecurringCommitment.Direction = .expense,
        amount: Decimal = Decimal(string: "10.99")!,
        policy: RecurringCommitment.AmountPolicy = .fixed
    ) -> RecurringCommitment {
        RecurringCommitment(
            name: name,
            merchantKey: CategoryRuleEngine.normalizedKey(name),
            direction: direction,
            cadence: .monthly,
            amountPolicy: policy,
            expectedAmount: amount,
            currency: .eur
        )
    }

    private func txn(
        merchant: String,
        amount: Decimal,
        dayOffset: Int = 0
    ) -> Transaction {
        let calendar = Calendar(identifier: .gregorian)
        return Transaction(
            accountID: UUID(),
            source: .demo,
            externalID: UUID().uuidString,
            kind: .purchase,
            amount: Money(amount: amount, currency: .eur),
            bookedAt: calendar.date(byAdding: .day, value: dayOffset, to: Date()),
            rawDescription: merchant,
            rawMerchantName: merchant,
            merchantDisplayName: merchant
        )
    }

    @Test("Paid-Matching: Merchant-Signatur + Richtung + Fix-Betragstoleranz")
    func paidMatching() {
        let commitment = makeCommitment(name: "Spotify", amount: Decimal(string: "10.99")!)

        // Passend
        let match = txn(merchant: "SPOTIFY AB", amount: -Decimal(string: "10.99")!)
        #expect(!RecurringPaymentMatcher.matchingTransactions(for: commitment, in: [match]).isEmpty)

        // Falscher Betrag (fix, über Toleranz)
        let wrongAmount = txn(merchant: "SPOTIFY AB", amount: -Decimal(string: "49.99")!)
        #expect(RecurringPaymentMatcher.matchingTransactions(for: commitment, in: [wrongAmount]).isEmpty)

        // Falsche Richtung (Einnahme)
        var income = txn(merchant: "SPOTIFY AB", amount: Decimal(string: "10.99")!)
        income.kind = .income
        #expect(RecurringPaymentMatcher.matchingTransactions(for: commitment, in: [income]).isEmpty)

        // Rückerstattungen, ausgeschlossene Buchungen und manuelle Transfers
        // dürfen nicht als bezahlte Fixkosten gelten.
        var refund = txn(merchant: "SPOTIFY AB", amount: -Decimal(string: "10.99")!)
        refund.kind = .refund
        #expect(RecurringPaymentMatcher.matchingTransactions(for: commitment, in: [refund]).isEmpty)

        var excluded = txn(merchant: "SPOTIFY AB", amount: -Decimal(string: "10.99")!)
        excluded.excludedFromAnalytics = true
        #expect(RecurringPaymentMatcher.matchingTransactions(for: commitment, in: [excluded]).isEmpty)

        let manualTransfer = EffectiveTransactionResolver().applying(
            annotation: TransactionAnnotation(
                transactionID: match.id,
                manualKindOverride: .transfer
            ),
            to: match
        )
        #expect(RecurringPaymentMatcher.matchingTransactions(for: commitment, in: [manualTransfer]).isEmpty)

        // Fremder Merchant
        let other = txn(merchant: "NETFLIX", amount: -Decimal(string: "10.99")!)
        #expect(RecurringPaymentMatcher.matchingTransactions(for: commitment, in: [other]).isEmpty)
    }

    @Test("Paid-Matching greift auch über Bank-Rohtext, wenn der Anzeigename bereinigt ist")
    func paidMatchingUsesRawBankFields() {
        var commitment = makeCommitment(name: "Miete", amount: Decimal(string: "985.00")!)
        commitment.merchantKey = "MIETE MUSTERSTRASSE"
        let calendar = Calendar(identifier: .gregorian)
        let rent = Transaction(
            accountID: UUID(),
            source: .demo,
            externalID: UUID().uuidString,
            kind: .purchase,
            amount: Money(amount: -Decimal(string: "985.00")!, currency: .eur),
            bookedAt: calendar.date(byAdding: .day, value: -3, to: Date()),
            rawDescription: "MIETE MUSTERSTRASSE 12",
            rawMerchantName: "MIETE MUSTERSTRASSE 12",
            merchantDisplayName: "Vermieter Musterstraße"
        )
        #expect(RecurringPaymentMatcher.matchingTransactions(for: commitment, in: [rent]).map(\.id) == [rent.id])

        // Betragstoleranz gilt weiterhin auch beim Rohtext-Treffer.
        var wrongAmount = rent
        wrongAmount.amount = Money(amount: -Decimal(string: "120.00")!, currency: .eur)
        #expect(RecurringPaymentMatcher.matchingTransactions(for: commitment, in: [wrongAmount]).isEmpty)
    }

    @Test("Fluctuating-Policy matcht ohne Betragskriterium (z. B. Strom)")
    func fluctuatingMatching() {
        let commitment = makeCommitment(
            name: "Stadtwerke",
            amount: Decimal(string: "80.00")!,
            policy: .fluctuating
        )
        let match = txn(merchant: "STADTWERKE MONATSABRECHNUNG", amount: -Decimal(string: "143.87")!)
        #expect(!RecurringPaymentMatcher.matchingTransactions(for: commitment, in: [match]).isEmpty)
    }

    @Test("Income-Commitment matcht positive Gehaltsbuchung (#117)")
    func incomeCommitment() {
        let salary = makeCommitment(name: "Acme GmbH Gehalt", direction: .income, amount: Decimal(string: "2850.00")!)
        var income = txn(merchant: "ACME GMBH GEHALT", amount: Decimal(string: "2850.00")!)
        income.kind = .income
        #expect(!RecurringPaymentMatcher.matchingTransactions(for: salary, in: [income]).isEmpty)
    }

    // MARK: - WP4: Identity = merchantKey, nicht Display-Name

    @Test("Umbenennen bricht das Matching nicht (Identity bleibt merchantKey)")
    func renameDoesNotBreakMatching() {
        var commitment = makeCommitment(name: "Spotify", amount: Decimal(string: "10.99")!)
        let match = txn(merchant: "SPOTIFY AB", amount: -Decimal(string: "10.99")!)

        #expect(!RecurringPaymentMatcher.matchingTransactions(for: commitment, in: [match]).isEmpty)

        // Nutzer benennt das Abo um: Matching muss weiter funktionieren.
        commitment.name = "Musik-Abo"
        #expect(!RecurringPaymentMatcher.matchingTransactions(for: commitment, in: [match]).isEmpty)
    }

    @Test("Merchant-Varianten matchen über den normalisierten Key")
    func merchantVariantNormalization() {
        let commitment = makeCommitment(name: "Spotify", amount: Decimal(string: "10.99")!)
        let variants = [
            txn(merchant: "SPOTIFY AB", amount: -Decimal(string: "10.99")!),
            txn(merchant: "Spotify Stockholm", amount: -Decimal(string: "10.99")!),
            txn(merchant: "spotify premium", amount: -Decimal(string: "10.99")!)
        ]
        for variant in variants {
            #expect(!RecurringPaymentMatcher.matchingTransactions(for: commitment, in: [variant]).isEmpty)
        }
    }

    @Test("Ein Händler im Inneren eines anderen Worts bezahlt den Plan nicht")
    func merchantKeyMatchesWholeWords() {
        let commitment = makeCommitment(name: "Rewe", amount: 20)
        #expect(RecurringPaymentMatcher.matchingTransactions(for: commitment, in: [txn(merchant: "BREWERY", amount: -20)]).isEmpty)
        #expect(RecurringPaymentMatcher.matchingTransactions(for: commitment, in: [txn(merchant: "REWE Markt", amount: -20)]).count == 1)
    }

    @Test("Manuelles Commitment ohne merchantKey passt nur über den Betrag")
    func manualWithoutKeyNoHeuristic() {
        // Der Name ist keine Identity: ohne merchantKey zählt nur ein fester
        // Betrag auf den Cent, nie der gleich klingende Händlername.
        let manual = RecurringCommitment(
            name: "Netflix",
            merchantKey: nil,
            direction: .expense,
            cadence: .monthly,
            amountPolicy: .fixed,
            expectedAmount: Decimal(string: "13.99")!,
            currency: .eur
        )
        let sameAmount = txn(merchant: "IRGENDWER", amount: -Decimal(string: "13.99")!)
        let sameName = txn(merchant: "NETFLIX", amount: -Decimal(string: "17.99")!)
        #expect(RecurringPaymentMatcher.matchingTransactions(for: manual, in: [sameAmount]).count == 1)
        #expect(RecurringPaymentMatcher.matchingTransactions(for: manual, in: [sameName]).isEmpty)
    }

    @Test("Ohne Händler zählt nur derselbe Betrag, höchstens fünf Tage neben dem Termin")
    func manualWithoutKeyNeedsExactAmountAndDate() throws {
        let calendar = Calendar.berlin
        func day(_ month: Int, _ day: Int) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12)))
        }
        func commitment(_ cadence: RecurringCommitment.Cadence) throws -> RecurringCommitment {
            RecurringCommitment(
                name: "Zahnarzt", merchantKey: nil, direction: .expense, cadence: cadence,
                amountPolicy: .fixed, expectedAmount: 80, currency: .eur,
                nextExpectedDate: try day(3, 28)
            )
        }
        func matches(_ amount: String, _ date: Date, cadence: RecurringCommitment.Cadence = .monthly) throws -> Bool {
            let transaction = Transaction(
                accountID: UUID(), source: .demo, externalID: UUID().uuidString, status: .booked, kind: .purchase,
                amount: Money(amount: try #require(Decimal(string: amount)), currency: .eur),
                bookedAt: date, rawDescription: "MARKT", rawMerchantName: "MARKT"
            )
            return try !RecurringPaymentMatcher
                .matchingTransactions(for: commitment(cadence), in: [transaction], calendar: calendar).isEmpty
        }
        #expect(try matches("-80", day(3, 28)))
        #expect(try !matches("-79.93", day(3, 28)))
        #expect(try matches("-80", day(3, 23)))
        #expect(try !matches("-80", day(3, 22)))
        #expect(try matches("-80", day(4, 2)))
        #expect(try !matches("-80", day(4, 3)))
        // Frühere und spätere Termine derselben Reihe zählen ebenso.
        #expect(try matches("-80", day(1, 30)))
        #expect(try matches("-80", day(6, 26)))
        #expect(try !matches("-80", day(4, 28), cadence: .quarterly))
        #expect(try matches("-80", day(6, 28), cadence: .quarterly))
        #expect(try matches("-80", day(4, 6), cadence: .weekly))
        #expect(try !matches("-80", day(4, 7), cadence: .weekly))
    }

    @Test("Leerer/Whitespace-merchantKey wird nicht als Identity genutzt")
    func emptyKeyNoMatch() {
        let manual = RecurringCommitment(
            name: "Netflix",
            merchantKey: "   ",
            direction: .expense,
            cadence: .monthly,
            amountPolicy: .fixed,
            expectedAmount: Decimal(string: "13.99")!,
            currency: .eur
        )
        // Leerer Schlüssel = kein Schlüssel: der Name allein passt nicht.
        let txn = txn(merchant: "NETFLIX", amount: -Decimal(string: "15.49")!)
        #expect(RecurringPaymentMatcher.matchingTransactions(for: manual, in: [txn]).isEmpty)
    }

    @Test("Persistenz: Commitment + Occurrences, Delete entfernt Occurrences")
    func persistenceRoundtrip() async throws {
        let dependencies = try AppDependencies.inMemory()
        let commitment = makeCommitment()
        try await dependencies.recurringCommitmentRepository.upsert([commitment])

        let loaded = try await dependencies.recurringCommitmentRepository.commitments()
        #expect(loaded.count == 1)
        #expect(loaded.first?.name == "Spotify")

        let txn = txn(merchant: "SPOTIFY AB", amount: -Decimal(string: "10.99")!)
        try await dependencies.transactionRepository.upsert([txn])
        try await dependencies.recurringCommitmentRepository.addOccurrence(
            RecurringOccurrence(commitmentID: commitment.id, transactionID: txn.id)
        )
        let occurrences = try await dependencies.recurringCommitmentRepository.occurrences(commitmentID: commitment.id)
        #expect(occurrences.count == 1)

        try await dependencies.recurringCommitmentRepository.delete(id: commitment.id)
        #expect(try await dependencies.recurringCommitmentRepository.commitments().isEmpty)
        #expect(try await dependencies.recurringCommitmentRepository.occurrences(commitmentID: commitment.id).isEmpty)
        #expect(try await dependencies.transactionRepository.count() == 1) // Transaktion bleibt
    }

    @Test("Historie berücksichtigt Ausschluss, Refund und manuelle Transfer-Korrektur")
    func historyUsesEffectiveTransactionSemantics() async throws {
        let dependencies = try AppDependencies.inMemory()
        let commitment = makeCommitment()
        try await dependencies.recurringCommitmentRepository.upsert([commitment])

        let calendar = Calendar.current
        let now = Date()
        let currentComponents = calendar.dateComponents([.year, .month], from: now)
        let monthStart = calendar.date(from: currentComponents)!
        let day = min(calendar.component(.day, from: now), 20)
        var excludedPurchase = txn(merchant: "SPOTIFY AB", amount: -Decimal(string: "10.99")!)
        excludedPurchase.bookedAt = calendar.date(byAdding: .day, value: day - 1, to: monthStart)
        var manualTransfer = txn(merchant: "SPOTIFY AB", amount: -Decimal(string: "10.99")!)
        manualTransfer.bookedAt = calendar.date(byAdding: .month, value: -1, to: monthStart)
        manualTransfer.bookedAt = calendar.date(byAdding: .day, value: day - 1, to: manualTransfer.bookedAt!)
        var refund = txn(merchant: "SPOTIFY AB", amount: -Decimal(string: "10.99")!)
        refund.kind = .refund
        refund.bookedAt = calendar.date(byAdding: .month, value: -2, to: monthStart)
        refund.bookedAt = calendar.date(byAdding: .day, value: day - 1, to: refund.bookedAt!)

        try await dependencies.transactionRepository.upsert([excludedPurchase, manualTransfer, refund])
        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: excludedPurchase.id, excludedFromAnalytics: true),
            TransactionAnnotation(transactionID: manualTransfer.id, manualKindOverride: .transfer)
        ])

        let model = FixkostenModel(dependencies: dependencies)
        await model.load()

        #expect(model.actionError == nil)
        #expect(model.currentPeriodResolutions[commitment.id]?.paidCount == 0)
        #expect(model.suggestions.isEmpty)
    }

    private static func isolatedSuite() -> String {
        "FixkostenTests-\(UUID().uuidString)"
    }

    /// Lädt eine monatliche Netflix-Reihe, die als Vorschlag erkannt wird.
    /// Eigene Defaults-Suite, weil Ausblenden dort gespeichert wird.
    private func loadedSuggestion(
        suite: String,
        wrapping: (AppDependencies) -> AppDependencies = { $0 }
    ) async throws -> (model: FixkostenModel, series: RecurringSeries) {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur, userDefaultsSuiteName: suite)
        let accountID = UUID()
        let history = [-90, -60, -30, -1].map { offset in
            var transaction = txn(merchant: "NETFLIX", amount: -Decimal(string: "13.99")!, dayOffset: offset)
            transaction.accountID = accountID
            return transaction
        }
        try await dependencies.transactionRepository.upsert(history)

        let model = FixkostenModel(dependencies: wrapping(dependencies))
        await model.load()
        return (model, try #require(model.suggestions.first))
    }

    @Test("Vorschläge ohne Zahlungsplan: fehlgeschlagenes Bestätigen und Nachladen werden gemeldet")
    func suggestionFailuresAreReported() async throws {
        let suite = Self.isolatedSuite()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        var repository: FailableRecurringCommitmentRepository?
        let (model, series) = try await loadedSuggestion(suite: suite) { dependencies in
            let failable = FailableRecurringCommitmentRepository(base: dependencies.recurringCommitmentRepository)
            repository = failable
            return dependencies.replacing(commitments: failable)
        }
        let failable = try #require(repository)

        await failable.setFailing([.upsert])
        #expect(await model.confirmSuggestion(series, categoryID: nil) == false)
        #expect(model.actionError != nil)
        #expect(model.suggestions.map(\.id) == [series.id])

        // Die Vorschläge bleiben stehen; der Ladefehler gehört als Hinweis darüber.
        await failable.setFailing([.allOccurrences])
        await model.load()
        #expect(model.commitments.isEmpty)
        #expect(model.hasContent)
        #expect(model.loadState.failureMessage != nil)
    }

    @Test("Ausgeblendeter Vorschlag lässt sich zurückholen und per Widerrufen wiederherstellen")
    func dismissedSuggestionCanBeRestored() async throws {
        let suite = Self.isolatedSuite()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let (model, series) = try await loadedSuggestion(suite: suite)

        await model.dismissSuggestion(series)
        #expect(model.suggestions.isEmpty)
        #expect(model.hiddenSuggestions.map(\.id) == [series.id])
        #expect(model.lastDismissedSuggestion?.id == series.id)

        await model.undoLastSuggestionAction()
        #expect(model.suggestions.map(\.id) == [series.id])
        #expect(model.hiddenSuggestions.isEmpty)
        #expect(model.lastDismissedSuggestion == nil)

        await model.dismissSuggestion(series)
        await model.restoreSuggestion(series)
        #expect(model.suggestions.map(\.id) == [series.id])
    }

    @Test("Bestätigen lässt sich widerrufen: Zahlungsplan weg, Vorschlag wieder offen")
    func confirmedSuggestionCanBeUndone() async throws {
        let suite = Self.isolatedSuite()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let (model, series) = try await loadedSuggestion(suite: suite)

        #expect(await model.confirmSuggestion(series, categoryID: nil))
        #expect(model.commitments.count == 1)
        #expect(model.suggestions.isEmpty)
        #expect(model.lastSuggestionUndo?.undoName == "Vorschlag bestätigen")

        await model.undoLastSuggestionAction()
        #expect(model.commitments.isEmpty)
        #expect(model.suggestions.map(\.id) == [series.id])
        #expect(model.hiddenSuggestions.isEmpty)
        #expect(model.lastSuggestionUndo == nil)
    }

    @Test("Nächster Termin wird fortgeschrieben und stimmt mit der Vorschau überein")
    func nextDateAdvancesPastStoredAnchor() async throws {
        let dependencies = try AppDependencies.inMemory()
        let calendar = Calendar.current
        let now = Date()
        var monthly = makeCommitment()
        monthly.nextExpectedDate = calendar.date(byAdding: .month, value: -2, to: now)
        var yearly = makeCommitment(name: "Versicherung")
        yearly.cadence = .yearly
        yearly.nextExpectedDate = calendar.date(byAdding: .month, value: -8, to: now)
        let unplanned = makeCommitment(name: "Ohne Termin")
        try await dependencies.recurringCommitmentRepository.upsert([monthly, yearly, unplanned])

        let model = FixkostenModel(dependencies: dependencies)
        await model.load()

        #expect(model.actionError == nil)
        let nextMonthly = try #require(model.nextExpectedDates[monthly.id])
        let nextYearly = try #require(model.nextExpectedDates[yearly.id])
        #expect(nextMonthly >= now)
        #expect(nextYearly >= now)
        #expect(calendar.component(.day, from: nextYearly) == calendar.component(.day, from: yearly.nextExpectedDate!))
        // Am Monatsersten liegen zwei Monatstermine im 30-Tage-Fenster; der
        // früheste ist der nächste Termin.
        let monthlyEntries = model.upcomingWithin30Days.filter { $0.commitment.id == monthly.id }
        #expect(monthlyEntries.map(\.scheduledDate).min() == nextMonthly)
        #expect(model.nextExpectedDates[unplanned.id] == nil)
        #expect(!model.upcomingWithin30Days.contains { $0.commitment.id == unplanned.id })
    }

    @Test("Termine hängen an der letzten Zahlung aus dem Vormonat, wie in der Übersicht")
    func scheduleFollowsLastPaymentFromPreviousMonth() async throws {
        let dependencies = try AppDependencies.inMemory()
        let calendar = Calendar.current
        let now = Date()
        let monthStart = try #require(calendar.date(from: calendar.dateComponents([.year, .month], from: now)))
        // Immer im Vormonat (Tag 18 bis 21), im laufenden Monat noch keine Zahlung.
        let paymentDate = try #require(calendar.date(byAdding: .day, value: -10, to: monthStart))
        let paymentDay = calendar.component(.day, from: paymentDate)

        var commitment = makeCommitment()
        // Gespeicherter Plan zeigt auf einen anderen Tag als die echte Zahlung.
        commitment.nextExpectedDate = calendar.date(byAdding: .day, value: 2, to: monthStart)
        try await dependencies.recurringCommitmentRepository.upsert([commitment])
        var payment = txn(merchant: "Spotify", amount: Decimal(string: "-10.99")!)
        payment.bookedAt = paymentDate
        try await dependencies.transactionRepository.upsert([payment])

        let model = FixkostenModel(dependencies: dependencies)
        await model.load()

        #expect(model.actionError == nil)
        #expect(model.latestOccurrenceDates[commitment.id] == paymentDate)
        let next = try #require(model.nextExpectedDates[commitment.id])
        #expect(calendar.component(.day, from: next) == paymentDay)

        // Dieselben offenen Termine wie die Übersicht (gleicher Rückblick,
        // gleiche letzte Zahlung).
        let windowEnd = try #require(calendar.date(byAdding: .day, value: 30, to: now))
        let dashboardDates = RecurringOccurrenceResolver().openOccurrences(
            commitment: commitment,
            explicitOccurrences: [],
            allTransactions: [payment],
            now: now,
            end: windowEnd,
            calendar: calendar,
            latestPaymentDate: paymentDate
        ).map(\.scheduledDate)
        let screenDates = model.upcomingWithin30Days
            .filter { $0.commitment.id == commitment.id }
            .map(\.scheduledDate)
        #expect(screenDates == dashboardDates)
    }
}
