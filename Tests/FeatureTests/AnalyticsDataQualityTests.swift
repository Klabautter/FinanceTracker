import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

private enum InjectedRepositoryFailure: Error {
    case read
}

private struct FailingAnnotationRepository: TransactionAnnotationRepository {
    let base: any TransactionAnnotationRepository

    func annotations(transactionIDs: Set<UUID>) async throws -> [TransactionAnnotation] {
        throw InjectedRepositoryFailure.read
    }

    func annotation(transactionID: UUID) async throws -> TransactionAnnotation? {
        try await base.annotation(transactionID: transactionID)
    }

    func upsert(_ annotations: [TransactionAnnotation]) async throws {
        try await base.upsert(annotations)
    }

    func delete(transactionID: UUID) async throws {
        try await base.delete(transactionID: transactionID)
    }

    func deleteAll() async throws {
        try await base.deleteAll()
    }
}

private struct FailingSplitRepository: TransactionSplitRepository {
    let base: any TransactionSplitRepository

    func allSplitLines() async throws -> [TransactionSplitLine] {
        try await base.allSplitLines()
    }

    func deleteAll() async throws {
        try await base.deleteAll()
    }

    func splitLines(parentTransactionID: UUID) async throws -> [TransactionSplitLine] {
        try await base.splitLines(parentTransactionID: parentTransactionID)
    }

    func splitLines(parentTransactionIDs: Set<UUID>) async throws -> [TransactionSplitLine] {
        throw InjectedRepositoryFailure.read
    }

    func replaceAll(parentTransactionID: UUID, with lines: [TransactionSplitLine]) async throws {
        try await base.replaceAll(parentTransactionID: parentTransactionID, with: lines)
    }

    func deleteAll(parentTransactionID: UUID) async throws {
        try await base.deleteAll(parentTransactionID: parentTransactionID)
    }
}

@MainActor
@Suite("AnalyticsDataQuality")
struct AnalyticsDataQualityTests {
    @Test("Analytics meldet Split-Read-Fehler statt einer unvollständigen Summe")
    func analyticsSplitReadFailureDoesNotProduceSnapshot() async throws {
        let baseDependencies = try await populatedDependencies()
        let dependencies = baseDependencies.replacing(
            splits: FailingSplitRepository(base: baseDependencies.transactionSplitRepository)
        )
        let model = AnalyticsModel(dependencies: dependencies)

        await model.load()

        #expect(model.loadState.failureMessage != nil)
        #expect(model.snapshot == nil)
        #expect(model.previousSnapshot == nil)
        #expect(model.loadState.isLoading == false)
    }

    @Test("Analytics meldet Annotation-Read-Fehler statt Rohdaten als gültig auszugeben")
    func analyticsAnnotationReadFailureDoesNotProduceSnapshot() async throws {
        let baseDependencies = try await populatedDependencies()
        let dependencies = baseDependencies.replacing(
            annotations: FailingAnnotationRepository(base: baseDependencies.transactionAnnotationRepository)
        )
        let model = AnalyticsModel(dependencies: dependencies)

        await model.load()

        #expect(model.loadState.failureMessage != nil)
        #expect(model.snapshot == nil)
        #expect(model.loadState.isLoading == false)
    }

    @Test("Dashboard meldet Split-Read-Fehler statt einer falschen Nullsumme")
    func dashboardSplitReadFailureDoesNotProduceSnapshot() async throws {
        let baseDependencies = try await populatedDependencies()
        let dependencies = baseDependencies.replacing(
            splits: FailingSplitRepository(base: baseDependencies.transactionSplitRepository)
        )
        let model = DashboardModel(dependencies: dependencies)

        await model.load()

        #expect(model.loadState.failureMessage != nil)
        #expect(model.snapshot == nil)
        #expect(model.loadState.isLoading == false)
    }

    private func populatedDependencies() async throws -> AppDependencies {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let transaction = Transaction(
            accountID: account.id,
            source: .manual,
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -25, currency: .eur),
            bookedAt: Date(),
            rawDescription: "Fehlertest"
        )
        try await dependencies.transactionRepository.upsert([transaction])
        return dependencies
    }
}
