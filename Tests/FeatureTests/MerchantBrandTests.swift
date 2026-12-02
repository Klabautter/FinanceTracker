import Testing

@testable import FinanceTracker

@Suite("MerchantBrand")
struct MerchantBrandTests {
    @Test("Marken werden als ganze Wörter im Händlernamen erkannt")
    func matchesWholeWords() {
        #expect(MerchantBrand.match("REWE Markt GmbH")?.monogram == "R")
        #expect(MerchantBrand.match("Uber *Trip")?.monogram == "U")
        #expect(MerchantBrand.match("dm-drogerie markt")?.monogram == "dm")
        #expect(MerchantBrand.match("McDonald's Wien")?.monogram == "M")
        #expect(MerchantBrand.match("Wiener Linien")?.monogram == "WL")
        #expect(MerchantBrand.match("H&M Online")?.monogram == "H&M")
    }

    @Test("Teilwörter und unbekannte Händler ergeben keine Marke")
    func ignoresPartialWords() {
        #expect(MerchantBrand.match("Admiral Sportwetten") == nil)
        #expect(MerchantBrand.match("Kiosk am Platz") == nil)
        #expect(MerchantBrand.match("Spargelhof") == nil)
    }

    @Test("Zeilen-Zeichen ist der erste Buchstabe oder die erste Ziffer")
    func initialFallback() {
        #expect(MerchantBrand.initial(of: "kiosk am Platz") == "K")
        #expect(MerchantBrand.initial(of: "  *123 Shop") == "1")
        #expect(MerchantBrand.initial(of: "") == "?")
    }
}
