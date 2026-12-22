import SwiftUI

enum DataSourceChoice {
    case bank
    case fileImport
    case manualAccount
}

/// Die drei Wege zu eigenen Daten. Der erste Start und „Daten hinzufügen“
/// zeigen dieselbe Liste, damit dieselbe Sache überall gleich heißt.
struct DataSourceChoices: View {
    /// Nur wenn schon ein Konto, aber noch keine Transaktion da ist.
    var onAddTransaction: (() -> Void)?
    let choose: (DataSourceChoice) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row("Bankkonto verbinden", "Transaktionen automatisch abrufen", systemImage: "building.columns") {
                choose(.bank)
            }
            .accessibilityIdentifier("data-source-bank")
            Divider()
            row("Datei importieren", "CSV, Excel oder PDF", systemImage: "doc.badge.arrow.up") {
                choose(.fileImport)
            }
            .accessibilityIdentifier("data-source-file")
            Divider()
            row("Konto selbst anlegen", "Bargeld oder ohne Bankanbindung", systemImage: "wallet.pass") {
                choose(.manualAccount)
            }
            .accessibilityIdentifier("data-source-manual")
            if let onAddTransaction {
                Divider()
                row("Transaktion erfassen", "In ein vorhandenes Konto eintragen", systemImage: "plus", action: onAddTransaction)
                    .accessibilityIdentifier("data-source-transaction")
            }
        }
        .appSurface(.groupedContent)
    }

    private func row(
        _ title: LocalizedStringKey,
        _ subtitle: LocalizedStringKey,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: AppSpacing.m) {
                Image(systemName: systemImage)
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .frame(width: 30)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .fontWeight(.medium)
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(AppTypography.sectionSubtitle.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 14)
            #if os(macOS)
            .padding(.horizontal, AppLayout.cardPadding)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}
