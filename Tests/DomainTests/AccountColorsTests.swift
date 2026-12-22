import Foundation
import Testing

@testable import FinanceTracker

/// Ein Konto trägt auf jedem Gerät dieselbe Farbe: allein aus den IDs
/// berechnet, nicht aus Guthaben oder Reihenfolge.
@Suite("AccountColors")
struct AccountColorsTests {
    private func id(_ number: Int) -> UUID {
        UUID(uuidString: "00000000-0000-0000-0000-" + String(format: "%012X", number))!
    }

    @Test("Bekannte IDs ergeben feste Farben (stabil über Programmstarts und Geräte)")
    func knownValues() {
        let expected: [CategoryColorToken] = [.orange, .red, .teal, .green, .yellow, .purple, .blue, .indigo]
        let colors = AccountColors(accountIDs: (1...8).map(id))
        #expect((1...8).map { colors[id($0)] } == expected)
    }

    @Test("Reihenfolge und doppelte IDs ändern nichts")
    func orderIndependent() {
        let ids = [3, 1, 9, 17, 4].map(id)
        let reference = AccountColors(accountIDs: ids)
        #expect(AccountColors(accountIDs: ids.reversed()) == reference)
        #expect(AccountColors(accountIDs: ids + ids) == reference)
    }

    @Test("Stand, Name und Sichtbarkeit ändern die Farbe nicht")
    func balanceIndependent() {
        var account = Account(id: id(9), name: "Giro", type: .checking, currency: .eur, source: .manual, openingBalance: 10)
        let other = Account(id: id(1), name: "Reserve", type: .savings, currency: .eur, source: .manual, openingBalance: 9_000)
        let before = AccountColors([account, other])
        account.name = "Anderer Name"
        account.openingBalance = 50_000
        account.isHiddenInList = true
        #expect(AccountColors([other, account]) == before)
    }

    @Test("Gleicher Wunsch: die kleinere ID behält ihn, die andere nimmt die nächste freie Farbe")
    func collision() {
        // 1, 9 und 17 wünschen sich alle Orange.
        #expect([1, 9, 17].allSatisfy { AccountColors(accountIDs: [id($0)])[id($0)] == .orange })
        let colors = AccountColors(accountIDs: [17, 9, 1].map(id))
        #expect(colors[id(1)] == .orange)
        #expect(colors[id(9)] == .purple)
        #expect(colors[id(17)] == .teal)
    }

    @Test("Wer seinen Wunsch bekommt, wird von ausweichenden Konten nicht verdrängt")
    func wishBeforeDisplaced() {
        // 9 weicht Orange aus; Violett gehört schon 14, also Türkis.
        let colors = AccountColors(accountIDs: [1, 9, 14].map(id))
        #expect(colors[id(14)] == .purple)
        #expect(colors[id(9)] == .teal)
    }

    @Test("Bis acht Konten sind alle Farben verschieden, danach wiederholen sie sich")
    func moreThanPalette() {
        let eight = [1, 9, 17, 25, 2, 10, 18, 26].map(id)
        let colors = AccountColors(accountIDs: eight)
        #expect(Set(eight.map { colors[$0] }).count == 8)
        let ten = AccountColors(accountIDs: (1...10).map(id))
        #expect((1...10).allSatisfy { AccountColors.palette.contains(ten[id($0)]) })
    }

    @Test("Unbekanntes Konto ist grau, kein Konto trägt sonst Grau")
    func unknownIsGray() {
        #expect(AccountColors()[id(1)] == .gray)
        #expect(!AccountColors.palette.contains(.gray))
    }
}
