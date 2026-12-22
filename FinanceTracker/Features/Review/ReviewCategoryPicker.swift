import SwiftUI

/// Wiederverwendbare Kategorieauswahl für offene Einträge der Prüfliste
/// (iPhone und Mac). Die Elternview präsentiert sie als `.sheet`; alle
/// Aktionen laufen über Callbacks, ohne selbst zu speichern oder zu schließen.
struct ReviewCategoryPicker: View {
    let model: ReviewQueueModel
    let entry: ReviewQueueEntry
    let onChoose: (Category, ReviewQueueModel.CategoryAssignmentScope) -> Void
    let onCreate: (String?, UUID?, ReviewQueueModel.CategoryAssignmentScope) -> Void
    let onClose: () -> Void

    @State private var searchText = ""
    @State private var rememberMerchant = false
    #if os(macOS)
    @State private var hoveredCategoryID: Category.ID?
    #endif

    private struct CategoryRowItem: Identifiable {
        let category: Category
        let parentPath: String?
        let disambiguatedParentPath: String?
        let isSuggested: Bool

        var id: Category.ID { category.id }
    }

    private var merchantName: String {
        entry.transaction.effectiveMerchantName
    }

    private var canRememberMerchant: Bool {
        model.canRememberMerchant(for: entry)
    }

    private var similarCount: Int {
        model.similarUncategorizedCount(for: entry)
    }

    private var assignmentScope: ReviewQueueModel.CategoryAssignmentScope {
        canRememberMerchant && rememberMerchant ? .merchant : .transactionOnly
    }

    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var rowHeight: CGFloat {
        #if os(iOS)
        44
        #else
        36
        #endif
    }

    private var visibleRows: [CategoryRowItem] {
        let categoriesByID = Dictionary(
            model.categories.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var seenIDs = Set<Category.ID>()
        let uniqueAssignable = model.assignableCategories.filter { seenIDs.insert($0.id).inserted }

        let nameCounts = Dictionary(grouping: uniqueAssignable) {
            normalizedName($0.name)
        }.mapValues(\.count)

        let suggestedID: Category.ID? = {
            guard let (suggested, _) = model.suggestionCategory(for: entry),
                  seenIDs.contains(suggested.id) else {
                return nil
            }
            return suggested.id
        }()

        let ordered = uniqueAssignable.map { category -> CategoryRowItem in
            let path = ancestorPath(for: category, in: categoriesByID)
            let needsDisambiguation = nameCounts[normalizedName(category.name), default: 0] > 1
            return CategoryRowItem(
                category: category,
                parentPath: path,
                disambiguatedParentPath: needsDisambiguation ? path : nil,
                isSuggested: category.id == suggestedID
            )
        }
        .sorted { lhs, rhs in
            if lhs.isSuggested != rhs.isSuggested {
                return lhs.isSuggested
            }
            let nameOrder = lhs.category.name.localizedCaseInsensitiveCompare(rhs.category.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            let pathOrder = (lhs.parentPath ?? "").localizedCaseInsensitiveCompare(rhs.parentPath ?? "")
            if pathOrder != .orderedSame {
                return pathOrder == .orderedAscending
            }
            return lhs.category.id.uuidString < rhs.category.id.uuidString
        }

        let query = trimmedSearchText
        guard !query.isEmpty else { return ordered }
        return ordered.filter { row in
            row.category.name.localizedCaseInsensitiveContains(query)
                || (row.parentPath?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private var createPrefill: (name: String?, parentID: UUID?) {
        let query = trimmedSearchText
        let proposal = model.newCategoryProposal(for: entry)
        if !query.isEmpty {
            if let proposal, proposal.name.localizedCaseInsensitiveCompare(query) == .orderedSame {
                return (proposal.name, proposal.parentID)
            }
            return (query, nil)
        }
        if let proposal {
            return (proposal.name, proposal.parentID)
        }
        return (nil, nil)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, AppSpacing.l)
                .padding(.top, AppSpacing.l)
                .padding(.bottom, AppSpacing.m)

            searchField
                .padding(.horizontal, AppSpacing.l)
                .padding(.bottom, AppSpacing.s)

            if canRememberMerchant {
                rememberToggle
                    .padding(.horizontal, AppSpacing.l)
                    .padding(.bottom, AppSpacing.s)
            }

            hairline

            categoryList

            hairline

            createFooter
        }
        .background(AppPalette.canvas)
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 440, minHeight: 400, idealHeight: 510)
        #endif
    }

    // MARK: - Sections

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: AppSpacing.s) {
                Text("Kategorie wählen")
                    .font(AppTypography.sheetTitle)
                    .accessibilityAddTraits(.isHeader)

                Spacer(minLength: AppSpacing.s)

                Button("Schließen", action: onClose)
                    .buttonStyle(.plain)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppPalette.brand)
                    .contentShape(Rectangle())
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Schließen")
            }

            HStack(alignment: .firstTextBaseline, spacing: AppSpacing.s) {
                Text(merchantName)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: AppSpacing.s)

