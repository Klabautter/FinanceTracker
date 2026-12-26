import SwiftUI

/// Präsentiert Bearbeiten-Formular und Lösch-Rückfrage für manuelle
/// Buchungen. Kontextmenü und Detailbereich setzen nur den Zustand am
/// Model; dieser Modifier hängt einmal am jeweiligen Screen-Root.
struct ManualTransactionPresenter: ViewModifier {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasPreferences & HasRuleRepository & HasTagRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionRepository

    let model: TransactionsModel
    /// Für die Formulare; das Model selbst hält nur, was es nutzt.
    let dependencies: Dependencies

    func body(content: Content) -> some View {
        @Bindable var model = model
        content
            .sheet(item: $model.transactionPendingEdit) { transaction in
                AddTransactionSheet(dependencies: dependencies, editing: transaction) {
                    Task { await model.refresh() }
                }
            }
            .sheet(item: $model.categoryCreationTarget) { target in
                CategoryEditorSheet(dependencies: dependencies, editing: nil, onSaved: {}, onCreated: { category in
                    Task { await model.categoryCreated(category, for: target) }
                })
            }
            .alert(
                "Transaktion löschen?",
                isPresented: Binding(
                    get: { model.transactionPendingDeletion != nil },
                    set: { if !$0 { model.transactionPendingDeletion = nil } }
                ),
                presenting: model.transactionPendingDeletion
            ) { transaction in
                Button("Löschen", role: .destructive) {
                    model.transactionPendingDeletion = nil
                    Task { await model.deleteManualTransactions([transaction]) }
                }
                Button("Abbrechen", role: .cancel) {
                    model.transactionPendingDeletion = nil
                }
            } message: { transaction in
                model.isTransferPairLeg(transaction)
                    ? Text("„\(transaction.effectiveMerchantName)“ und die zugehörige Gegenbuchung der Umbuchung werden entfernt.")
                    : Text("„\(transaction.effectiveMerchantName)“ wird entfernt. Angehängte Belege werden mitgelöscht.")
            }
            .alert(
                "Ausgewählte Transaktionen löschen?",
                isPresented: Binding(
                    get: { model.selectionPendingDeletion != nil },
                    set: { if !$0 { model.selectionPendingDeletion = nil } }
                ),
                presenting: model.selectionPendingDeletion
            ) { request in
                Button("Löschen", role: .destructive) {
                    model.selectionPendingDeletion = nil
                    Task { await model.deleteManualTransactions(request.targets) }
                }
                Button("Abbrechen", role: .cancel) {
                    model.selectionPendingDeletion = nil
                }
            } message: { request in
                Text(TransactionsModel.selectionDeletionMessage(request))
            }
    }
}

extension View {
    func manualTransactionPresenter(_ model: TransactionsModel, dependencies: AppDependencies) -> some View {
        modifier(ManualTransactionPresenter(model: model, dependencies: dependencies))
    }
}
