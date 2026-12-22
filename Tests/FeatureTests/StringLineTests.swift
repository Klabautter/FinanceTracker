import CoreGraphics
import Testing
@testable import FinanceTracker

@Suite("Saite (Ladezeichen)")
struct StringLineTests {
    @Test("Enden liegen fest, die Mitte gibt nach")
    func endsStayFixed() {
        let line = StringLine(sag: 17)
        #expect(abs(line.offset(at: 0)) < 0.001)
        #expect(abs(line.offset(at: 1)) < 0.001)
        #expect(line.offset(at: 0.5) == 17)
    }

    @Test("Form und Deckkraft bleiben über die ganze Breite gültig")
    func valuesStayValid() {
        for time in stride(from: 0.0, through: 3, by: 0.05) {
            let line = StringLine(sag: -12, crest: StringLine.crest(at: time, period: 1.5), crestHeight: 7, glow: 0.95, tension: 0.75)
            for step in 0...100 {
                let u = CGFloat(step) / 100
                #expect(line.offset(at: u).isFinite)
                #expect((0...1).contains(line.opacity(at: u)))
            }
        }
    }

    @Test("Die Welle verschwindet an beiden Enden, bevor sie neu beginnt")
    func crestLoopsUnseen() {
        #expect(StringLine.crest(at: 0, period: 1.5) < 0)
        #expect(StringLine.crest(at: 1.499, period: 1.5) > 1)
        #expect(StringLine.crest(at: -0.2, period: 1.5) < 0)
    }

    @Test("Bei reduzierter Bewegung bleibt die Linie immer sichtbar")
    func pulseStaysVisible() {
        for time in stride(from: 0.0, through: 4, by: 0.1) {
            #expect((0.29...0.71).contains(StringLine.pulse(at: time)))
        }
    }
}
