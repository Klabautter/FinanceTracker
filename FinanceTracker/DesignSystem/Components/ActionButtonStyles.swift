import SwiftUI

// Ein Button-System für die ganze App. Auf dem Mac sind das die nativen
// Stile; auf dem iPhone (ruhige Sprache) gibt es genau zwei Formen:
// die eine gefüllte Hauptaktion einer Seite in neutraler Farbe und den
// Textlink in der Akzentfarbe. Graue Pillen und blaue Flächen entfallen.

extension View {
    /// Die Hauptaktion einer Seite oder eines Sheets (höchstens eine).
    func primaryActionStyle() -> some View {
        #if os(iOS)
        buttonStyle(CalmPrimaryButtonStyle())
        #else
        buttonStyle(.borderedProminent)
        #endif
    }

    /// Jede weitere Aktion: auf dem iPhone ein Textlink.
    func secondaryActionStyle() -> some View {
        #if os(iOS)
        buttonStyle(CalmLinkButtonStyle())
        #else
        buttonStyle(.bordered)
        #endif
    }

    /// Aktion, die in jeder Zeile einer Liste steht (z. B. Prüfliste): auf
    /// dem iPhone ein Textlink, damit nicht jede Zeile eine Fläche trägt.
    func rowActionStyle() -> some View {
        #if os(iOS)
        buttonStyle(CalmLinkButtonStyle())
        #else
        buttonStyle(.borderedProminent)
        #endif
    }
}

#if os(iOS)
/// Gefüllte Kapsel in der Textfarbe der Seite (dunkel auf hell, hell auf
/// dunkel), eine Höhe für alle Seiten.
struct CalmPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(Color(uiColor: .systemBackground))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 20)
            .padding(.vertical, 11)
            .frame(minHeight: 44)
            .background(
                Capsule().fill(configuration.role == .destructive ? AppPalette.critical : Color.primary)
            )
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.3)
    }
}

/// Textlink in der Akzentfarbe; Löschen in der Warnfarbe.
struct CalmLinkButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .foregroundStyle(configuration.role == .destructive ? AppPalette.critical : AppPalette.brand)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.5 : 1) : 0.35)
    }
}
#endif