                MoneyText(money: entry.transaction.amount, signed: true)
                    .font(.subheadline.weight(.medium))
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var searchField: some View {
        HStack(spacing: AppSpacing.s) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField("Kategorie suchen", text: $searchText)
                .textFieldStyle(.plain)
                .font(.body)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                #endif
                .accessibilityIdentifier("review-category-search")
                .accessibilityLabel("Kategorie suchen")

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Suche leeren")
            }
        }
        .padding(.horizontal, AppSpacing.m)
        .padding(.vertical, AppSpacing.s)
        .background(
            RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                .fill(AppPalette.sunken)
        )
    }

    private var rememberToggle: some View {
        Toggle(isOn: $rememberMerchant) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Für \(merchantName) merken")
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if similarCount > 1 {
                    Text("Gilt für \(similarCount) offene Transaktionen")
                        .font(AppTypography.metadata)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        #if os(macOS)
        .controlSize(.small)
        #endif
        .accessibilityIdentifier("review-remember")
        .accessibilityHint(rememberAccessibilityHint)
    }

    private var categoryList: some View {
        let rows = visibleRows
        return ScrollView {
            if rows.isEmpty {
                Text("Keine passende Kategorie")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, AppSpacing.l)
                    .padding(.vertical, AppSpacing.l)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 {
                            hairline
                                .padding(.leading, AppSpacing.l + 10 + AppSpacing.m)
                        }
                        categoryRow(row)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func categoryRow(_ row: CategoryRowItem) -> some View {
        Button {
            onChoose(row.category, assignmentScope)
        } label: {
            HStack(spacing: AppSpacing.m) {
                CategoryDot(category: row.category)

                VStack(alignment: .leading, spacing: 1) {
                    Text(row.category.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let parentPath = row.disambiguatedParentPath {
                        Text(parentPath)
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: AppSpacing.s)

                if row.isSuggested {
                    Text("Vorschlag")
                        .font(AppTypography.sectionSubtitle)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, AppSpacing.l)
            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
            .background(rowBackground(for: row.category.id))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("review-choice-\(row.category.id.uuidString)")
        .accessibilityLabel(rowAccessibilityLabel(for: row))
        .accessibilityHint(rowAccessibilityHint)
        #if os(macOS)
        .onHover { isHovering in
            if isHovering {
                hoveredCategoryID = row.category.id
            } else if hoveredCategoryID == row.category.id {
                hoveredCategoryID = nil
            }
        }
        #endif
    }

    private var createFooter: some View {
        Button {
            let prefill = createPrefill
            onCreate(prefill.name, prefill.parentID, assignmentScope)
        } label: {
            HStack(spacing: AppSpacing.xs) {
                Image(systemName: "plus")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityHidden(true)

                if trimmedSearchText.isEmpty, let proposal = model.newCategoryProposal(for: entry) {
                    Text("Neue Kategorie: \(proposal.name)").lineLimit(1)
                } else {
                    Text("Neue Kategorie …")
                }
            }
            .foregroundStyle(AppPalette.brand)
            .padding(.horizontal, AppSpacing.l)
            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("review-create-category")
        .accessibilityHint("Öffnet den Editor für eine neue Kategorie.")
    }

    private var hairline: some View {
        Rectangle()
            .fill(AppPalette.hairline)
            .frame(height: 1)
    }

    // MARK: - Helpers

    private func rowBackground(for id: Category.ID) -> Color {
        #if os(macOS)
        hoveredCategoryID == id ? AppPalette.raised : Color.clear
        #else
        Color.clear
        #endif
    }

    private func normalizedName(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    private func ancestorPath(
        for category: Category,
        in categoriesByID: [Category.ID: Category]
    ) -> String? {
        var ancestors: [String] = []
        var visited: Set<Category.ID> = [category.id]
        var currentParentID = category.parentID

        while let parentID = currentParentID,
              visited.insert(parentID).inserted,
              let parent = categoriesByID[parentID] {
            ancestors.append(parent.name)
            currentParentID = parent.parentID
        }

        guard !ancestors.isEmpty else { return nil }
        return ancestors.reversed().joined(separator: " › ")
    }

    private func rowAccessibilityLabel(for row: CategoryRowItem) -> String {
        var parts = [row.category.name]
        if let parentPath = row.disambiguatedParentPath {
            parts.append(parentPath)
        }
        if row.isSuggested {
            parts.append(String(localized: "Vorschlag"))
        }
        return parts.joined(separator: ", ")
    }

    private var rowAccessibilityHint: String {
        switch assignmentScope {
        case .merchant:
            String(localized: "Ordnet die Kategorie zu und merkt sie für diesen Händler.")
        case .transactionOnly:
            String(localized: "Ordnet die Kategorie dieser Transaktion zu.")
        }
    }

    private var rememberAccessibilityHint: String {
        if similarCount > 1 {
            String(localized: "Gilt auch für alle \(similarCount) offenen Transaktionen dieses Händlers und künftige Transaktionen.")
        } else {
            String(localized: "Merkt die Kategorie für künftige Transaktionen dieses Händlers.")
        }
    }
}
