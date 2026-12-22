import SwiftUI

@MainActor
@Observable
final class MerchantDetailModel {
    /// Nur, was dieses Model nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasBaseCurrency & HasFxRateProvider & HasTransactionAnnotationRepository & HasTransactionRepository & HasTransactionSplitRepository

    let merchantName: String
    let scope: AnalyticsScope
    let currency: CurrencyCode

    private let dependencies: Dependencies
    private let effectiveTransactionResolver = EffectiveTransactionResolver()
    private let cashflowPolicy = CashflowPolicy.shared

    private(set) var total: Decimal?
    private(set) var transactions: [Transaction] = []
    private var displayAmounts: [UUID: DrilldownRowAmounts] = [:]

    func rowAmounts(for transaction: Transaction) -> DrilldownRowAmounts? {
        displayAmounts[transaction.id]
    }
    /// Währungen, die ohne Referenzkurs nicht in der Summe enthalten sind.
    private(set) var excludedCurrencies: Set<CurrencyCode> = []
    /// Währungen, die zum Referenzkurs in die Basiswährung umgerechnet sind.
    private(set) var convertedCurrencies: Set<CurrencyCode> = []
    private(set) var fxSnapshot: FXRateSnapshot?
    /// Rule 37: ein Ladezustand statt `isLoading` + `errorMessage`.
    private(set) var loadState: LoadState = .idle
    var isLoading: Bool { loadState.isLoading || loadState == .idle }

    init(merchantName: String, scope: AnalyticsScope, dependencies: Dependencies) {
        self.merchantName = merchantName
        self.scope = scope
        self.currency = dependencies.baseCurrency
        self.dependencies = dependencies
    }

    var transactionCount: Int { transactions.count }

    /// Käufe ohne Erstattungen und Gutschriften: Sie mindern die Summe,
    /// sind aber selbst kein Kauf.
    var purchaseCount: Int {
        transactions.filter { (displayAmounts[$0.id]?.baseAmount.amount ?? 0) < 0 }.count
    }

    /// Netto-Ausgaben je Kauf. Vorher wurde auch durch Erstattungen geteilt,
    /// eine Erstattung drückte den Durchschnitt also doppelt.
    var average: Decimal? {
        guard purchaseCount > 0, let total else { return nil }
        return total / Decimal(purchaseCount)
    }

    func load() async {
        loadState = .loading
        var failure: String?
        // Endet immer, auch bei Abbruch (Rule 37).
        defer { loadState = failure.map { .failed($0) } ?? .loaded }
        fxSnapshot = nil

        do {
            var query = scope.query(searchText: merchantName)
            query.categoryIDs = []
            let candidates = try await dependencies.transactionRepository.transactions(matching: query)
            let annotations = try await dependencies.transactionAnnotationRepository.annotations(
                transactionIDs: Set(candidates.map(\.id))
            )
            let effective = effectiveTransactionResolver.applying(
                annotations: annotations,
                to: candidates
            )
            let splits = try await dependencies.transactionSplitRepository.splitLines(
                parentTransactionIDs: Set(effective.map(\.id))
            )
            let scoped = TransactionCategoryScope.projectingAmounts(
                transactions: effective, splitLines: splits, categoryIDs: scope.query.categoryIDs
            )
            let targetName = normalizedMerchantName(merchantName)
            let baseCurrency = dependencies.baseCurrency
            let matchingSpending = scoped.filter { transaction in
                normalizedMerchantName(transaction.effectiveMerchantName) == targetName
                    && transaction.status.isEffective
                    && !cashflowPolicy.isExcluded(transaction)
                    && cashflowPolicy.netSpendingContribution(transaction) != nil
            }

            // Produkt-Entscheid 29.08.2026: Fremdwährungen fließen zum
            // Kurs des FX-Snapshots (live → 24h-Cache → Referenzkurse) in
            // die Summe ein; ohne Kurs → transparent ausgeschlossen (#17).
            // Die Zeilen zeigen den Basisbeitrag und bei Fremdwährung den Originalanteil.
            // Reine Basiswährung braucht kein FX-I/O.
            let converter: CurrencyConverter
            if matchingSpending.contains(where: { $0.amount.currency != baseCurrency }) {
                let snapshot = await dependencies.fxRateProvider.snapshot()
                fxSnapshot = snapshot
                converter = snapshot.converter
            } else {
                converter = CurrencyConverter()
            }
            var convertedTotal: Decimal = 0
            var converted: Set<CurrencyCode> = []
            var excluded: Set<CurrencyCode> = []
            var included: [Transaction] = []
            var amounts: [UUID: DrilldownRowAmounts] = [:]
            for transaction in matchingSpending {
                guard let baseAmount = converter.convert(transaction, to: baseCurrency) else {
                    excluded.insert(transaction.amount.currency)
                    continue
                }
                if transaction.amount.currency != baseCurrency {
                    converted.insert(transaction.amount.currency)
                }
                var convertedTransaction = transaction
                convertedTransaction.amount = baseAmount
                guard let contribution = cashflowPolicy.netSpendingContribution(convertedTransaction),
                      let originalContribution = cashflowPolicy.netSpendingContribution(transaction) else { continue }
                convertedTotal += contribution
                amounts[transaction.id] = DrilldownRowAmounts(
                    baseAmount: Money(amount: -contribution, currency: baseCurrency),
                    originalAmount: transaction.amount.currency == baseCurrency ? nil : Money(
                        amount: -originalContribution, currency: transaction.amount.currency
                    )
                )
                included.append(transaction)
            }

            transactions = included.sorted {
                if $0.displayDate != $1.displayDate { return $0.displayDate > $1.displayDate }
                return $0.id.uuidString < $1.id.uuidString
            }
            displayAmounts = amounts
            total = convertedTotal
            convertedCurrencies = converted
            excludedCurrencies = excluded
        } catch {
            total = nil
            transactions = []
            displayAmounts = [:]
            excludedCurrencies = []
            convertedCurrencies = []
            failure = String(localized: "Händler-Daten konnten nicht geladen werden.")
        }
    }

