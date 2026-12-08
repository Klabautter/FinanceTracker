import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

// MARK: - Palette

/// Klare, ruhige Oberfläche mit eindeutiger Finanzsemantik: Grün heißt
/// Einnahme/Plus, Rot heißt Ausgabe/Minus/Überschreitung, Orange heißt
/// Achtung. Interaktion folgt der Akzentfarbe aus den macOS-Einstellungen.
/// Jede Farbe ist adaptiv (hell/dunkel) und wird ausschließlich hier definiert.
enum AppPalette {
    #if os(iOS)
    // iOS (Redesign): eine ruhige Sprache für alle Seiten. Inhalte stehen
    // frei auf der Systemfläche (Weiß bzw. Schwarz, in Sheets automatisch
    // die angehobene Ebene); Karten gibt es nicht mehr. Gliederung
    // entsteht durch fette Abschnittstitel, Abstand und Haarlinien.
    /// Fläche hinter allen Inhalten, Leseseiten wie Detailseiten.
    static let canvas = Color(uiColor: .systemBackground)
    /// Angehobene Kleinflächen (Diagramm-Hinweise, Popover-artige Blasen).
    static let card = Color(uiColor: .secondarySystemBackground)
    /// Vertiefte Flächen (Eingaben, Hinweise, Chips): durchscheinend, damit
    /// sie auf Karte und Arbeitsfläche gleichermaßen sichtbar bleiben.
    static let sunken = Color(uiColor: .tertiarySystemFill)
    /// Freie Fläche ohne Karten (Startseite): reines Weiß bzw. Schwarz.
    static let plainCanvas = Color(uiColor: .systemBackground)
    #else
    /// Arbeitsfläche hinter allen Inhalten.
    static let canvas = Color(AppPaletteValues.canvas)
    /// Inhaltskarten.
    static let card = Color(AppPaletteValues.card)
    /// Vertiefte Flächen (Eingaben, Hinweise, Chips).
    static let sunken = Color(AppPaletteValues.sunken)
    /// Freie Fläche ohne Karten.
    static let plainCanvas = canvas
    #endif
    /// Hover/hervorgehobene Zeile.
    static let raised = Color(AppPaletteValues.raised)
    /// Trennlinien und Kartenränder; bei „Kontrast erhöhen" deutlich kräftiger.
    static let hairline = Color(
        light: 0x000000, lightAlpha: 0.07, dark: 0xFFFFFF, darkAlpha: 0.08,
        highContrastLightAlpha: 0.35, highContrastDarkAlpha: 0.45
    )

    #if os(iOS)
    // iPhone (ruhige Sprache): eine gedämpfte Akzentfarbe aus der Familie
    // der Pastelltöne statt System-Blau, und weichere Signalfarben. Der
    // globale Akzent (Links, Schalter, Systemknöpfe) kommt aus dem
    // Farb-Asset `CalmAccent` mit denselben Werten.
    static let brand = Color(AppPaletteValues.calmAccent)

    static let positive = Color(AppPaletteValues.calmPositive)
    static let critical = Color(AppPaletteValues.calmCritical)
    static let warning = Color(AppPaletteValues.calmWarning)
    static let information = Color(AppPaletteValues.calmAccent)
    #else
    /// Interaktion folgt der System-Akzentfarbe.
    static let brand = Color.accentColor

    static let positive = Color(AppPaletteValues.positive)
    static let critical = Color(AppPaletteValues.critical)
    static let warning = Color(AppPaletteValues.warning)
    static let information = Color(AppPaletteValues.information)
    #endif

    /// Diagramme: Einnahmen grün, Ausgaben rot: Gewinn/Verlust auf einen Blick.
    static let chartIncome = positive
    static let chartExpense = critical
    static let chartForecast = Color(AppPaletteValues.chartForecast)
}

/// Die Hex-Werte der Palette, getrennt von den SwiftUI-Farben, damit ein
/// Test den Kontrast nachrechnen kann (`PaletteContrastTests`). Farben, die
/// als Text stehen (Beträge, Hinweise), halten auf jeder Fläche WCAG AA
/// (4,5 : 1), Diagrammlinien 3 : 1 auf Karte und Arbeitsfläche.
enum AppPaletteValues {
    struct Pair: Sendable, Equatable {
        let light: UInt32
        let dark: UInt32
    }

