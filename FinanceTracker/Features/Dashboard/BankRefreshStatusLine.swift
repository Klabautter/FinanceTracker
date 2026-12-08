import SwiftUI

/// Stand des Bankabrufs für die iPhone-Übersicht: läuft gerade oder ist
/// eben fertig geworden (nur ein eigener, problemloser Abruf).
enum BankRefreshStatus: Equatable {
    case syncing
    case finished(newCount: Int)
}

/// Leise Zeile unter der großen Zahl statt eines Hinweiskastens: drehendes
/// Symbol während des Abrufs, danach kurz ein Häkchen mit dem Ergebnis.
struct BankRefreshStatusLine: View {
    let status: BankRefreshStatus

    var body: some View {
        HStack(spacing: 6) {
            switch status {
            case .syncing:
                Image(systemName: "arrow.triangle.2.circlepath")
                    .symbolEffect(.rotate, options: .repeat(.continuous))
                    .accessibilityHidden(true)
                Text("Banken werden abgerufen …")
            case .finished(let newCount):
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(AppPalette.positive)
                    .accessibilityHidden(true)
                Text(Self.finishedText(newCount: newCount))
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("home-bank-refresh-status")
        // Die Zeile ist nur kurz zu sehen; VoiceOver liest das Ergebnis vor,
        // ohne dass der Fokus dorthin wandern muss.
        .onChange(of: status, initial: true) { _, newStatus in
            guard case .finished(let newCount) = newStatus else { return }
            AccessibilityNotification.Announcement(
                String(localized: Self.finishedText(newCount: newCount))
            ).post()
        }
    }

    /// Ergebnis des Abrufs, gleich für Anzeige und Ansage.
    private static func finishedText(newCount: Int) -> LocalizedStringResource {
        switch newCount {
        case 0: "Aktuell, keine neuen Transaktionen"
        case 1: "Aktuell, 1 neue Transaktion"
        default: "Aktuell, \(newCount) neue Transaktionen"
        }
    }
}
