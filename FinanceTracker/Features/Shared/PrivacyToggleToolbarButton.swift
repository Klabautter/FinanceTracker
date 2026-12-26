import SwiftUI

/// Teilt den `PrivacyPresentationState` mit dem Eintrag in den Einstellungen.
struct PrivacyToggleToolbarButton: View {
    @Environment(PrivacyPresentationState.self) private var privacyState

    var body: some View {
        Button {
            privacyState.hidesAmounts.toggle()
        } label: {
            Label(
                privacyState.hidesAmounts ? String(localized: "Beträge anzeigen") : String(localized: "Beträge verbergen"),
                systemImage: privacyState.hidesAmounts ? "eye.slash" : "eye"
            )
        }
        .accessibilityLabel("Beträge in der gesamten App verbergen oder anzeigen")
        .help(privacyState.hidesAmounts ? Text("Beträge anzeigen") : Text("Beträge verbergen"))
    }
}
