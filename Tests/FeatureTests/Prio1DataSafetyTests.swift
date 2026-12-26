import Foundation
import Testing
@testable import FinanceTracker

private enum SafetyTestError: Error { case expectedFailure }
private struct CategorySafetyDependencies: HasCategoryRepository, HasChangeTracker {
    let categoryRepository: any CategoryRepository
    let changeTracker = DataChangeTracker()
}
private actor FailingCategorySafetyRepository: CategoryRepository {
    private(set) var writes = 0
    func categories() throws -> [FinanceTracker.Category] { throw SafetyTestError.expectedFailure }
    func upsert(_ categories: [FinanceTracker.Category]) { writes += 1 }
    func usageCounts() -> [UUID: Int] { [:] }
    func delete(id: UUID, reassignTo newCategoryID: UUID?) {}
}

@MainActor
struct Prio1DataSafetyTests {
    @Test func editorProtectsParentsWithChildren() async throws {
        let deps = try AppDependencies.inMemory()
        let parent = Category(name: "Parent", systemIconName: "tag")
        let child = Category(name: "Child", systemIconName: "tag", parentID: parent.id)
        let other = Category(name: "Other", systemIconName: "tag")
        try await deps.categoryRepository.upsert([parent, child, other])
        let model = CategoryEditorModel(dependencies: deps, editing: parent)
        await model.load()
        #expect(model.hasChildren(parent.id))
        #expect(!model.hasChildren(child.id))
        model.parentID = other.id
        #expect(await model.save() == nil)
        #expect(try await deps.categoryRepository.category(id: parent.id)?.parentID == nil)
    }

    @Test func savingTwiceCreatesOneCategoryAndMarksTheChange() async throws {
        let deps = try AppDependencies.inMemory()
        let model = CategoryEditorModel(dependencies: deps, editing: nil)
        await model.load()
        model.name = "Hobby"
        async let first = model.save()
        async let second = model.save()
        let results = await [first, second]
        #expect(results.contains { $0 != nil })
        // Auch nach dem Erfolg, solange das Sheet noch offen ist.
        #expect(await model.save() != nil)
        #expect(try await deps.categoryRepository.categories().filter { $0.name == "Hobby" }.count == 1)
        #expect(deps.changeTracker.revision > 0)
    }

    @Test func editorCannotSaveAfterLoadFailure() async {
        let repository = FailingCategorySafetyRepository()
        let model = CategoryEditorModel(
            dependencies: CategorySafetyDependencies(categoryRepository: repository),
            editing: Category(name: "Original", systemIconName: "cart")
        )
        await model.load()
        #expect(model.loadState.failureMessage != nil)
        #expect(model.actionError == nil)
        model.name = "Would overwrite"
        #expect(!model.canSave)
        #expect(await model.save() == nil)
        #expect(await repository.writes == 0)
    }

    @Test func databaseFailureRestoresQuarantinedReceiptsAndMetadata() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let deps = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let service = AttachmentService(attachmentsBaseDirectory: base)
        let transactionID = UUID()
        let bytes = Data("receipt".utf8)
        let stored = try service.store(data: bytes, fileName: "receipt.pdf", mimeType: "application/pdf", transactionID: transactionID)
        let attachment = TransactionAttachment(id: stored.attachmentID, transactionID: transactionID, fileName: "receipt.pdf", mimeType: "application/pdf", localRelativePath: stored.relativePath)
        try await deps.transactionAttachmentRepository.add(attachment)
        await #expect(throws: SafetyTestError.self) {
            try await AttachmentCleanup.withAttachmentCleanup(of: [transactionID], dependencies: deps, baseDirectory: base) {
                #expect(!FileManager.default.fileExists(atPath: service.absoluteURL(forRelativePath: stored.relativePath).path))
                #expect(try await deps.transactionAttachmentRepository.allAttachments().count == 1)
                throw SafetyTestError.expectedFailure
            }
        }
        #expect(try service.data(forRelativePath: stored.relativePath) == bytes)
        #expect(try await deps.transactionAttachmentRepository.allAttachments().count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: base.path).allSatisfy { !$0.hasPrefix(".quarantine-") })
        try await AttachmentCleanup.withAttachmentCleanup(of: [transactionID], dependencies: deps, baseDirectory: base) {
            try await deps.transactionAttachmentRepository.delete(id: attachment.id)
        }
        #expect(!FileManager.default.fileExists(atPath: service.absoluteURL(forRelativePath: stored.relativePath).path))
        #expect(try await deps.transactionAttachmentRepository.allAttachments().isEmpty)
    }
}
