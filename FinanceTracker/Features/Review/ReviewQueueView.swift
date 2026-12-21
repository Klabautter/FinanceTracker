import SwiftUI

struct ReviewQueueView: View {
    typealias Dependencies = ReviewQueueModel.Dependencies
    typealias Row = ReviewQueueLayout.Row

    private enum Sheet: Identifiable {
        case category(ReviewQueueEntry)
        case details(ReviewQueueEntry)
        case editor(ReviewQueueModel.CategoryCreationRequest)

        var id: String {
            switch self {
            case .category(let entry): "category-\(entry.id)"
            case .details(let entry): "details-\(entry.id)"
            case .editor(let request): "editor-\(request.id)"
            }
        }
    }

    @State private var model: ReviewQueueModel
    @State private var sheet: Sheet?
    @State private var confirmBulk = false
    @State private var pendingDeletion: ReviewQueueEntry?
    @State private var lastAction: UUID?
    @State private var selection: UUID?
    @AccessibilityFocusState private var focusedEntry: UUID?
    @Environment(\.dismiss) private var dismiss
    private let showsDismissButton: Bool
    private let dependencies: Dependencies

    init(dependencies: Dependencies, showsDismissButton: Bool = true) {
        self.dependencies = dependencies
        _model = State(initialValue: ReviewQueueModel(dependencies: dependencies))
        self.showsDismissButton = showsDismissButton
    }

    var body: some View {
        let layout = ReviewQueueLayout(model: model)
        root(layout)
            .accessibilityIdentifier("screen-ready-review")
            .task(id: model.dataRevision) { await model.reloadIfNeeded() }
            .sheet(item: $sheet, content: sheetContent)
    }