    private func normalizedMerchantName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: .current
        )
    }
}

/// Händler-Detail für exakt denselben Query-Scope und dieselbe effektive
/// Transaktionssemantik wie die Ausgangsanalyse.
struct MerchantDetailSheet: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasBaseCurrency & HasFxRateProvider & HasTransactionAnnotationRepository & HasTransactionRepository & HasTransactionSplitRepository

    @State private var model: MerchantDetailModel
    @Environment(\.dismiss) private var dismiss
    @Environment(PrivacyPresentationState.self) private var privacyState

    init(merchantName: String, scope: AnalyticsScope, dependencies: Dependencies) {
        _model = State(initialValue: MerchantDetailModel(
            merchantName: merchantName,
            scope: scope,
            dependencies: dependencies
        ))
    }

    var body: some View {
        AdaptiveSheet(title: model.merchantName) {
            Group {
                switch ScreenState(load: model.loadState, hasContent: model.total != nil) {
                case .loading:
                    LoadingStateView(label: String(localized: "Händler im gewählten Analysebereich laden …"))
                case .failed(let message):
                    ErrorStateView(message: message) {
                        Task { await model.load() }
                    }
                case .empty, .content:
                    content
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }
                        .accessibilityHint("Schließt das Händlerdetail")
                }
            }
        }
        .task { await model.load() }
        #if os(macOS)
        .frame(minWidth: 540, minHeight: 480)
        #endif
    }

    private var content: some View {
        Form {
            #if os(iOS)
            // iPhone: Kopf wie auf allen Detailseiten – der Analysebereich
            // als leise Zeile, die Summe groß, darunter die Kennzahlen.
            Section {
                PlainDetailHero(
                    label: model.scope.summary,
                    amount: model.total.map { amountText($0) } ?? "–"
                )
                .accessibilityLabel("Ausgaben im Analysebereich: \(model.scope.summary)")
                PlainFactStrip(facts: [
                    PlainFact(label: String(localized: "Transaktionen"), value: "\(model.transactionCount)"),
                    PlainFact(
                        label: String(localized: "Durchschnitt pro Kauf"),
                        value: model.average.map { amountText($0) } ?? "–"
                    )
                ])
            }
            .untitledSection()
            #else
            Section("Analysebereich") {
                Label(model.scope.summary, systemImage: "line.3.horizontal.decrease.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Analysebereich: \(model.scope.summary)")
            }
            #endif

            Section {
                #if os(macOS)
                if let total = model.total {
                    LabeledMetric(
                        label: String(localized: "Ausgaben im Analysebereich"),
                        value: amountText(total),
                        valueColor: .primary
                    )
                }
                LabeledMetric(
                    label: String(localized: "Transaktionen"),
                    value: "\(model.transactionCount)"
                )
                if let average = model.average {
                    LabeledMetric(
                        label: String(localized: "Durchschnitt pro Kauf"),
                        value: amountText(average)
                    )
                }
                #endif
                if !model.convertedCurrencies.isEmpty {
                    Label(
                        "Beträge in \(model.convertedCurrencies.map(\.rawValue).sorted().joined(separator: ", ")) wurden zum Referenzkurs in \(model.currency.rawValue) umgerechnet.",
                        systemImage: "arrow.left.arrow.right.circle"
                    )
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
                }
                if !model.excludedCurrencies.isEmpty {
                    Label(
                        "Beträge in \(model.excludedCurrencies.map(\.rawValue).sorted().joined(separator: ", ")) sind nicht in der Summe enthalten (kein Referenzkurs).",
                        systemImage: "info.circle"
                    )
                    .font(AppTypography.metadata)
                    .foregroundStyle(AppPalette.warning)
                }
                if model.fxSnapshot != nil {
                    FXRateStatusView(snapshot: model.fxSnapshot, isLoading: model.isLoading)
                }
            }
            .untitledSection()

            Section("Transaktionen") {
                if model.transactions.isEmpty {
                    Text("Keine Transaktionen im gewählten Analysebereich gefunden.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.transactions) { transaction in
                        if let amounts = model.rowAmounts(for: transaction) {
                            transactionRow(transaction, amounts: amounts)
                        }
                    }
                }
            }
        }
        .financeFormStyle()
    }

    private func transactionRow(_ transaction: Transaction, amounts: DrilldownRowAmounts) -> some View {
        HStack(spacing: AppSpacing.m) {
            #if os(iOS)
            // Der Händler steht im Titel der Seite; die Zeile nennt das
            // Datum und die Quelle, in den Schriften aller Listen.
            VStack(alignment: .leading, spacing: 2) {
                Text(AppDateFormatter.relativeShortDay(transaction.displayDate))
                    .font(AppTypography.rowTitle)
                    .lineLimit(1)
                Text(transaction.source.displayName)
                    .font(AppTypography.rowMeta)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: AppSpacing.m)
            VStack(alignment: .trailing, spacing: AppSpacing.xs) {
                Text(transactionAmountText(amounts.baseAmount))
                    .amountStyle()
                originalAmountCaption(amounts.originalAmount)
            }
            #else
            VStack(alignment: .leading, spacing: 3) {
                Text(transaction.effectiveMerchantName)
                    .lineLimit(1)
                Text("\(AppDateFormatter.day(transaction.displayDate)) · \(transaction.source.displayName)")
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: AppSpacing.m)
            VStack(alignment: .trailing, spacing: AppSpacing.xs) {
                Text(transactionAmountText(amounts.baseAmount))
                    .font(.callout.monospacedDigit())
                originalAmountCaption(amounts.originalAmount)
            }
            #endif
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([
            transaction.effectiveMerchantName,
            AppDateFormatter.day(transaction.displayDate),
            PrivacyAwareMoney.accessibilityLabel(amounts.baseAmount, privacy: privacyState, signed: true),
            amounts.originalAmount.map { PrivacyAwareMoney.accessibilityLabel($0, privacy: privacyState, signed: true) }
        ].compactMap { $0 }.joined(separator: ", "))
    }

    @ViewBuilder
    private func originalAmountCaption(_ amount: Money?) -> some View {
        if let amount {
            Text(transactionAmountText(amount))
                .font(AppTypography.metadata.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func amountText(_ amount: Decimal) -> String {
        guard !privacyState.hidesAmounts else { return String(localized: "Betrag verborgen") }
        return PrivacyAwareMoney.decimalString(
            amount,
            currency: model.currency,
            privacy: privacyState
        )
    }

    private func transactionAmountText(_ amount: Money) -> String {
        guard !privacyState.hidesAmounts else { return String(localized: "Betrag verborgen") }
        return PrivacyAwareMoney.signed(amount, privacy: privacyState)
    }
}
