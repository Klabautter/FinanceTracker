import Foundation
import Testing

@testable import FinanceTracker

/// Dieselbe Enable-Banking-Buchung darf nicht doppelt erscheinen, etwa nach
/// dem Abgleich zweier Geräte.
@MainActor
@Suite("Enable Banking: Doppelte mit derselben Buchungs-ID")
struct EnableBankingReauthDuplicateTests {
    @Test("Doppelte werden zusammengeführt: Nutzerdaten bleiben, Absender kommt neu")
    func mergesDuplicates() async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .openBanking)
        try await dependencies.accountRepository.upsert([account])
        let day = try #require(Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 8, day: 31)))
        let old = Transaction(
            accountID: account.id, source: .openBanking, externalID: "eb-2026-08-31.0",
            kind: .income, amount: Money(amount: 1034, currency: .eur), bookedAt: day,
            rawDescription: "Foerd.-Nr", rawMerchantName: "Max Alexander Mustermann",
            categoryID: Category.income.id, createdAt: Date(timeIntervalSince1970: 1_000)
        )
        let new = Transaction(
            accountID: account.id, source: .openBanking, externalID: "eb-2026-08-31.0",
            kind: .income, amount: Money(amount: 1034, currency: .eur), bookedAt: day,
            rawDescription: "Foerd.-Nr", rawMerchantName: "Landeshauptstadt Muenchen",
            merchantDisplayName: "Landeshauptstadt Muenchen", createdAt: Date(timeIntervalSince1970: 2_000)
        )
        // Andere Buchung desselben Tages mit anderem Index bleibt eigenständig.
        let other = Transaction(
            accountID: account.id, source: .openBanking, externalID: "eb-2026-08-31.1",
            kind: .purchase, amount: Money(amount: -20, currency: .eur), bookedAt: day,
            rawMerchantName: "REWE", createdAt: Date(timeIntervalSince1970: 1_000)
        )
        try await dependencies.transactionRepository.upsert([old, new, other])

        let migration = EnableBankingExternalIDMigration(transactionRepository: dependencies.transactionRepository)
        let outcome = try await migration.run()

        #expect(outcome.merged == 1)
        let stored = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(stored.count == 2)
        let kept = try #require(stored.first { $0.id == old.id })
        #expect(kept.externalID == "eb-2026-08-31.0")
        #expect(kept.rawMerchantName == "Landeshauptstadt Muenchen")
        #expect(kept.categoryID == Category.income.id)
        #expect(stored.first { $0.id == other.id }?.externalID == "eb-2026-08-31.1")
        // Zweiter Lauf ändert nichts.
        #expect(try await migration.run() == .init())
    }

    @Test("Notiz, Beleg, Aufteilung und die zuletzt gewählte Kategorie der entfernten Zeile bleiben erhalten")
    func keepsUserDataOfRemovedDuplicate() async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .openBanking)
        try await dependencies.accountRepository.upsert([account])
        let day = Date(timeIntervalSince1970: 1_790_000_000)
        func row(category: UUID, created: TimeInterval, updated: TimeInterval) -> Transaction {
            Transaction(
                accountID: account.id, source: .openBanking, externalID: "eb-y.0",
                kind: .purchase, amount: Money(amount: -10, currency: .eur), bookedAt: day,
                rawMerchantName: "Laden", categoryID: category,
                createdAt: Date(timeIntervalSince1970: created), updatedAt: Date(timeIntervalSince1970: updated)
            )
        }
        let kept = row(category: Category.other.id, created: 1_000, updated: 1_000)
        let removed = row(category: Category.groceries.id, created: 2_000, updated: 3_000)
        try await dependencies.transactionRepository.upsert([kept, removed])
        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: kept.id, reviewed: true),
            TransactionAnnotation(transactionID: removed.id, note: "Geschenk")
        ])
        try await dependencies.transactionSplitRepository.replaceAll(parentTransactionID: removed.id, with: [
            TransactionSplitLine(parentTransactionID: removed.id, amount: 10)
        ])
        let receipt = TransactionAttachment(
            transactionID: removed.id, fileName: "b.pdf", mimeType: "application/pdf", localRelativePath: "x/b.pdf"
        )
        try await dependencies.transactionAttachmentRepository.add(receipt)

        let outcome = try await EnableBankingExternalIDMigration(transactionRepository: dependencies.transactionRepository).run()

        #expect(outcome.merged == 1)
        let stored = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(stored.map(\.id) == [kept.id])
        #expect(stored.first?.categoryID == Category.groceries.id)
        let annotation = try await dependencies.transactionAnnotationRepository.annotation(transactionID: kept.id)
        #expect(annotation?.note == "Geschenk")
        #expect(annotation?.reviewed == true)
        #expect(try await dependencies.transactionSplitRepository.splitLines(parentTransactionID: kept.id).count == 1)
        #expect(try await dependencies.transactionAttachmentRepository.attachments(transactionID: kept.id).map(\.id) == [receipt.id])
    }

    @Test("Gleiche Referenz, aber anderer Betrag: nicht verschmelzen")
    func keepsDifferentBookings() async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .openBanking)
        try await dependencies.accountRepository.upsert([account])
        let day = Date()
        let first = Transaction(accountID: account.id, source: .openBanking, externalID: "eb-x.0",
                                amount: Money(amount: -10, currency: .eur), bookedAt: day,
                                createdAt: Date(timeIntervalSince1970: 1))
        let second = Transaction(accountID: account.id, source: .openBanking, externalID: "eb-x.0",
                                 amount: Money(amount: -99, currency: .eur), bookedAt: day,
                                 createdAt: Date(timeIntervalSince1970: 2))
        try await dependencies.transactionRepository.upsert([first, second])

        let outcome = try await EnableBankingExternalIDMigration(transactionRepository: dependencies.transactionRepository).run()

        #expect(outcome.merged == 0)
        #expect(try await dependencies.transactionRepository.transactions(matching: TransactionQuery()).count == 2)
    }

    @Test("Eine vom Nutzer gewählte Kategorie gilt auch gegen eine neuere, nie bearbeitete Zeile")
    func userCategoryBeatsNewerAutomaticOne() async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .openBanking)
        try await dependencies.accountRepository.upsert([account])
        func row(category: UUID, created: TimeInterval, updated: TimeInterval) -> Transaction {
            Transaction(
                accountID: account.id, source: .openBanking, externalID: "eb-z.0",
                kind: .purchase, amount: Money(amount: -10, currency: .eur), bookedAt: Date(timeIntervalSince1970: 1_790_000_000),
                rawMerchantName: "Laden", categoryID: category,
                createdAt: Date(timeIntervalSince1970: created), updatedAt: Date(timeIntervalSince1970: updated)
            )
        }
        let edited = row(category: Category.groceries.id, created: 1_000, updated: 2_000)
        let automatic = row(category: Category.other.id, created: 5_000, updated: 5_000)
        try await dependencies.transactionRepository.upsert([edited, automatic])

        let outcome = try await EnableBankingExternalIDMigration(transactionRepository: dependencies.transactionRepository).run()

        #expect(outcome.merged == 1)
        #expect(try await dependencies.transactionRepository.transactions(matching: TransactionQuery()).map(\.categoryID) == [Category.groceries.id])
    }
}