    static let canvas = Pair(light: 0xF4F4F6, dark: 0x161618)
    static let card = Pair(light: 0xFFFFFF, dark: 0x212124)
    static let sunken = Pair(light: 0xEEEEF1, dark: 0x2A2A2D)
    static let raised = Pair(light: 0xF7F7F9, dark: 0x28282B)

    static let positive = Pair(light: 0x137A3A, dark: 0x34D17A)
    static let critical = Pair(light: 0xC92A2D, dark: 0xFF6161)
    static let warning = Pair(light: 0xA65400, dark: 0xFFAD33)
    static let information = Pair(light: 0x2A63DB, dark: 0x6AA5FF)
    static let chartForecast = Pair(light: 0x85858F, dark: 0x76767E)

    // iPhone: gedämpfter Akzent und etwas weichere Signalfarben (Grün,
    // Rot, Ocker), die trotzdem sofort als solche erkennbar sind. Als Text halten sie AA auf den iPhone-Flächen
    // (`PaletteContrastTests`).
    static let calmAccent = Pair(light: 0x2F68C4, dark: 0x7FB0FF)
    static let calmPositive = Pair(light: 0x1F7A4A, dark: 0x4FCF8B)
    static let calmCritical = Pair(light: 0xC43D3F, dark: 0xFF8A82)
    static let calmWarning = Pair(light: 0x935A0C, dark: 0xF2B04D)

    /// iPhone-Flächen: Seite, angehobene Kleinfläche, Sheet.
    static let calmSurfaces: [(name: String, value: Pair)] = [
        ("page", Pair(light: 0xFFFFFF, dark: 0x000000)),
        ("raised", Pair(light: 0xF2F2F7, dark: 0x1C1C1E)),
        ("sheet", Pair(light: 0xFFFFFF, dark: 0x2C2C2E))
    ]
    static let calmTextColors: [(name: String, value: Pair)] = [
        ("accent", calmAccent), ("positive", calmPositive), ("critical", calmCritical), ("warning", calmWarning)
    ]

    /// Flächen, auf denen Text in einer Signalfarbe stehen kann.
    static let surfaces: [(name: String, value: Pair)] = [
        ("canvas", canvas), ("card", card), ("sunken", sunken), ("raised", raised)
    ]
    /// Farben, die als Text verwendet werden.
    static let textColors: [(name: String, value: Pair)] = [
        ("positive", positive), ("critical", critical), ("warning", warning), ("information", information)
    ]

    /// Deckkraft einer adaptiven Farbe für Erscheinungsbild und „Kontrast
    /// erhöhen“; macOS und iOS wählen sie identisch. Ohne eigenen
    /// Hochkontrast-Wert gilt die normale Deckkraft.
    static func alpha(
        isDark: Bool, isHighContrast: Bool,
        light: Double, dark: Double,
        highContrastLight: Double?, highContrastDark: Double?
    ) -> Double {
        if isDark {
            return isHighContrast ? highContrastDark ?? dark : dark
        }
        return isHighContrast ? highContrastLight ?? light : light
    }

