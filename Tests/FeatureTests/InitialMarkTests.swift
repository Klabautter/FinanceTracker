import Testing

@testable import FinanceTracker

@Suite("InitialMark")
struct InitialMarkTests {
    @Test("Zeilen-Zeichen ist der erste Buchstabe oder die erste Ziffer")
    func initial() {
        #expect(InitialMark.initial(of: "kiosk am Platz") == "K")
        #expect(InitialMark.initial(of: "  *123 Shop") == "1")
        #expect(InitialMark.initial(of: "") == "?")
    }
}
