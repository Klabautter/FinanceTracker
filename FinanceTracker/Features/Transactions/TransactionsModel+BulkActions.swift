import Foundation

extension TransactionsModel {
    // MARK: - Manuelle Buchungen

    /// Nur selbst erfasste Buchungen sind lösch-/änderbar, Bank- und
    /// Importdaten bleiben Provider-Fakten.
    func canDeleteManually(_ transaction: Transaction) -> Bool {
        transaction.source == .manual
    }

    /// Transfer-Paare bestehen aus zwei gekoppelten Buchungen und lassen
    /// sich nur gemeinsam löschen, nicht einzeln umschreiben.
    func canEditManually(_ transaction: Transaction) -> Bool {
        transaction.source == .manual && transaction.kind != .transfer
    }

    /// externalID der Gegenbuchung eines manuellen Transfer-Paars.
    static func transferCounterpartExternalID(for transaction: Transaction) -> String? {
        guard transaction.source == .manual, let externalID = transaction.externalID else { return nil }
        if externalID.hasSuffix("-transfer:from") {
            return String(externalID.dropLast("from".count)) + "to"
        }
        if externalID.hasSuffix("-transfer:to") {
            return String(externalID.dropLast("to".count)) + "from"
        }
        return nil
    }

    func isTransferPairLeg(_ transaction: Transaction) -> Bool {
        Self.transferCounterpartExternalID(for: transaction) != nil
    }

    /// Die manuell erfassten Buchungen einer Auswahl; Bank- und Importdaten
    /// bleiben, auch wenn sie mit ausgewählt sind.
    func manuallyDeletable(in ids: Set<Transaction.ID>) -> [Transaction] {
        visibleTransactions.filter { ids.contains($0.id) && canDeleteManually($0) }
    }

    /// Rückfrage vor dem Löschen einer Auswahl: nennt, was verschwindet und
    /// was bleibt.
    static func selectionDeletionMessage(_ request: SelectionDeletion) -> String {
        let count = request.targets.count
        var message = String(localized: "\(count) manuell erfasste Transaktionen werden entfernt. Angehängte Belege werden mitgelöscht.")
        if request.selectedCount > count {
            message += " " + String(localized: "Transaktionen der Bank in der Auswahl bleiben erhalten.")
        }
        return message
    }

    /// Stellt die Rückfrage für die manuellen Buchungen einer Auswahl.
    func requestDeletion(ofSelection ids: Set<Transaction.ID>) {
        let manual = manuallyDeletable(in: ids)
        guard let first = manual.first else { return }
        if ids.count == 1 {
            transactionPendingDeletion = first
        } else {
            selectionPendingDeletion = SelectionDeletion(targets: manual, selectedCount: ids.count)
        }
    }

