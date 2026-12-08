import Foundation
import SwiftUI
import Testing
#if os(macOS)
import AppKit
#endif

@testable import FinanceTracker

/// Widgets: Formatierung wie in der App (typografisches Minus), Signalfarben
/// aus der kontrastgeprüften Palette und Überschreitung nicht nur per Farbe.
/// Design-Tokens: „Kontrast erhöhen“ wählt auf macOS und iOS dieselbe
/// Deckkraft.
@Suite("Prio 2: Design und Accessibility")
struct Prio2DesignAndA11yTests {
    private func line(spent: Decimal, limit: Decimal) -> WidgetSnapshot.BudgetLine {
        WidgetSnapshot.BudgetLine(
            id: UUID(),
            name: "Lebensmittel",
            systemIconName: "cart",
            spent: spent,
            limit: limit,
            currency: "EUR"
        )
    }

    // MARK: - Widget-Formatierung

    @Test("Negative Widget-Beträge nutzen das typografische Minus")
    func widgetAmountUsesTypographicMinus() {
        let text = WidgetFormatting.amount(-1234, currency: "EUR", hidden: false)
        #expect(text.contains("\u{2212}"))
        #expect(!text.contains("-"))
        #expect(WidgetFormatting.minusSign == MoneyFormatter.minusSign)
    }

    @Test("Positive und verborgene Widget-Beträge bleiben ohne Minus")
    func widgetAmountPositiveAndHidden() {
        let positive = WidgetFormatting.amount(250, currency: "EUR", hidden: false)
        #expect(!positive.contains("\u{2212}"))
        #expect(!positive.contains("-"))
        #expect(WidgetFormatting.amount(-250, currency: "EUR", hidden: true) == "•••")
    }

    @Test("Überschrittenes Budget wird im Accessibility-Wert genannt")
    func overBudgetIsAnnouncedAsText() {
        let marker = String(localized: "überschritten")
        let over = WidgetFormatting.budgetAccessibilityValue(line(spent: 120, limit: 100), hidden: false)
        let within = WidgetFormatting.budgetAccessibilityValue(line(spent: 80, limit: 100), hidden: false)
        let exact = WidgetFormatting.budgetAccessibilityValue(line(spent: 100, limit: 100), hidden: false)

        #expect(over.contains(marker))
        #expect(!within.contains(marker))
        #expect(!exact.contains(marker))
    }

    @Test("Überschreitung bleibt auch bei verborgenen Beträgen hörbar, ohne Beträge zu verraten")
    func overBudgetHiddenAmounts() {
        let value = WidgetFormatting.budgetAccessibilityValue(line(spent: 120, limit: 100), hidden: true)
        #expect(value.contains(String(localized: "überschritten")))
        #expect(!value.contains("120"))
        #expect(!value.contains("100"))
    }

    // MARK: - Widget-Farben

    @Test("Widget-Signalfarben entsprechen der kontrastgeprüften Palette")
    func widgetPaletteMatchesAppPalette() {
        #if os(iOS)
        let expected = (AppPaletteValues.calmPositive, AppPaletteValues.calmCritical, AppPaletteValues.calmWarning)
        #else
        let expected = (AppPaletteValues.positive, AppPaletteValues.critical, AppPaletteValues.warning)
        #endif
        #expect(WidgetPalette.positiveValues.light == expected.0.light)
        #expect(WidgetPalette.positiveValues.dark == expected.0.dark)
        #expect(WidgetPalette.criticalValues.light == expected.1.light)
        #expect(WidgetPalette.criticalValues.dark == expected.1.dark)
        #expect(WidgetPalette.warningValues.light == expected.2.light)
        #expect(WidgetPalette.warningValues.dark == expected.2.dark)
    }

    #if os(macOS)
    @Test("Widget-Farben passen sich hell/dunkel an")
    func widgetColorsResolvePerAppearance() throws {
        let color = NSColor(WidgetPalette.critical)
        func hex(_ name: NSAppearance.Name) throws -> UInt32 {
            let appearance = try #require(NSAppearance(named: name))
            var result: UInt32 = 0
            appearance.performAsCurrentDrawingAppearance {
                guard let rgb = color.usingColorSpace(.sRGB) else { return }
                let r = UInt32((rgb.redComponent * 255).rounded())
                let g = UInt32((rgb.greenComponent * 255).rounded())
                let b = UInt32((rgb.blueComponent * 255).rounded())
                result = r << 16 | g << 8 | b
            }
            return result
        }
        let light = try hex(.aqua)
        let dark = try hex(.darkAqua)
        #expect(light == WidgetPalette.criticalValues.light)
        #expect(dark == WidgetPalette.criticalValues.dark)
    }
    #endif

    // MARK: - Hochkontrast

    @Test("„Kontrast erhöhen“ wählt die Hochkontrast-Deckkraft, hell wie dunkel")
    func highContrastAlphaSelection() {
        func alpha(dark: Bool, high: Bool) -> Double {
            AppPaletteValues.alpha(
                isDark: dark, isHighContrast: high,
                light: 0.07, dark: 0.08,
                highContrastLight: 0.35, highContrastDark: 0.45
            )
        }
        #expect(alpha(dark: false, high: false) == 0.07)
        #expect(alpha(dark: true, high: false) == 0.08)
        #expect(alpha(dark: false, high: true) == 0.35)
        #expect(alpha(dark: true, high: true) == 0.45)
    }

    @Test("Ohne eigenen Hochkontrast-Wert gilt die normale Deckkraft")
    func highContrastFallsBackToRegularAlpha() {
        let light = AppPaletteValues.alpha(
            isDark: false, isHighContrast: true,
            light: 0.5, dark: 0.6, highContrastLight: nil, highContrastDark: nil
        )
        let dark = AppPaletteValues.alpha(
            isDark: true, isHighContrast: true,
            light: 0.5, dark: 0.6, highContrastLight: nil, highContrastDark: nil
        )
        #expect(light == 0.5)
        #expect(dark == 0.6)
    }

    #if os(macOS)
    @Test("Haarlinie löst im normalen Modus mit der zurückhaltenden Deckkraft auf")
    func hairlineRegularAlpha() throws {
        // Hochkontrast-Erscheinungsbilder lassen sich nicht per
        // NSAppearance(named:) erzwingen; die Auswahl prüft
        // `highContrastAlphaSelection`, hier die Verdrahtung des Tokens.
        let color = NSColor(AppPalette.hairline)
        func alpha(_ name: NSAppearance.Name) throws -> Double {
            let appearance = try #require(NSAppearance(named: name))
            var result = -1.0
            appearance.performAsCurrentDrawingAppearance {
                result = Double(color.usingColorSpace(.sRGB)?.alphaComponent ?? -1)
            }
            return result
        }
        let light = try alpha(.aqua)
        let dark = try alpha(.darkAqua)
        #expect(abs(light - 0.07) < 0.005)
        #expect(abs(dark - 0.08) < 0.005)
    }
    #endif
}
