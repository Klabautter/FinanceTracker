import SwiftUI

/// Gründe der fehlgeschlagenen Zeilen eines gespeicherten Imports (§18),
/// geöffnet aus dem Import-Verlauf. Liest frisch aus dem Store, damit die
/// Gründe auch nach Neustart und auf dem anderen Gerät (Sync) erscheinen.
struct ImportBatchIssuesSheet: View {
    let batchID: UUID
    let subtitle: String
    let model: ImportModel

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            #if os(macOS)
            VStack(spacing: 0) {
                HStack {
                    SheetHeader(title: String(localized: "Fehlgeschlagene Zeilen"), subtitle: subtitle)
                    Button("Fertig") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, AppSpacing.xl)
                .padding(.top, AppSpacing.l)
                .padding(.bottom, AppSpacing.s)
                content
            }
            .frame(minWidth: 460, idealWidth: 520, minHeight: 360, idealHeight: 480)
            #else
            NavigationStack {
                content
                    .navigationTitle("Fehlgeschlagene Zeilen")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Fertig") { dismiss() }
                        }
                    }
            }
            #endif
        }
        .task(id: batchID) { await model.loadIssueDetail(batchID: batchID) }
        .accessibilityIdentifier("import-batch-issues-sheet")
    }

    private var batch: ImportBatch? {
        model.issueDetailBatch.flatMap { $0.id == batchID ? $0 : nil }
    }

    /// AGENTS #37: Spinner, Fehlerseite, Leerzustand oder Inhalt über `ScreenState`.
    @ViewBuilder
    private var content: some View {
        switch ScreenState(load: model.issueDetailLoadState, hasContent: batch != nil) {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("Zeilengründe werden geladen")
        case .failed(let message):
            ContentUnavailableView {
                Label("Nicht geladen", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Erneut versuchen") { Task { await model.loadIssueDetail(batchID: batchID) } }
                    .accessibilityLabel("Zeilengründe erneut laden")
            }
        case .empty:
            ContentUnavailableView(
                "Import nicht mehr vorhanden",
                systemImage: "tray",
                description: Text("Dieser Import wurde inzwischen rückgängig gemacht oder gelöscht.")
            )
        case .content:
            if let batch {
                issueList(batch)
            }
        }
    }

    @ViewBuilder
    private func issueList(_ batch: ImportBatch) -> some View {
        if batch.failedCount == 0 {
            ContentUnavailableView(
                "Keine fehlgeschlagenen Zeilen",
                systemImage: "checkmark.circle",
                description: Text("Bei diesem Import ist keine Zeile fehlgeschlagen.")
            )
        } else if batch.hasUnrecordedRowIssueDetails {
            ContentUnavailableView(
                "Gründe nicht gespeichert",
                systemImage: "doc.questionmark",
                description: Text("Bei diesem Import sind \(batch.failedCount) Zeilen fehlgeschlagen. Die Gründe wurden für diesen Import nicht gespeichert, weil er mit einer älteren App-Version erfolgte.")
            )
            .accessibilityIdentifier("import-batch-issues-unrecorded")
        } else {
            List {
                Section {
                    ForEach(Array(batch.rowIssues.enumerated()), id: \.offset) { _, issue in
                        Text("Zeile \(issue.rowIndex): \(issue.reason)")
                            .font(.callout)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                } footer: {
                    if batch.unrecordedRowIssueCount > 0 {
                        Text("… und \(batch.unrecordedRowIssueCount) weitere")
                            .accessibilityIdentifier("import-batch-issues-more")
                    }
                }
            }
            .accessibilityIdentifier("import-batch-issues-list")
        }
    }
}
