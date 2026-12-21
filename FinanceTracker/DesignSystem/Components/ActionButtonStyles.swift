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

/// Aktionen nebeneinander, solange sie in die Breite passen; sonst
/// untereinander. Verhindert, dass die Primär-Kapsel auf dem iPhone neben
/// weiteren Buttons umbricht und zu einer hohen Fläche aufquillt.
struct ActionRow<Content: View>: View {
    var spacing: CGFloat = AppSpacing.m
    /// Ausrichtung, wenn die Aktionen untereinander stehen.
    var alignment: HorizontalAlignment = .leading
    @ViewBuilder var content: Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: spacing) { content }
            VStack(alignment: alignment, spacing: AppSpacing.s) { content }
        }
    }
}

#if os(iOS)
/// Gefüllte Kapsel in der Textfarbe der Seite (dunkel auf hell, hell auf
/// dunkel), eine Höhe für alle Seiten.
struct CalmPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func makeBody(configuration: Configuration) -> some View {
        let largeText = dynamicTypeSize.isAccessibilitySize
        let shape = largeText ? AnyShape(RoundedRectangle(cornerRadius: 18)) : AnyShape(Capsule())
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(Color(uiColor: .systemBackground))
            // Bei großer Schrift dürfen auch lange Bestätigungen umbrechen.
            // Kleinere Radien halten die Ecken von den Textzeilen fern.
            .lineLimit(largeText ? nil : 1)
            .fixedSize(horizontal: false, vertical: largeText)
            .multilineTextAlignment(.center)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 20)
            .padding(.vertical, 11)
            .frame(minHeight: 44)
            .background(shape.fill(configuration.role == .destructive ? AppPalette.critical : Color.primary))
            .contentShape(shape)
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
