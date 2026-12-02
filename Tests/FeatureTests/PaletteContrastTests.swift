import Foundation
import Testing

@testable import FinanceTracker

/// Roadmap 6.2: Signalfarben, die als Text stehen (Beträge in Grün und Rot,
/// Hinweise in Orange und Blau), müssen auf jeder Fläche der App lesbar
/// sein. Geprüft wird nach WCAG 2.1 AA.
@Suite("PaletteContrast")
struct PaletteContrastTests {
    @Test("Kontrastformel: Schwarz auf Weiß 21 : 1, gleiche Farbe 1 : 1")
    func formula() {
        #expect(abs(AppPaletteValues.contrast(0x000000, 0xFFFFFF) - 21) < 0.001)
        #expect(AppPaletteValues.contrast(0x777777, 0x777777) == 1)
        // Bekannter Referenzwert: #767676 auf Weiß ist die AA-Grenze.
        #expect(abs(AppPaletteValues.contrast(0x767676, 0xFFFFFF) - 4.54) < 0.01)
    }

    @Test("Textfarben halten AA (4,5 : 1) auf jeder Fläche, hell und dunkel")
    func textColorsMeetAA() {
        for color in AppPaletteValues.textColors {
            for surface in AppPaletteValues.surfaces {
                let light = AppPaletteValues.contrast(color.value.light, surface.value.light)
                let dark = AppPaletteValues.contrast(color.value.dark, surface.value.dark)
                #expect(light >= 4.5, "\(color.name) auf \(surface.name) (hell): \(light)")
                #expect(dark >= 4.5, "\(color.name) auf \(surface.name) (dunkel): \(dark)")
            }
        }
    }

    @Test("iPhone: gedämpfter Akzent und weiche Signalfarben halten AA auf jeder iPhone-Fläche")
    func calmTextColorsMeetAA() {
        for color in AppPaletteValues.calmTextColors {
            for surface in AppPaletteValues.calmSurfaces {
                let light = AppPaletteValues.contrast(color.value.light, surface.value.light)
                let dark = AppPaletteValues.contrast(color.value.dark, surface.value.dark)
                #expect(light >= 4.5, "\(color.name) auf \(surface.name) (hell): \(light)")
                #expect(dark >= 4.5, "\(color.name) auf \(surface.name) (dunkel): \(dark)")
            }
        }
    }

    @Test("iPhone: das Akzent-Asset trägt dieselben Werte wie die Palette")
    func calmAccentAssetMatchesPalette() throws {
        let asset = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("FinanceTracker/Resources/Assets.xcassets/CalmAccent.colorset/Contents.json")
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: asset)) as? [String: Any])
        let colors = try #require(json["colors"] as? [[String: Any]])
        func hex(_ entry: [String: Any]) throws -> UInt32 {
            let color = try #require(entry["color"] as? [String: Any])
            let components = try #require(color["components"] as? [String: String])
            func channel(_ key: String) throws -> UInt32 {
                let text = try #require(components[key])
                return try #require(UInt32(text.replacingOccurrences(of: "0x", with: ""), radix: 16))
            }
            return try (channel("red") << 16) | (channel("green") << 8) | channel("blue")
        }
        let light = try #require(colors.first { $0["appearances"] == nil })
        let dark = try #require(colors.first { $0["appearances"] != nil })
        #expect(try hex(light) == AppPaletteValues.calmAccent.light)
        #expect(try hex(dark) == AppPaletteValues.calmAccent.dark)
    }

    @Test("Prognoselinie im Diagramm hält 3 : 1 auf Karte und Arbeitsfläche")
    func chartLineMeetsGraphicsContrast() {
        let line = AppPaletteValues.chartForecast
        for surface in [AppPaletteValues.card, AppPaletteValues.canvas] {
            #expect(AppPaletteValues.contrast(line.light, surface.light) >= 3)
            #expect(AppPaletteValues.contrast(line.dark, surface.dark) >= 3)
        }
    }
}
