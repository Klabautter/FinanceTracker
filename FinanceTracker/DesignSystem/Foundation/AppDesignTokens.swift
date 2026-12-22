import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - Palette

/// Klare, ruhige Oberfläche mit eindeutiger Finanzsemantik: Grün heißt
/// Einnahme, Rot heißt über Budget oder im Minus, Ocker heißt Achtung,
/// Ausgaben bleiben schwarz. Interaktion folgt der Akzentfarbe aus den macOS-Einstellungen.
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

    // Farben der Daten: auf Mac und iPhone derselbe Ton. Nur Bedienelemente
    // unterscheiden sich, siehe `brand`.
    static let positive = Color(AppPaletteValues.positive)
    static let critical = Color(AppPaletteValues.critical)
    static let warning = Color(AppPaletteValues.warning)
    static let information = Color(AppPaletteValues.accent)
    /// „Ausgegeben“: Kurve, Plan-Balken und Budget ohne Kategorie.
    static let spent = Color(AppPaletteValues.accent)
    /// Sammlungen haben keine eigene Farbe: überall dasselbe Blau.
    static let collection = CategoryColorToken.blue.color

    #if os(iOS)
    /// Bedienelemente. Der globale Akzent (Links, Schalter, Systemknöpfe)
    /// kommt aus dem Farb-Asset `CalmAccent` mit denselben Werten.
    static let brand = Color(AppPaletteValues.accent)
    #else
    /// Bedienelemente folgen der System-Akzentfarbe.
    static let brand = Color.accentColor
    #endif

    /// Diagramme: Einnahmen grün, Ausgaben rot, weicher als die Textfarben.
    static let chartIncome = Color(AppPaletteValues.chartIncome)
    static let chartExpense = Color(AppPaletteValues.chartExpense)
    static let chartForecast = Color(AppPaletteValues.chartForecast)
}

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
    static let metadata = Font.caption
    static let compactMetadata = Font.caption2
    /// Achsenbeschriftung kleiner Diagramme. Nie kleiner als `caption2`,
    /// damit sie lesbar bleibt und mit Dynamic Type wächst.
    static let chartAxis = Font.system(.caption2, weight: .medium)
    static let eyebrow = Font.caption.weight(.medium)
    static let amount = Font.callout.weight(.medium)
    static let rowMetric = Font.callout.weight(.semibold)
    #else
    static let sectionTitle = Font.system(size: 13, weight: .semibold)
    /// Kleinste Schrift auf dem Mac: 11 pt. `caption`, `caption2` und
    /// `footnote` sind dort nur 10 pt groß.
    static let sectionSubtitle = Font.subheadline
    static let metadata = Font.subheadline
    static let compactMetadata = Font.subheadline
    static let chartAxis = Font.system(.subheadline, weight: .medium)
    static let eyebrow = Font.system(size: 11, weight: .medium)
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
    /// Große Symbole in Zustandsseiten (Erfolg, leer, Bank-Anmeldung).
    static let stateSymbol = Font.system(size: 48)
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

#if os(macOS)
/// Natives gruppiertes Formular mit weißen Karten wie auf den Seiten statt
/// der grauen Systemkästen; Textfelder sind als Felder zu erkennen.
/// `listRowBackground` wirkt im gruppierten Mac-Formular nicht: Jede Zeile
/// trägt deshalb ihre Fläche selbst, der Abschnitt schneidet sie rund zu.
private struct CardFormStyle: FormStyle {
    func makeBody(configuration: Configuration) -> some View {
        Form {
            ForEach(sections: configuration.content) { section in
                if section.containerValues.isUntitledSection {
                    Section { rows(section) } footer: { footer(section) }
                } else {
                    Section { rows(section) } header: { section.header } footer: { footer(section) }
                }
            }
        }
        .formStyle(.grouped)
        .textFieldStyle(.roundedBorder)
    }

    private func rows(_ section: SectionConfiguration) -> some View {
        let first = section.content.first?.id
        return ForEach(section.content) { row in
            row
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    // Reicht über den Zeilenabstand hinaus bis zum Kartenrand.
                    AppPalette.card
                        .padding(.horizontal, -40)
                        .padding(.vertical, -20)
                }
                .overlay(alignment: .top) {
                    // Die Fläche verdeckt die Trennlinie des Systems.
                    if row.id != first {
                        Divider().offset(y: -10.5)
                    }
                }
        }
    }

    @ViewBuilder
    private func footer(_ section: SectionConfiguration) -> some View {
        if !section.footer.isEmpty { section.footer }
    }
}
#endif

extension ContainerValues {
    @Entry var isUntitledSection = false
}

extension View {
    /// Abschnitt ohne Überschrift: `CardFormStyle` kann das nicht selbst
    /// erkennen und hielte sonst Platz für eine Überschrift frei.
    func untitledSection() -> some View {
        containerValue(\.isUntitledSection, true)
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
            .formStyle(CardFormStyle())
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