    /// Kontrastverhältnis zweier sRGB-Farben nach WCAG 2.1 (1 … 21).
    static func contrast(_ first: UInt32, _ second: UInt32) -> Double {
        func luminance(_ hex: UInt32) -> Double {
            func channel(_ value: UInt32) -> Double {
                let scaled = Double(value) / 255
                return scaled <= 0.04045 ? scaled / 12.92 : pow((scaled + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel((hex >> 16) & 0xFF) + 0.7152 * channel((hex >> 8) & 0xFF) + 0.0722 * channel(hex & 0xFF)
        }
        let lighter = max(luminance(first), luminance(second))
        let darker = min(luminance(first), luminance(second))
        return (lighter + 0.05) / (darker + 0.05)
    }
}

extension Color {
    init(_ pair: AppPaletteValues.Pair) {
        self.init(light: pair.light, dark: pair.dark)
    }

    /// Adaptive Farbe aus zwei Hex-Werten.
    /// `highContrast…Alpha`: Deckkraft bei „Kontrast erhöhen" (Bedienungs-
    /// hilfen); ohne Angabe wie im normalen Modus.
    init(
        light: UInt32, lightAlpha: Double = 1, dark: UInt32, darkAlpha: Double = 1,
        highContrastLightAlpha: Double? = nil, highContrastDarkAlpha: Double? = nil
    ) {
        #if os(macOS)
        self.init(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [
                .aqua, .darkAqua, .vibrantDark,
                .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark
            ])
            let isDark = [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark].contains(match)
            let isHighContrast = [.accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark].contains(match)
            let alpha = AppPaletteValues.alpha(
                isDark: isDark, isHighContrast: isHighContrast,
                light: lightAlpha, dark: darkAlpha,
                highContrastLight: highContrastLightAlpha, highContrastDark: highContrastDarkAlpha
            )
            return NSColor(hex: isDark ? dark : light, alpha: alpha)
        })
        #elseif os(iOS)
        self.init(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            // Wie auf dem Mac: „Kontrast erhöhen" macht Haarlinien kräftiger.
            let isHighContrast = traits.accessibilityContrast == .high
            let alpha = AppPaletteValues.alpha(
                isDark: isDark, isHighContrast: isHighContrast,
                light: lightAlpha, dark: darkAlpha,
                highContrastLight: highContrastLightAlpha, highContrastDark: highContrastDarkAlpha
            )
            return UIColor(hex: isDark ? dark : light, alpha: alpha)
        })
        #else
        self.init(.sRGB, red: Double((light >> 16) & 0xFF) / 255, green: Double((light >> 8) & 0xFF) / 255, blue: Double(light & 0xFF) / 255, opacity: lightAlpha)
        #endif
    }
}

#if os(macOS)
private extension NSColor {
    convenience init(hex: UInt32, alpha: Double) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}
#elseif os(iOS)
private extension UIColor {
    convenience init(hex: UInt32, alpha: Double) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}
#endif

// MARK: - Geometry

/// Shared radii keep the interface consistent.
enum AppRadius {
    static let small: CGFloat = 6
    static let medium: CGFloat = 8
    static let large: CGFloat = 12
    #if os(iOS)
    /// Entspricht dem Eckenradius nativer gruppierter Listen, damit Karten
    /// und Listen auf einem Bildschirm dieselbe Form haben.
    static let card: CGFloat = 26
    #else
    static let card: CGFloat = 14
    #endif
    static let sheet: CGFloat = 14
    static let pill: CGFloat = 1_000
}

/// Flächen kleiner Kennzeichnungen: Chips, Badges, Pillen und die Spur
/// hinter Balken. Eine Stelle statt verstreuter Deckkraftwerte.
enum AppFill {
    /// Deckkraft der neutralen Chip-/Badge-Fläche.
    static let subtleOpacity: Double = 0.06
    /// Deckkraft der Spur hinter Fortschritts- und Anteilsbalken.
    static let trackOpacity: Double = 0.08
    /// Deckkraft einer in der Inhaltsfarbe getönten Chip-Fläche.
    static let tintedOpacity: Double = 0.14

    /// Neutrale Chip-/Badge-Fläche.
    static var subtle: Color { Color.primary.opacity(subtleOpacity) }
    /// Spur hinter Balken.
    static var track: Color { Color.primary.opacity(trackOpacity) }
    /// Chip-Fläche in der Farbe ihres Inhalts (Tag, Status, Ton).
    static func tinted(_ color: Color) -> Color { color.opacity(tintedOpacity) }
    /// Wie `tinted(_:)` für Formstile wie `.tint`.
    static func tinted<S: ShapeStyle>(_ style: S) -> some ShapeStyle { style.opacity(tintedOpacity) }
}