    /// Löscht mehrere manuelle Buchungen in einem Schritt (bei Transfers
    /// jeweils beide Seiten). Ohne Belege ist der Schritt per ⌘Z rückholbar.
    func deleteManualTransactions(_ targets: [Transaction]) async {
        let deletable = targets.filter(canDeleteManually)
        guard !deletable.isEmpty else { return }
        do {
            var ids = Set(deletable.map(\.id))
            let counterpartIDs = Set(deletable.compactMap(Self.transferCounterpartExternalID(for:)))
            if !counterpartIDs.isEmpty {
                let manual = try await dependencies.transactionRepository
                    .transactions(matching: TransactionQuery(sources: [.manual]))
                for counterpart in manual where counterpart.externalID.map(counterpartIDs.contains) == true {
                    ids.insert(counterpart.id)
                }
            }

            let deleted = DeletedTransactions(try await dependencies.transactionRepository.bundle(ids: ids))

            let removedAttachments = try await AttachmentCleanup.withAttachmentCleanup(
                of: ids,
                dependencies: dependencies,
                baseDirectory: attachmentsBaseDirectory
            ) {
                try await self.dependencies.transactionRepository.deleteTransactions(ids: ids)
                self.noteDeleted(ids)
                self.markLocallyChanged()
            }

            // Beleg-Dateien sind endgültig weg, dann wäre ein Undo nur halb.
            guard removedAttachments == 0 else { return }
            undoService.register(
                name: ids.count == 1 ? String(localized: "Löschen") : String(localized: "Löschen (\(ids.count))"),
                owner: self,
                revert: { [weak self] in
                    guard let self else { return }
                    do {
                        let restored = try await self.dependencies.transactionRepository.restore(deleted.bundle)
                        guard !restored.isEmpty else {
                            self.actionError = String(localized: "Das Konto dieser Transaktion wurde inzwischen gelöscht. Sie lässt sich nicht zurückholen.")
                            throw UndoStepIsFinal()
                        }
                        self.noteRestored(restored)
                        self.dependencies.changeTracker.markChanged()
                        await self.refresh()
                    } catch let error as UndoStepIsFinal {
                        throw error
                    } catch {
                        self.actionError = String(localized: "Rückgängig konnte nicht angewendet werden.")
                        throw error
                    }
                },
                apply: { [weak self] in
                    guard let self else { return }
                    do {
                        // Seit dem Zurückholen evtl. bearbeitet: Das nächste
                        // Rückgängig stellt den Stand von jetzt wieder her.
                        deleted.bundle = try await self.dependencies.transactionRepository.bundle(ids: ids)
                        let removedAttachments = try await AttachmentCleanup.withAttachmentCleanup(
                            of: ids,
                            dependencies: self.dependencies,
                            baseDirectory: self.attachmentsBaseDirectory
                        ) {
                            try await self.dependencies.transactionRepository.deleteTransactions(ids: ids)
                            self.noteDeleted(ids)
                            self.markLocallyChanged()
                        }
                        // Inzwischen kam ein Beleg dazu, siehe oben.
                        if removedAttachments > 0 { throw UndoStepIsFinal() }
                    } catch let error as UndoStepIsFinal {
                        throw error
                    } catch {
                        self.actionError = String(localized: "Die Transaktion konnte nicht gelöscht werden.")
                        throw error
                    }
                }
            )
        } catch {
            actionError = String(localized: "Die Transaktion konnte nicht gelöscht werden.")
        }
    }

    func bulkChangeCategory(_ categoryID: UUID?, for targetIDs: Set<Transaction.ID>) async {
        await edit(
            targetIDs,
            undoName: String(localized: "Kategorie"),
            failureMessage: String(localized: "Bulk-Kategorie konnte nicht gespeichert werden."),
            category: { _ in categoryID }
        )
    }

    func bulkToggleReviewed(_ reviewed: Bool, for targetIDs: Set<Transaction.ID>) async {
        await edit(
            targetIDs,
            undoName: String(localized: "Prüfstatus"),
            failureMessage: String(localized: "Status konnte nicht gespeichert werden."),
            annotation: { $0.reviewed = reviewed }
        )
    }

    func bulkExclude(_ excluded: Bool, for targetIDs: Set<Transaction.ID>) async {
        await edit(
            targetIDs,
            undoName: String(localized: "Analyse-Ausschluss"),
            failureMessage: String(localized: "Ausschluss konnte nicht gespeichert werden."),
            annotation: { $0.excludedFromAnalytics = excluded }
        )
    }

    /// Bulk-Tags (Roadmap #17): Tag zu mehreren Transaktionen hinzufügen
    /// bzw. entfernen. Aktionen laufen über die Annotation-Repo-SoT.
    func bulkAddTag(_ tagID: UUID, for targetIDs: Set<Transaction.ID>) async {
        await edit(
            targetIDs,
            undoName: String(localized: "Tags"),
            failureMessage: String(localized: "Tag konnte nicht zugewiesen werden."),
            annotation: { $0.addTag(tagID) }
        )
    }

    func bulkRemoveTag(_ tagID: UUID, for targetIDs: Set<Transaction.ID>) async {
        await edit(
            targetIDs,
            undoName: String(localized: "Tags"),
            failureMessage: String(localized: "Tag konnte nicht entfernt werden."),
            annotation: { $0.removeTag(tagID) }
        )
    }

    /// Gelöschte Buchungen mit allem, was an ihnen hing, für Rückgängig.
    @MainActor
    private final class DeletedTransactions {
        var bundle: TransactionBundle
        init(_ bundle: TransactionBundle) { self.bundle = bundle }
    }
}
