import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Eintrag mit Farbpunkt für Menüs und Auswahllisten (Konto, Kategorie, Tag).
struct ColorMenuLabel: View {
    let title: String
    let token: CategoryColorToken

    var body: some View {
        Label { Text(title) } icon: { Image.menuSymbol("circle.fill", token: token) }
    }
}

/// Kategorie in einem Menü: am Mac ihr Symbol, am iPhone ihr Farbpunkt.
struct CategoryMenuLabel: View {
    let category: Category

    var body: some View {
        #if os(macOS)
        Label { Text(category.name) } icon: { Image.menuSymbol(category.systemIconName, token: category.colorToken) }
        #else
        ColorMenuLabel(title: category.name, token: category.colorToken)
        #endif
    }
}

extension Image {
    /// Menüs zeichnen nur Text und Bild und färben Symbole um. Das Bild
    /// bringt seine Farbe deshalb selbst mit.
    static func menuSymbol(_ name: String, token: CategoryColorToken) -> Image {
        #if os(macOS)
        Image(nsImage: .menuSymbol(name, token: token))
        #elseif os(iOS)
        let symbol = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(scale: .small)) ?? UIImage()
        return Image(uiImage: symbol.withTintColor(UIColor(token.color), renderingMode: .alwaysOriginal))
        #endif
    }
}

#if os(macOS)
extension NSImage {
    static func menuSymbol(_ name: String, token: CategoryColorToken) -> NSImage {
        let isDot = name == "circle.fill"
        let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: isDot ? 8 : 12, weight: .medium)) ?? NSImage()
        // Erst beim Zeichnen gefärbt, damit Hell und Dunkel stimmen.
        let image = NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect)
            NSColor(token.color).set()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.isTemplate = false
        return image
    }
}
#endif