/// Layout values are semantic rather than screen-specific. Feature views can
/// compose these values without owning a second spacing system.
enum AppLayout {
    #if os(macOS)
    static let pageHorizontalPadding: CGFloat = 28
    static let pageVerticalPadding: CGFloat = AppSpacing.xl
    static let sectionSpacing: CGFloat = AppSpacing.xl
    static let contentSpacing: CGFloat = AppSpacing.l
    #else
    static let pageHorizontalPadding: CGFloat = 16
    static let pageVerticalPadding: CGFloat = AppSpacing.s
    static let sectionSpacing: CGFloat = AppSpacing.m
    static let contentSpacing: CGFloat = AppSpacing.m
    #endif
    static let compactContentSpacing: CGFloat = AppSpacing.m
    #if os(macOS)
    static let cardPadding: CGFloat = 20
    #else
    static let cardPadding: CGFloat = 16
    #endif
    static let controlMinimumHeight: CGFloat = 32
    static let metricMinimumWidth: CGFloat = 136
    /// Horizontal title/action layout only applies when the actual page
    /// content can provide this width; narrower windows stack the header.
    static let pageHeaderHorizontalMinimumWidth: CGFloat = 620
    static let filterBarHorizontalMinimumWidth: CGFloat = 560
    /// Shared content rules used by feature layouts as they adopt the shell.
    static let dashboardTwoColumnMinimumWidth: CGFloat = 1_280
    static let summaryMaximumWidth: CGFloat = 1_400
    static let formSheetIdealWidth: CGFloat = 520
    static let formSheetMaximumWidth: CGFloat = 640
}

// MARK: - Typography

/// SF Pro mit enger Laufweite für Titel und große Zahlen; Beträge setzen
/// zusätzlich `monospacedDigit()`. Rounded nur für große Zahlen auf iOS.
enum AppTypography {
    #if os(iOS)
    /// iPhone: Textstil statt fester Größe, damit der Titel der
    /// eingestellten Schriftgröße folgt (Dynamic Type).
    static let pageTitle = Font.system(.title, weight: .bold)
    #else
    static let pageTitle = Font.system(size: 26, weight: .bold)
    #endif
    static let sheetTitle = Font.system(size: 17, weight: .semibold)
    #if os(iOS)
    // iOS: Textstile statt fester macOS-Größen. Überschriften stehen über
    // 16–17-pt-Zeilen und folgen der eingestellten Schriftgröße.
    /// iPhone: dieselbe fette Abschnittsüberschrift wie `groupTitle`, damit
    /// Leseseiten und Detailseiten gleich gegliedert sind.
    static let sectionTitle = Font.title3.weight(.bold)
    static let sectionSubtitle = Font.footnote
    static let eyebrow = Font.caption.weight(.medium)
    static let amount = Font.callout.weight(.medium)
    static let rowMetric = Font.callout.weight(.semibold)
    #else
    static let sectionTitle = Font.system(size: 13, weight: .semibold)
    static let sectionSubtitle = Font.caption
    static let eyebrow = Font.system(size: 10.5, weight: .medium)
    static let amount = Font.system(size: 13, weight: .medium)
    /// Betrag in einer Kontozeile.
    static let rowMetric = Font.system(size: 16, weight: .semibold)
    #endif
    #if os(iOS)
    // iPhone: große Zahlen in der Systemschrift, kräftig und eng gesetzt.
    // Alle Stufen sind Textstile und wachsen mit Dynamic Type; feste
    // Punktgrößen würden die eingestellte Schriftgröße ignorieren.
    static let heroMetric = Font.system(.largeTitle, weight: .bold)
    static let largeMetric = Font.system(.title, weight: .bold)
    static let metric = Font.system(.title3, weight: .semibold)
    /// Die eine Zahl der Startseite (größter Textstil).
    static let displayMetric = Font.system(.largeTitle, weight: .bold)
    /// Währungszeichen neben `displayMetric`, kleiner und zurückgenommen.
    static let displayCurrency = Font.system(.title2, weight: .semibold)
    static let compactMetric = Font.system(.subheadline, weight: .semibold)
    #else
    static let heroMetric = Font.system(size: 40, weight: .semibold)
    static let largeMetric = Font.system(size: 28, weight: .semibold)
    static let metric = Font.system(size: 21, weight: .semibold)
    static let displayMetric = Font.system(size: 48, weight: .bold)
    static let displayCurrency = Font.system(size: 26, weight: .semibold)
    static let compactMetric = Font.system(size: 15, weight: .semibold)
    #endif
    // Feste Stufen für Gruppen und Zeilen (iOS-Redesign): eine Überschrift
    // außerhalb der Karte, ein Zeilentitel, eine Metazeile, ein Betrag.
    static let groupTitle = Font.title3.weight(.bold)
    static let rowTitle = Font.body.weight(.medium)
    static let rowMeta = Font.subheadline
    static let rowAmount = Font.body.weight(.medium)
    static let label = Font.subheadline.weight(.medium)
    static let body = Font.body
    static let supporting = Font.callout
    static let metadata = Font.caption
    static let compactMetadata = Font.caption2
    /// Große Symbole in Zustandsseiten (Erfolg, leer, Bank-Anmeldung).
    static let stateSymbol = Font.system(size: 48)
    /// Achsenbeschriftung kleiner Diagramme. Nie kleiner als `caption2`,
    /// damit sie lesbar bleibt und auf iOS mit Dynamic Type wächst.
    static let chartAxis = Font.system(.caption2, weight: .medium)
    /// Schrittnummer in Einrichtungs-Abläufen.
    static let stepNumber = Font.system(size: 11, weight: .medium).monospacedDigit()
}

