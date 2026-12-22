import SwiftUI

/// Split-Sektion im Transaction Detail (Roadmap #67/#70).
struct TransactionSplitSection: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasCategoryRepository & HasChangeTracker & HasTransactionSplitRepository

    let transaction: Transaction
    let dependencies: Dependencies

    @State private var splits: [TransactionSplitLine] = []
    @State private var showsSplitEditor = false
    /// Laden der Positionen (AGENTS #37). Ein Fehler erscheint als Hinweis
    /// mit „Erneut laden“, nie als „keine Positionen“ (AGENTS #17).
    @State private var loadState: LoadState = .idle
    @Environment(PrivacyPresentationState.self) private var privacyState

    var body: some View {
        Section("Split") {
            switch ScreenState(load: loadState, hasContent: !splits.isEmpty) {
            case .loading:
                // Laden dauert nur einen Augenblick.
                EmptyView()
            case .failed(let message):
                InlineNotice(message: message, tone: .critical)
                retryButton
            case .empty:
                Button {
                    showsSplitEditor = true
                } label: {
                    Label("In Positionen splitten", systemImage: "square.split.2x1")
                }
                .accessibilityLabel("Diese Transaktion in Positionen splitten")
            case .content:
                ForEach(splits) { line in
                    HStack {
                        Text(line.note ?? String(localized: "Position"))
                            .lineLimit(1)
                        Spacer()
                        Text(PrivacyAwareMoney.decimalString(line.amount, currency: transaction.amount.currency, privacy: privacyState))
                            .font(.callout.monospacedDigit())
                    }
                }

                Button("Split bearbeiten") {
                    showsSplitEditor = true
                }
                .font(AppTypography.metadata)

                // Nachladen nach dem Speichern schlug fehl: Die angezeigten
                // Positionen sind womöglich veraltet.
                if let message = loadState.failureMessage {
                    InlineNotice(message: message, tone: .critical)
                    retryButton
                }
            }
        }
        .task(id: transaction.id) {
            splits = []
            loadState = .idle
            showsSplitEditor = false
            await load(transactionID: transaction.id)
        }
        .sheet(isPresented: $showsSplitEditor) {
            TransactionSplitSheet(
                parent: transaction,
                dependencies: dependencies,
                onSaved: {
                    let transactionID = transaction.id
                    Task { await load(transactionID: transactionID) }
                }
            )
            .id(transaction.id)
        }
    }

    private var retryButton: some View {
        Button("Erneut laden") {
            let transactionID = transaction.id
            Task { await load(transactionID: transactionID) }
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Splits erneut laden")
    }

    private func load(transactionID: Transaction.ID) async {
        loadState = .loading
        // Abgebrochen bleibt es `idle`, nie hängend auf `loading` (AGENTS #37).
        var outcome: LoadState = .idle
        defer {
            // Inzwischen eine andere Transaktion: deren Laden gehört der Zustand.
            if transaction.id == transactionID { loadState = outcome }
        }
        do {
            let loaded = try await dependencies.transactionSplitRepository.splitLines(
                parentTransactionID: transactionID
            )
            guard !Task.isCancelled, transaction.id == transactionID else { return }
            splits = loaded
            outcome = .loaded
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, transaction.id == transactionID else { return }
            // Vorhandene Positionen bleiben stehen; der Fehler erscheint als
            // Hinweis darunter, ohne sie leer zu machen.
            outcome = .failed(String(localized: "Splits konnten nicht geladen werden."))
        }
    }
}