    @ViewBuilder
    private func root(_ layout: ReviewQueueLayout) -> some View {
        #if os(iOS)
        NavigationStack {
            content(layout)
                .navigationTitle("Prüfliste")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if model.canUndoReview {
                        ToolbarItem(placement: .cancellationAction) { undoButton }
                    }
                    if !layout.rows.isEmpty {
                        ToolbarItem(placement: .principal) {
                            VStack(spacing: 0) {
                                Text("Prüfliste").font(.headline)
                                countLabel(layout).font(.caption)
                            }
                        }
                    }
                    if showsDismissButton {
                        ToolbarItem(placement: .confirmationAction) { doneButton }
                    }
                }
        }
        #else
        VStack(spacing: AppSpacing.m) {
            HStack(spacing: AppSpacing.m) {
                Text("Prüfliste").font(AppTypography.sheetTitle)
                if !layout.rows.isEmpty { countLabel(layout) }
                Spacer()
                if model.canUndoReview { undoButton }
                bulkButton(layout)
            }
            content(layout)
            if showsDismissButton {
                HStack { Spacer(); doneButton.keyboardShortcut(.defaultAction) }
            }
        }
        .padding(AppSpacing.l)
        .background(AppPalette.canvas)
        .modifier(SharedUndoFocusedAction(undoService: dependencies.undoService))
        #endif
    }

    private func countLabel(_ layout: ReviewQueueLayout) -> some View {
        Text("\(layout.rows.count) offen")
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("review-count")
    }

    private var doneButton: some View {
        Button("Fertig") { dismiss() }
            .accessibilityIdentifier("review-done")
    }

    private var undoButton: some View {
        Button("Rückgängig") { Task { await model.undoReview() } }
            .accessibilityIdentifier("review-undo")
    }

    private func content(_ layout: ReviewQueueLayout) -> some View {
        VStack(spacing: AppSpacing.s) {
            if let message = model.actionError {
                InlineNotice(message: message, tone: .warning, onDismiss: model.dismissActionError)
            }
            switch ScreenState(load: model.loadState, hasContent: !layout.rows.isEmpty) {
            case .failed(let error):
                ErrorStateView(message: error) { Task { await model.load() } }
            case .loading:
                LoadingStateView()
            case .empty:
                VStack(spacing: AppSpacing.m) {
                    Image(systemName: "checkmark.circle")
                        .font(.largeTitle)
                        .foregroundStyle(AppPalette.positive)
                        .accessibilityHidden(true)
                    Text("Alles geprüft")
                        .font(.title3.bold())
                        .accessibilityIdentifier("review-complete")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .content:
                if let failure = model.loadState.failureMessage {
                    HStack {
                        InlineNotice(message: failure, tone: .warning)
                        Button("Erneut versuchen") { Task { await model.load() } }
                    }
                }
                ScrollViewReader { proxy in
                    Group {
                        #if os(iOS)
                        reviewList(layout)
                        #else
                        reviewTable(layout)
                        #endif
                    }
                    .onChange(of: layout.rows.map(\.id)) { old, new in
                        focusNext(old, new, proxy: proxy)
                    }
                }
                .accessibilityIdentifier("review-queue-list")
                .disabled(model.isAcceptingAllSuggestions)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // Nur eine abgeschlossene Aktion bewegt den Fokus. Externe Aktualisierungen
    // und nachgeladene Vorschläge sollen die Leseposition nicht verschieben.
    private func focusNext(_ previous: [UUID], _ current: [UUID], proxy: ScrollViewProxy) {
        guard let lastAction, let index = previous.firstIndex(of: lastAction) else { return }
        self.lastAction = nil
        let surviving = Set(current)
        let next = previous[index...].first(where: surviving.contains) ?? current.last
        selection = next
        focusedEntry = next
        if let next { proxy.scrollTo(next) }
    }

    private func perform(_ entry: ReviewQueueEntry, _ action: @MainActor @escaping () async -> Void) {
        lastAction = entry.id
        Task { await action() }
    }

    @ViewBuilder
    private func sheetContent(_ target: Sheet) -> some View {
        switch target {
        case .category(let entry):
            ReviewCategoryPicker(model: model, entry: entry) { category, scope in
                sheet = nil
                perform(entry) {
                    await model.assignCategory(entry.item(for: .uncategorized), categoryID: category.id, scope: scope)
                }
            } onCreate: { name, parent, scope in
                model.requestCategoryCreation(for: entry, suggestedName: name, suggestedParentID: parent, scope: scope)
                if let request = model.categoryCreationRequest {
                    sheet = .editor(request)
                    model.categoryCreationRequest = nil
                }
            } onClose: { sheet = nil }
            #if os(iOS)
            .presentationDetents([.height(492), .large])
            .presentationDragIndicator(.visible)
            #else
            .frame(width: 440, height: 510)
            #endif
        case .editor(let request):
            CategoryEditorSheet(
                dependencies: dependencies,
                editing: nil,
                onSaved: {},
                onCreated: { category in
                    perform(request.entry) { await model.categoryCreated(category, for: request) }
                },
                suggestedName: request.suggestedName,
                suggestedParentID: request.suggestedParentID
            )
        case .details(let entry):
            details(entry)
                #if os(iOS)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                #else
                .frame(width: 440, height: 320)
                #endif
        }
    }

    private func details(_ entry: ReviewQueueEntry) -> some View {
        let transaction = entry.transaction
        return AdaptiveSheet(title: String(localized: "Buchung")) {
            ScrollView {
                VStack(alignment: .leading, spacing: AppSpacing.m) {
                    PlainAdaptiveRow {
                        Text(transaction.effectiveMerchantName).font(.headline)
                    } trailing: {
                        ReviewAmount(entry: entry).font(.headline)
                    }
                    Text("\(AppDateFormatter.day(transaction.displayDate)) · \(model.accountName(for: transaction))")
                        .foregroundStyle(.secondary)
                    if let raw = transaction.rawDescription, !raw.isEmpty,
                       raw.localizedCaseInsensitiveCompare(transaction.effectiveMerchantName) != .orderedSame {
                        Text(raw).font(.callout).textSelection(.enabled)
                    }
                    if let category = model.category(for: transaction) {
                        HStack { CategoryDot(category: category); Text(category.name) }
                    }
                    Text(entry.reasons.map(\.reviewLabel).joined(separator: " · ")).foregroundStyle(.secondary)
                    if let linkedID = entry.linkedTransactionID, let other = model.entries.first(where: { $0.id == linkedID }) {
                        LabeledContent(model.accountName(for: other.transaction)) { ReviewAmount(entry: other) }
                    }
                    Divider()
                    if entry.reasons.contains(.uncategorized) {
                        Button("Kategorie wählen") { sheet = .category(entry) }
                    }
                    if entry.primaryAction == .confirmTransfer {
                        Button("Transfer bestätigen") { sheet = nil; accept(entry) }
                    }
                    Button(entry.primaryAction == .complete ? "Prüfung abschließen" : "Ohne weitere Änderung abschließen") {
                        sheet = nil
                        perform(entry) { await model.markReviewed(entry.item()) }
                    }
                    if entry.reasons.contains(.unconfirmedPending), transaction.isWalletShortcutPending {
                        Button("Vormerkung löschen", role: .destructive) { pendingDeletion = entry }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .alert("Vormerkung löschen?", isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            ), presenting: pendingDeletion) { entry in
                Button("Abbrechen", role: .cancel) {}
                Button("Vormerkung löschen", role: .destructive) {
                    sheet = nil
                    perform(entry) { await model.deleteUnconfirmedPending(entry) }
                }
            } message: { entry in
                Text("Die Vormerkung für \(entry.transaction.effectiveMerchantName) wird dauerhaft gelöscht.")
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { sheet = nil }
                }
            }
        }
    }

    @ViewBuilder
    private func bulkButton(_ layout: ReviewQueueLayout) -> some View {
        let count = layout.bulkCount
        if count > 1 {
            Button {
                confirmBulk = true
            } label: {
                #if os(iOS)
                if count == 2 && layout.hasOnlyHistorySuggestions {
                    Text("Beide übernehmen")
                } else {
                    Text("\(count) übernehmen")
                }
                #else
                Text("\(count) Vorschläge übernehmen …")
                #endif
            }
            .disabled(!model.processingTransactionIDs.isEmpty || model.isAcceptingAllSuggestions)
            .accessibilityIdentifier("review-bulk")
            .confirmationDialog("Vorschläge aus dem Verlauf", isPresented: $confirmBulk, titleVisibility: .visible) {
                Button("Nur diese \(count) Buchungen") { acceptBulk(.transactionOnly) }
                if model.bulkAcceptableEntries.allSatisfy({ model.canRememberMerchant(for: $0) }) {
                    Button("Auch für die Händler merken") { acceptBulk(.merchant) }
                }
                Button("Abbrechen", role: .cancel) {}
            }
        }
    }

    private func acceptBulk(_ scope: ReviewQueueModel.CategoryAssignmentScope) {
        lastAction = model.bulkAcceptableEntries.first?.id
        Task { await model.acceptAllSuggestions(scope: scope) }
    }

    private func accept(_ entry: ReviewQueueEntry) {
        perform(entry) {
            switch entry.primaryAction {
            case .categorize: await model.acceptSuggestion(entry)
            case .confirmTransfer:
                await model.markAsTransfer(entry.item(for: .possibleTransfer), linkedTransactionID: entry.linkedTransactionID)
            case .complete: await model.markReviewed(entry.item())
            }
        }
    }

    private func actionTitle(_ row: Row) -> LocalizedStringKey {
        switch row.entry.primaryAction {
        case .categorize: row.suggestion == nil ? "Kategorie wählen" : "Übernehmen"
        case .confirmTransfer: "Transfer bestätigen"
        case .complete: "Abschließen"
        }
    }

    private func actionButton(_ row: Row) -> some View {
        Button {
            if row.section == .categorize { sheet = .category(row.entry) }
            else { accept(row.entry) }
        } label: {
            #if os(iOS)
            Label(actionTitle(row), systemImage: "checkmark")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppPalette.brand)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            #else
            Text(actionTitle(row))
            #endif
        }
        .accessibilityLabel(Text("\(Text(actionTitle(row))), \(row.merchant)"))
        .accessibilityIdentifier("review-action-\(row.id.uuidString)")
    }

    private func metadata(_ row: Row) -> some View {
        Text("\(AppDateFormatter.relativeShortDay(row.date)) · \(model.accountName(for: row.entry.transaction))")
            #if os(iOS)
            .font(.footnote)
            #else
            .font(.caption)
            #endif
            .foregroundStyle(.secondary)
    }

    private func categoryButton(_ row: Row, _ category: Category) -> some View {
        Button {
            sheet = .category(row.entry)
        } label: {
            HStack(spacing: 5) {
                CategoryDot(category: category)
                Text(category.name)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppPalette.brand)
            }
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(category.name), \(row.merchant)")
        .accessibilityHint(model.canRememberMerchant(for: row.entry) ? "Andere Kategorie wählen oder für diesen Händler merken." : "Kategorie wählen")
        .accessibilityIdentifier("review-category-\(row.id.uuidString)")
    }

    #if os(iOS)
    private func reviewList(_ layout: ReviewQueueLayout) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(ReviewQueueLayout.Section.allCases) { group in
                    if let rows = layout.sections[group] {
                        HStack(spacing: AppSpacing.s) {
                            Text(group.title(count: rows.count))
                                .font(.headline)
                                .accessibilityAddTraits(.isHeader)
                            Spacer(minLength: 0)
                            if group == .suggestions {
                                bulkButton(layout).font(.subheadline)
                            }
                        }
                        .frame(minHeight: 40)
                        .padding(.top, rows.first?.id == layout.rows.first?.id ? 0 : AppSpacing.s)
                        ForEach(rows) { row in
                            VStack(spacing: 0) {
                                if row.id != rows.first?.id { Divider().padding(.leading, 32) }
                                mobileRow(row)
                            }
                            .id(row.id)
                        }
                    }
                }
            }
            .padding(.horizontal, AppLayout.pageHorizontalPadding)
            .padding(.bottom)
        }
    }

    private func mobileRow(_ row: Row) -> some View {
        let entry = row.entry
        return HStack(alignment: .top, spacing: AppSpacing.s) {
            InitialMark(name: row.merchant, color: model.category(for: entry.transaction)?.colorToken.pastel)
                .frame(width: 24, alignment: .leading)
                .padding(.top, 5)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                if row.section == .foreignCurrency && row.otherReasons.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: AppSpacing.s) {
                            openRow(row, showAmount: false)
                            VStack(alignment: .trailing, spacing: -6) {
                                ReviewAmount(entry: entry).font(.callout.weight(.semibold))
                                actionButton(row).buttonStyle(.plain)
                            }
                            .padding(.top, 4)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                        standardRow(row)
                    }
                } else {
                    standardRow(row)
                }
            }
        }
        .padding(.vertical, row.section == .categorize ? 5 : 1)
        .disabled(model.isProcessing(entry))
        .opacity(model.isProcessing(entry) ? 0.6 : 1)
    }

    private func openRow(_ row: Row, showAmount: Bool) -> some View {
        Button {
            sheet = row.section == .categorize ? .category(row.entry) : .details(row.entry)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: AppSpacing.s) {
                    Text(row.merchant).font(.callout.weight(.medium)).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    if showAmount {
                        ReviewAmount(entry: row.entry)
                            .font(.callout.weight(.semibold))
                            .layoutPriority(1)
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: AppSpacing.xs) {
                    metadata(row).multilineTextAlignment(.leading)
                    if row.section == .categorize {
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                    }
                }
                if !row.otherReasons.isEmpty {
                    Text(row.otherReasons.map(\.reviewLabel).joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityFocused($focusedEntry, equals: row.id)
        .accessibilityIdentifier("review-entry-\(row.id.uuidString)")
        .accessibilityHint(row.section == .categorize ? "Kategorie wählen" : "Details und weitere Aktionen")
        .contextMenu { Button("Details") { sheet = .details(row.entry) } }
    }

    @ViewBuilder
    private func standardRow(_ row: Row) -> some View {
        openRow(row, showAmount: true)
        if let category = row.suggestion {
            PlainAdaptiveRow {
                categoryButton(row, category).font(.subheadline)
            } trailing: {
                actionButton(row).buttonStyle(.plain)
            }
        } else if row.section != .categorize {
            HStack {
                Spacer()
                actionButton(row).buttonStyle(.plain)
            }
        }
    }
    #else
    private func reviewTable(_ layout: ReviewQueueLayout) -> some View {
        Table(layout.rows, selection: $selection) {
            TableColumn("Buchung") { row in
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.merchant).fontWeight(.medium).lineLimit(1)
                    metadata(row).lineLimit(1)
                }
                .padding(.vertical, 5)
                .help(row.merchant)
                .accessibilityFocused($focusedEntry, equals: row.id)
            }
            .width(min: 140, ideal: 174)
            TableColumn("Betrag") { row in
                ReviewAmount(entry: row.entry)
                    .fontWeight(.medium)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 94, ideal: 100)
            TableColumn("Vorschlag / Hinweis") { row in
                VStack(alignment: .leading, spacing: 2) {
                    if let category = row.suggestion {
                        categoryButton(row, category)
                    } else {
                        Text(row.reason.reviewLabel)
                    }
                    if !row.otherReasons.isEmpty {
                        Text(row.otherReasons.map(\.reviewLabel).joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .width(min: 126, ideal: 146)
            TableColumn("") { row in
                HStack(spacing: AppSpacing.s) {
                    Spacer(minLength: 0)
                    actionButton(row).buttonStyle(.bordered)
                    Button { sheet = .details(row.entry) } label: {
                        Image(systemName: "ellipsis").frame(width: 20, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Weitere Aktionen für \(row.merchant)")
                    .help("Details und weitere Aktionen")
                }
                .padding(.trailing, 4)
                .disabled(model.isProcessing(row.entry))
            }
            .width(min: 164, ideal: 176)
        }
        .alternatingRowBackgrounds(.disabled)
        .contextMenu(forSelectionType: UUID.self) { ids in
            if let row = layout.rows.first(where: { ids.contains($0.id) }) {
                Button("Details") { sheet = .details(row.entry) }
                if row.entry.reasons.contains(.uncategorized) {
                    Button("Kategorie wählen") { sheet = .category(row.entry) }
                }
            }
        } primaryAction: { ids in
            if let row = layout.rows.first(where: { ids.contains($0.id) }) {
                sheet = .details(row.entry)
            }
        }
    }
    #endif
}

/// Der ISO-Code macht bei Fremdwährungen auch mehrere Dollar-Währungen eindeutig.
struct ReviewAmount: View {
    let entry: ReviewQueueEntry
    @Environment(PrivacyPresentationState.self) private var privacy

    var body: some View {
        let amount = entry.transaction.amount
        if entry.reasons.contains(.foreignCurrency), !privacy.hidesAmounts {
            let style = Decimal.FormatStyle.Currency(code: amount.currency.rawValue)
                .presentation(.isoCode).sign(strategy: .always())
            Text(amount.amount.formatted(style).replacingOccurrences(of: "-", with: MoneyFormatter.minusSign))
                .monospacedDigit()
                .foregroundStyle(amount.isPositive ? AppPalette.positive : Color.primary)
        } else {
            MoneyText(money: amount, signed: true)
        }
    }
}