// MARK: - Tone

/// Meaning is expressed through a single semantic vocabulary.
enum AppTone: String, CaseIterable, Sendable {
    case neutral
    case accent
    case positive
    case warning
    case critical
    case information

    var foregroundColor: Color {
        switch self {
        case .neutral: .primary
        case .accent: AppPalette.brand
        case .positive: AppPalette.positive
        case .warning: AppPalette.warning
        case .critical: AppPalette.critical
        case .information: AppPalette.information
        }
    }

    /// Fortschritt im Plan (Budgets): auf iOS ruhig im Akzent statt Grün,
    /// damit nur Abweichungen (Orange, Rot) Aufmerksamkeit ziehen.
    static var onTrack: AppTone {
        #if os(iOS)
        .accent
        #else
        .positive
        #endif
    }

    /// Farbe einer Kennzahl. Auf iOS bleiben positive Summen neutral: Das
    /// Vorzeichen trägt die Bedeutung, Grün ist Geldeingängen in Listen
    /// vorbehalten, Rot und Orange echten Warnungen.
    var metricColor: Color {
        #if os(iOS)
        self == .positive ? .primary : foregroundColor
        #else
        foregroundColor
        #endif
    }

    /// Farbe für Flächen/Balken: `neutral` wird hier zum Markenakzent statt
    /// zu reinem Schwarz.
    var fillColor: Color {
        self == .neutral ? Color.secondary : foregroundColor
    }

    var defaultSystemImage: String {
        switch self {
        case .neutral: "circle"
        case .accent: "sparkles"
        case .positive: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .critical: "xmark.octagon.fill"
        case .information: "info.circle.fill"
        }
    }

    var accessibilityPrefix: String {
        switch self {
        case .neutral: String(localized: "Status")
        case .accent: String(localized: "Hervorgehoben")
        case .positive: String(localized: "Erfolgreich")
        case .warning: String(localized: "Warnung")
        case .critical: String(localized: "Fehler")
        case .information: String(localized: "Information")
        }
    }
}

// MARK: - Surfaces

/// Content surfaces stay solid (AGENTS rule 36): finance content cards never
/// use Liquid Glass or material as their background. Glass is reserved for
/// the functional layer (toolbars, floating controls) and is applied there
/// directly, never through these content roles.
enum AppSurface: Sendable {
    case plain
    /// Inhaltskarte mit Haarlinie und sehr weichem Schatten.
    case groupedContent
    /// Vertiefte Fläche innerhalb einer Karte.
    case insetContent
}

