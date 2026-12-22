import SwiftUI

/// Transaktionsdetail (P1 UX): zeigt die importierten Fakten über die
/// kanonische `TransactionFactsContent`-Komponente (geteilt mit dem Sheet)
/// und erlaubt direkte Korrekturen (Kategorie, Tags, Geprüft,
/// Analyse-Ausschluss), die Aktionen rufen nur Model-Methoden auf.
struct TransactionDetailView: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasCategoryRepository & HasChangeTracker & HasPreferences & HasRuleRepository & HasSharedExpenseShareRepository & HasTagRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionRepository

    let model: TransactionsModel
    let transactionID: Transaction.ID
    /// Für Unteransichten (Teilen, Belege); das Model hält nur, was es nutzt.
    let dependencies: Dependencies
    /// Zeigt `model.actionError` im Detail. Aus, wo der Screen den Fehler
    /// bereits selbst zeigt (macOS-Transaktionsliste über dem Detailbereich).
    var showsActionError = true
    /// Die Buchung wurde gelöscht: Der Container schließt Sheet bzw. Detail.
    var onDeleted: (() -> Void)?

    var body: some View {
        Group {
            if let txn = model.transaction(withID: transactionID) {
                content(txn)
            } else if model.wasDeleted(transactionID) {
                EmptyStateView(
                    title: String(localized: "Transaktion wurde gelöscht"),
                    message: String(localized: "Diese Transaktion gibt es nicht mehr."),
                    systemImage: "trash"
                )
            } else {
                EmptyStateView(
                    title: String(localized: "Transaktion nicht gefunden"),
                    message: "",
                    systemImage: "questionmark.folder"
                )
            }
        }
        .onChange(of: model.wasDeleted(transactionID)) { _, deleted in
            if deleted { onDeleted?() }
        }
    }

    /// Dieselbe Kartenfolge auf beiden Plattformen. Eine `Form` würde auf
    /// iOS alle Karten in eine einzige Zeile legen (Karte in Karte) und
    /// dehnt Knöpfe in `ViewThatFits`-Zeilen auf volle Höhe.
    private func content(_ txn: Transaction) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppSpacing.m) {
                // Speicher-/Löschfehler sichtbar machen (Dashboard-Sheet,
                // iOS-Detail): dort zeigt sonst niemand `actionError`.
                if showsActionError, let error = model.actionError {
                    InlineNotice(
                        message: error,
                        tone: .warning,
                        systemImage: "exclamationmark.triangle",
                        onDismiss: { model.dismissActionError() }
                    )
                    .accessibilityIdentifier("transaction-detail-action-error")
                }
                TransactionFactsContent(
                    txn: txn,
                    category: model.category(for: txn),
                    assignableCategories: model.assignableCategories,
                    accountName: model.accountLabelsByID[txn.accountID] ?? model.account(for: txn)?.name,
                    accountColor: model.accountColors[txn.accountID],
                    allTags: model.allTags,
                    onAssignCategory: { categoryID, rememberMerchant in
                        Task { await model.assignCategory(txn, to: categoryID, rememberMerchant: rememberMerchant) }
                    },
                    onCreateCategory: { model.categoryCreationTarget = .transaction(txn) },
                    onToggleTag: { tagID in
                        Task { await model.toggleTag(tagID, on: txn) }
                    },
                    onToggleReviewed: { reviewed in
                        Task { await model.toggleReviewed(txn, reviewed: reviewed) }
                    },
                    onToggleExcluded: { excluded in
                        Task { await model.toggleExcluded(txn, excluded: excluded) }
                    },
                    onUpdateNote: { note in
                        Task { await model.updateNote(txn, note: note) }
                    },
                    categoryFooter: merchantCategoryOffer(for: txn),
                    showsStatusToggles: showsStatusToggles
                )
                GroupExpenseSectionView(transaction: txn, dependencies: dependencies)
                    .id(txn.id)
                    .financeCard(padding: AppSpacing.l)
                TransactionAttachmentSection(
                    transaction: txn,
                    dependencies: dependencies,
                    baseDirectory: model.attachmentsBaseDirectory
                )
                .id(txn.id)
                .financeCard(padding: AppSpacing.l)
                #if os(macOS)
                manualActions(txn)
                #endif
            }
            #if os(macOS)
            .padding(.horizontal, AppSpacing.xl)
            #else
            .padding(.horizontal, AppLayout.pageHorizontalPadding)
            #endif
            .padding(.vertical, AppSpacing.l)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(AppPalette.canvas)
        .accessibilityIdentifier("transaction-detail-content")
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Transaktionsdetails")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                actionsMenu(txn)
            }
        }
        #endif
    }

    #if os(iOS)
    private let showsStatusToggles = false

    /// Seltene Aktionen im Menü der Leiste statt als Schalterkarte im Inhalt.
    private func actionsMenu(_ txn: Transaction) -> some View {
        Menu {
            Toggle(isOn: Binding(
                get: { txn.reviewed },
                set: { reviewed in Task { await model.toggleReviewed(txn, reviewed: reviewed) } }
            )) {
                Label("Geprüft", systemImage: "checkmark.seal")
            }
            .accessibilityIdentifier("transaction-toggle-reviewed")
            Toggle(isOn: Binding(
                get: { txn.excludedFromAnalytics },
                set: { excluded in Task { await model.toggleExcluded(txn, excluded: excluded) } }
            )) {
                Label("Aus Analyse ausschließen", systemImage: "eye.slash")
            }
            .accessibilityIdentifier("transaction-toggle-excluded")
            if model.canDeleteManually(txn) {
                Divider()
                if model.canEditManually(txn) {
                    Button {
                        model.transactionPendingEdit = txn
                    } label: {
                        Label("Bearbeiten …", systemImage: "pencil")
                    }
                    .accessibilityIdentifier("transaction-edit-manual")
                }
                Button(role: .destructive) {
                    model.transactionPendingDeletion = txn
                } label: {
                    Label("Löschen …", systemImage: "trash")
                }
                .accessibilityIdentifier("transaction-delete-manual")
            }
        } label: {
            Label("Aktionen", systemImage: "ellipsis")
        }
        .accessibilityLabel("Weitere Aktionen zur Transaktion")
        .accessibilityIdentifier("transaction-detail-actions")
    }
    #else
    private let showsStatusToggles = true
    #endif

    /// Nach einer Kategorie-Änderung an dieser Buchung: für alle Buchungen
    /// des Händlers übernehmen? Steht direkt unter der Kategorie-Zeile.
    private func merchantCategoryOffer(for txn: Transaction) -> AnyView? {
        guard let offer = model.merchantCategoryOffer, offer.transactionID == txn.id else { return nil }
        return AnyView(
            MerchantCategoryOfferView(
                offer: offer,
                isStacked: true,
                onApply: { Task { await model.applyMerchantCategoryOffer() } },
                onDismiss: { model.dismissMerchantCategoryOffer() }
            )
        )
    }

    /// Bearbeiten/Löschen gibt es nur für selbst erfasste Buchungen.
    @ViewBuilder
    private func manualActions(_ txn: Transaction) -> some View {
        if model.canDeleteManually(txn) {
            HStack(spacing: AppSpacing.m) {
                if model.canEditManually(txn) {
                    Button("Bearbeiten …") { model.transactionPendingEdit = txn }
                        .accessibilityLabel("Manuelle Transaktion bearbeiten")
                        .accessibilityIdentifier("transaction-edit-manual")
                }
                Button("Löschen …", role: .destructive) { model.transactionPendingDeletion = txn }
                    .accessibilityLabel("Manuelle Transaktion löschen")
                    .accessibilityIdentifier("transaction-delete-manual")
                Spacer(minLength: 0)
            }
        }
    }

}
