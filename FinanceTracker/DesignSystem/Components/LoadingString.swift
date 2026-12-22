import SwiftUI

/// Die Saite: das eine Ladezeichen der App. Eine feine Linie, durch die eine
/// kleine Welle läuft. Sie steht immer oben über die ganze Breite, nie klein
/// in Zeilen oder Knöpfen: `loadingLine` beim Laden, `pullToRefresh` beim
/// Aktualisieren. Was gerade läuft, sagt bei Bedarf ein Text. Ein bekannter
/// Fortschritt bleibt ein Balken (`ProgressView(value:)`).
struct StringLine: Equatable {
    /// Durchhang in der Mitte in pt (negativ: nach oben).
    var sag: CGFloat = 0
    /// Lage der Welle, 0 bis 1 über die Breite; darf darüber hinauslaufen.
    var crest: CGFloat = 0.5
    /// Halbe Breite der Welle und ihres Schimmers als Anteil der Breite.
    var crestWidth: CGFloat = 0.2
    var crestHeight: CGFloat = 0
    /// Deckkraft der ruhenden Linie.
    var base: Double = 0.2
    /// Zusätzliche Deckkraft an der Welle.
    var glow: Double = 0
    /// Zusätzliche Deckkraft zur Mitte hin (gespannte Saite).
    var tension: Double = 0
    /// Deckkraft an den Enden als Anteil; 0 läuft weich aus.
    var edge: Double = 0

    /// Abstand der Linie von ihrer Ruhelage an der Stelle `u` (0 bis 1).
    func offset(at u: CGFloat) -> CGFloat {
        // sin(π) ist gerundet knapp negativ; die Potenz wäre dann keine Zahl.
        let arc = max(sin(.pi * u), 0)
        let distance = (u - crest) / (crestWidth * 0.62)
        return sag * pow(arc, 1.15) - crestHeight * exp(-distance * distance) * pow(arc, 0.5)
    }

    func opacity(at u: CGFloat) -> Double {
        let arc = Double(max(sin(.pi * u), 0))
        let distance = Double((u - crest) / crestWidth)
        let strength = base + glow * exp(-distance * distance) + tension * arc * arc
        return min(max(strength, 0), 1) * (edge + (1 - edge) * pow(arc, 0.5))
    }

    /// Zeichnet die Linie auf Höhe `y` über die volle Breite von `size`.
    func draw(in context: inout GraphicsContext, size: CGSize, y: CGFloat, lineWidth: CGFloat, color: Color) {
        guard size.width > 0 else { return }
        var path = Path()
        let steps = max(Int(size.width / 2), 12)
        for index in 0...steps {
            let u = CGFloat(index) / CGFloat(steps)
            let point = CGPoint(x: u * size.width, y: y + offset(at: u))
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        let stops = (0...32).map { index in
            let u = CGFloat(index) / 32
            return Gradient.Stop(color: color.opacity(opacity(at: u)), location: u)
        }
        context.stroke(
            path,
            with: .linearGradient(
                Gradient(stops: stops),
                startPoint: .zero,
                endPoint: CGPoint(x: size.width, y: 0)
            ),
            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
        )
    }

    /// Eine Welle läuft in `period` Sekunden einmal durch und kommt vorne
    /// wieder herein; außerhalb der Linie ist sie nicht zu sehen.
    static func crest(at time: TimeInterval, period: TimeInterval) -> CGFloat {
        let phase = max(time, 0).truncatingRemainder(dividingBy: period) / period
        return -0.22 + 1.44 * CGFloat(phase)
    }

    /// Bewegung reduziert: Die Linie steht und wird nur heller und dunkler.
    static func pulse(at time: TimeInterval) -> Double {
        0.3 + 0.2 * (1 - cos(time * 2 * .pi / 2))
    }
}