private struct AppSurfaceModifier: ViewModifier {
    let surface: AppSurface
    let cornerRadius: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        switch surface {
        case .plain:
            content
        case .groupedContent:
            #if os(iOS)
            // iPhone: keine Kartenfläche. Der Inhalt steht frei auf der
            // Seite; Abschnitte trennt der Abstand, nicht ein Kasten.
            content
            #else
            content
                .background(
                    shape
                        .fill(AppPalette.card)
                        .shadow(color: Color.black.opacity(0.05), radius: 6, y: 2)
                        .overlay { shape.strokeBorder(AppPalette.hairline, lineWidth: 1) }
                )
            #endif
        case .insetContent:
            content
                .background(shape.fill(AppPalette.sunken))
        }
    }
}

#if os(iOS)
/// `Form` ohne gruppierte Kästen: dieselben Zeilen und Bedienelemente in
/// einer freien Liste. `listStyle(.plain)` allein wirkt nur auf `List`,
/// ein `Form` bleibt sonst gruppiert.
private struct CalmFormStyle: FormStyle {
    func makeBody(configuration: Configuration) -> some View {
        List {
            // Ohne Trennlinien wie die Leseseiten: Zeilen gliedert der
            // Abstand, Abschnitte der fette Titel.
            configuration.content
                .listRowSeparator(.hidden)
                .listSectionSeparator(.hidden)
                .listRowBackground(Color.clear)
        }
        // Gruppiert statt `.plain`: Dort bleiben Abschnittstitel beim
        // Scrollen unter der Leiste kleben und überlagern sich.
        .listStyle(.grouped)
        // Aktionen bleiben Textlinks wie im gruppierten Formular.
        .buttonStyle(.borderless)
        // Schalter in der gedämpften Akzentfarbe statt System-Grün. Nur im
        // Formular gesetzt: Die Knöpfe der Leiste bleiben neutral.
        .tint(AppPalette.brand)
    }
}
#endif

extension View {
    func workspaceCanvas() -> some View {
        background(AppPalette.canvas)
    }

    func appSurface(
        _ surface: AppSurface,
        cornerRadius: CGFloat = AppRadius.card
    ) -> some View {
        modifier(AppSurfaceModifier(surface: surface, cornerRadius: cornerRadius))
    }

    /// Standard-Inhaltskarte mit Innenabstand.
    func financeCard(padding: CGFloat = AppLayout.cardPadding, cornerRadius: CGFloat = AppRadius.card) -> some View {
        #if os(iOS)
        // iPhone: ohne Kasten braucht es keinen seitlichen Innenabstand;
        // der Inhalt schließt bündig mit dem Seitenrand ab.
        self
            .padding(.vertical, padding / 2)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        #else
        self
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .appSurface(.groupedContent, cornerRadius: cornerRadius)
        #endif
    }

    /// Native `Form`/`List`-Inhalte auf der Arbeitsfläche statt auf dem
    /// Standardweiß, gruppierte Sektionen wirken dadurch wie Karten.
    func financeFormStyle() -> some View {
        #if os(iOS)
        // iPhone: freie Fläche statt gruppierter Kästen, Abschnittstitel
        // fett wie auf den Leseseiten; Zeilen trennt eine Haarlinie.
        self
            .formStyle(CalmFormStyle())
            .listStyle(.plain)
            .headerProminence(.increased)
            .scrollContentBackground(.hidden)
            .background(AppPalette.canvas)
            .contentMargins(.top, 8, for: .scrollContent)
        #else
        self
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(AppPalette.canvas)
        #endif
    }

    /// Kleine Versalien-Überschrift („Eyebrow").
    func eyebrowStyle(_ color: Color = .secondary) -> some View {
        #if os(iOS)
        // iOS: normale Schreibweise wie in Wallet/Health statt Versalien.
        self
            .font(.subheadline.weight(.medium))
            .foregroundStyle(color)
        #else
        self
            .font(AppTypography.eyebrow)
            .textCase(.uppercase)
            .tracking(0.6)
            .foregroundStyle(color)
        #endif
    }
}
