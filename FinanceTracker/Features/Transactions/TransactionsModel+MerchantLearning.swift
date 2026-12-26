import Foundation

extension TransactionsModel {
    // MARK: - Kategorie für alle Buchungen eines Händlers

    /// Rückfrage nach einer einzelnen Kategorie-Änderung: dieselbe Kategorie
    /// für die übrigen Buchungen des Händlers und für künftige übernehmen?
    struct MerchantCategoryOffer: Equatable {
        let transactionID: Transaction.ID
        let merchantName: String
        let categoryID: Category.ID
        let categoryName: String
        /// Weitere Buchungen dieses Händlers mit anderer oder ohne Kategorie.
        let otherCount: Int

        var message: String {
            switch otherCount {
            case 0: String(localized: "„\(merchantName)“ künftig immer als \(categoryName) zuordnen?")
            case 1: String(localized: "Auch die andere „\(merchantName)“-Transaktion auf \(categoryName) ändern und künftig so zuordnen?")
            default: String(localized: "Auch die \(otherCount) anderen „\(merchantName)“-Transaktionen auf \(categoryName) ändern und künftig so zuordnen?")
            }
        }
    }

    func dismissMerchantCategoryOffer() {
        merchantCategoryOffer = nil
    }

    /// Alle übrigen Buchungen desselben Händlers (im ganzen Bestand, nicht
    /// nur in der geladenen Seite), deren Kategorie abweicht.
    func merchantSiblings(
        of transaction: Transaction,
        matching rule: CategoryRule,
        categoryID: Category.ID
    ) async throws -> [Transaction] {
        let compiled = CategoryRuleEngine().compile([rule])
        return try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
            .filter { $0.id != transaction.id && $0.categoryID != categoryID && compiled.firstMatch(for: $0) != nil }
    }

    /// Der Händler hat weitere Buchungen, aber weder Regeln noch Branchenwort
    /// würden eine neue Buchung von ihm so einordnen.
    func isRepeatMerchantWithoutAutomaticCategory(
        _ transaction: Transaction,
        matching rule: CategoryRule,
        categoryID: Category.ID
    ) async throws -> Bool {
        var probe = transaction
        probe.categoryID = nil
        CategoryRuleEngine().apply(try await dependencies.ruleRepository.rules(), to: &probe)
        guard probe.categoryID != categoryID else { return false }
        let compiled = CategoryRuleEngine().compile([rule])
        return try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
            .contains { $0.id != transaction.id && compiled.firstMatch(for: $0) != nil }
    }

    func prepareMerchantCategoryOffer(for transaction: Transaction) async {
        merchantCategoryOffer = nil
        guard let categoryID = transaction.categoryID,
              let category = categoriesByID[categoryID],
              CategoryHierarchy().isAssignable(categoryID, in: categories),
              // Überweisungen an Personen sind jedes Mal etwas anderes. Nur
              // wer sicher keine Person ist, bekommt eine Händler-Regel –
              // ohne Sprachdaten unbestimmte Namen fragen nicht.
              PersonNameDetector.classify(transaction.effectiveMerchantName) == .notPerson else { return }
        do {
            guard let (rule, existing) = try await TransactionEditChange.merchantRule(
                for: transaction, categoryID: categoryID, using: dependencies
            ) else { return }
            let siblings = try await merchantSiblings(of: transaction, matching: rule, categoryID: categoryID)
            // Ohne weitere Buchungen lohnt die Frage nur, wenn eine
            // bestehende Händler-Regel sonst weiter falsch zuordnen würde.
            let contradictsRule = existing.map { $0.categoryID != categoryID && $0.enabled } ?? false
            // Händler mit weiteren Buchungen, den noch nichts von selbst so
            // zuordnet: einmal fragen. Sonst kommt jede neue Buchung wieder
            // ohne Kategorie, obwohl die früheren längst zugeordnet sind.
            var repeatsUnlearned = false
            if siblings.isEmpty, !contradictsRule, existing == nil {
                repeatsUnlearned = try await isRepeatMerchantWithoutAutomaticCategory(
                    transaction,
                    matching: rule,
                    categoryID: categoryID
                )
            }
            guard !siblings.isEmpty || contradictsRule || repeatsUnlearned else { return }
            merchantCategoryOffer = MerchantCategoryOffer(
                transactionID: transaction.id,
                merchantName: transaction.effectiveMerchantName,
                categoryID: categoryID,
                categoryName: category.name,
                otherCount: siblings.count
            )
        } catch {
            // Die Einzeländerung ist gespeichert; die Rückfrage ist Zusatz.
        }
    }

    /// Übernimmt die Kategorie für alle Buchungen des Händlers und merkt sie
    /// für künftige. Ein Schritt im Verlauf: ⌘Z nimmt alles zurück.
    func applyMerchantCategoryOffer() async {
        guard let offer = merchantCategoryOffer,
              let transaction = transaction(withID: offer.transactionID) else {
            merchantCategoryOffer = nil
            return
        }
        merchantCategoryOffer = nil
        let categoryID = offer.categoryID
        await recordEdit(
            undoName: String(localized: "Kategorie für Händler"),
            failureMessage: String(localized: "Die Kategorie konnte nicht für alle Transaktionen des Händlers übernommen werden.")
        ) { change in
            guard let (rule, existing) = try await TransactionEditChange.merchantRule(
                for: transaction, categoryID: categoryID, using: dependencies
            ) else { return }
            let siblings = try await merchantSiblings(of: transaction, matching: rule, categoryID: categoryID)
            try await change.write(rule, replacing: existing, using: dependencies)
            try await change.write(Set(siblings.map(\.id)), category: { _ in categoryID }, using: dependencies)
        }
    }
}
