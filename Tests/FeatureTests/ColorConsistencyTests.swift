import Foundation
import SwiftUI
import Testing

@testable import FinanceTracker

/// „Gleiches Ding, gleiche Farbe“ (Docs/Design/Recherche/Konsistenz.md).
@Suite("ColorConsistency")
struct ColorConsistencyTests {
    private func category(_ name: String, _ token: CategoryColorToken, id: UUID = UUID()) -> FinanceTracker.Category {
        FinanceTracker.Category(id: id, name: name, systemIconName: "cart", colorToken: token)
    }

    private func budget(_ categories: [FinanceTracker.Category]) -> Budget {
        Budget(name: "Budget", amount: 100, categoryIDs: Set(categories.map(\.id)))
    }

    @Test("Jede Farbe gibt es genau einmal, Tags nutzen denselben Satz")
    func oneSet() {
        let values = CategoryColorToken.allCases.map(\.values)
        #expect(Set(values.map(\.light)).count == values.count)
        #expect(Set(values.map(\.dark)).count == values.count)
        for tag in TagColorToken.allCases {
            #expect(tag.categoryToken.rawValue == tag.rawValue)
        }
    }

    @Test("Budget trägt die Farbe seiner Kategorie; nur der Balken wird überschritten rot")
    func budgetColor() {
        let food = category("Lebensmittel", .green)
        #expect(CategoryColorToken.budgetValues(category: food) == CategoryColorToken.green.values)
        #expect(CategoryColorToken.budgetValues(category: food, isOverBudget: true) == AppPaletteValues.critical)
        #expect(CategoryColorToken.budgetValues(category: nil) == AppPaletteValues.accent)
    }

    @Test("Mehrere Kategorien: die alphabetisch erste, bei gleichem Namen die kleinere ID")
    func budgetLeadCategory() {
        let zoo = category("Zoo", .red)
        let car = category("auto", .blue)
        let budget = budget([zoo, car])
        #expect(budget.leadCategory(in: [zoo.id: zoo, car.id: car])?.id == car.id)
        #expect(budget.leadCategory(in: [zoo.id: zoo])?.id == zoo.id)
        #expect(budget.leadCategory(in: [:]) == nil)

        let first = category("Essen", .green, id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let second = category("Essen", .orange, id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!)
        #expect(self.budget([second, first]).leadCategory(in: [first.id: first, second.id: second])?.id == first.id)
    }

    @Test("Zahlungsplan: Farbe der Kategorie, Einnahme ohne Kategorie grün, Ausgabe ohne Kategorie keine")
    func planColor() {
        let rent = category("Wohnen", .indigo)
        #expect(CategoryColorToken.planToken(category: rent, direction: .expense) == .indigo)
        #expect(CategoryColorToken.planToken(category: rent, direction: .income) == .indigo)
        #expect(CategoryColorToken.planToken(category: nil, direction: .income) == .green)
        #expect(CategoryColorToken.planToken(category: nil, direction: .expense) == nil)
    }

    @Test("Widget: dieselbe Kategoriefarbe wie die App, nur überschritten rot")
    func widgetColor() {
        for token in CategoryColorToken.allCases {
            let line = widgetLine(spent: 50, token: token.rawValue)
            #expect(line.colorValues == token.values)
            #expect(line.barColorValues == token.values)
            #expect(widgetLine(spent: 101, token: token.rawValue).colorValues == token.values)
            #expect(widgetLine(spent: 101, token: token.rawValue).barColorValues == AppPaletteValues.critical)
        }
        // Fast ausgeschöpft ist nicht überschritten.
        #expect(widgetLine(spent: 100, token: "green").barColorValues == CategoryColorToken.green.values)
        #expect(widgetLine(spent: 50, token: "unbekannt").colorValues == AppPaletteValues.accent)
    }

    @Test("Widget: Ein Stand ohne Farbe aus einer älteren App bleibt lesbar")
    func oldWidgetSnapshot() throws {
        let json = #"{"id":"00000000-0000-0000-0000-000000000001","name":"Essen","systemIconName":"cart","spent":10,"limit":20,"currency":"EUR"}"#
        let line = try JSONDecoder().decode(WidgetSnapshot.BudgetLine.self, from: Data(json.utf8))
        #expect(line.colorToken == nil)
        #expect(line.colorValues == AppPaletteValues.accent)
    }

    #if os(macOS)
    @Test("Menüsymbol bringt seine Farbe mit, statt umgefärbt zu werden")
    func menuSymbolKeepsColor() throws {
        let image = NSImage.menuSymbol("circle.fill", token: .orange)
        #expect(!image.isTemplate)
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: 40, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
            space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        try #require(NSAppearance(named: .aqua)).performAsCurrentDrawingAppearance {
            image.draw(in: CGRect(x: 0, y: 0, width: 40, height: 40))
        }
        NSGraphicsContext.restoreGraphicsState()
        // Rohe Pixel statt `NSBitmapImageRep.colorAt`: Das deutet die Werte
        // als kalibriertes RGB und verschiebt sie beim Umrechnen.
        let data = try #require(context.data)
        let pixel = data.advanced(by: 20 * context.bytesPerRow + 20 * 4).assumingMemoryBound(to: UInt8.self)
        let expected = CategoryColorToken.orange.values.light
        #expect(abs(Int(pixel[0]) - Int((expected >> 16) & 0xFF)) <= 6)
        #expect(abs(Int(pixel[1]) - Int((expected >> 8) & 0xFF)) <= 6)
        #expect(abs(Int(pixel[2]) - Int(expected & 0xFF)) <= 6)
    }
    #endif

    private func widgetLine(spent: Decimal, token: String?) -> WidgetSnapshot.BudgetLine {
        .init(id: UUID(), name: "Essen", systemIconName: "cart", spent: spent, limit: 100, currency: "EUR", colorToken: token)
    }
}
