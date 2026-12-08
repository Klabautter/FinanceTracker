import SwiftUI

extension View {
    /// „Kontostand neu laden“ (Übersicht, Konten): ruft vor `action` den
    /// iCloud-Abgleich und alle verbundenen Banken ab.
    ///
    /// iPhone: eigene Zieh-Animation (`BubbleRefresh`) statt des
    /// Standard-Spinners. Mac: kein Ziehen, also das normale `refreshable`.
    /// Anwenden direkt auf die ScrollView.
    func bankRefreshable(_ action: @escaping @MainActor () async -> Void) -> some View {
        #if os(iOS)
        modifier(BubbleRefresh(action: action))
        #else
        syncRefreshable(includingBanks: true, action)
        #endif
    }
}

#if os(iOS)
/// Zustand der Zieh-Animation. Liegt ein Exemplar in der Umgebung, zeichnet
/// `BubbleRefresh` das Gummiband auf Höhe der Titelleiste, und ein
/// `PullRefreshTitle` blendet dafür den Titel aus (Übersicht: der Monat).
/// Sonst erscheint es über dem Seitenanfang.
///
/// Die Form ist eine einzige Kapsel, die sich stufenlos verwandelt: Liegen
/// beide Enden auf demselben Punkt und ist sie ungespannt, ist sie der Kreis.
@MainActor @Observable
final class PullRefreshIndicator {
    enum Phase: Equatable {
        case idle, armed, refreshing, done
    }

    /// Gezogene Strecke in pt.
    fileprivate(set) var pull: CGFloat = 0
    fileprivate(set) var phase: Phase = .idle
    /// Lage der beiden Enden, -1 bis 1 (Bruchteil der größten Dehnung).
    fileprivate(set) var left: CGFloat = 0
    fileprivate(set) var right: CGFloat = 0
    /// 0 bis 1: Spannung; macht die Mitte dünner und schnürt sie ein.
    fileprivate(set) var tension: CGFloat = 0
    /// Plattgedrückt beim Anklatschen (positiv: breiter, negativ: höher).
    fileprivate(set) var squash: CGFloat = 0
    /// 0 bis 1: Schluss, der Kreis schluckt sich weg.
    fileprivate(set) var pop: CGFloat = 0

    /// Ab diesem Zug (pt) lädt das Loslassen neu.
    static let threshold: CGFloat = 86

    var progress: CGFloat { min(pull / Self.threshold, 1) }
    var isBusy: Bool { phase == .refreshing || phase == .done }
    /// 0: nichts zu sehen, 1: das Band ist voll zu sehen.
    var visibility: CGFloat { isBusy ? 1 : min(progress * 3, 1) }

    /// Dehnung als Bruchteil der größten: Anfangs gibt das Band nur zögernd
    /// nach, an der Schwelle ist es drei Viertel gedehnt, den Rest gibt es
    /// nur durch Weiterziehen.
    fileprivate static func stretch(forPull pull: CGFloat) -> CGFloat {
        let progress = min(pull / threshold, 1)
        let over = max(pull - threshold, 0)
        return 0.75 * pow(progress, 1.7) + 0.25 * (1 - exp(-over / 70))
    }
}

/// Titel der Leiste, der beim Ziehen verblasst und dem Gummiband Platz
/// macht; beim Schluss blendet er wieder ein. Das Band selbst zeichnet
/// `BubbleRefresh` auf Höhe der Leiste über die volle Breite: Der Platz des
/// Titels in der Leiste ist zu schmal und wird seitlich abgeschnitten.
struct PullRefreshTitle<Title: View>: View {
    let indicator: PullRefreshIndicator
    @ViewBuilder var title: Title

    var body: some View {
        // Beim Schluss (`done`) kommt der Titel schon zurück, während der
        // Kreis vergeht.
        let fade: CGFloat = switch indicator.phase {
        case .refreshing: 1
        case .done: 0
        case .idle, .armed: min(indicator.progress * 2.2, 1)
        }
        title
            .opacity(1 - fade)
            .blur(radius: 6 * fade)
            .scaleEffect(1 - 0.08 * fade)
            .allowsHitTesting(fade < 0.5)
    }
}

extension View {
    /// Das Neuladen der Seite zeichnet sein Gummiband in `PullRefreshTitle`.
    func pullRefreshIndicator(_ indicator: PullRefreshIndicator) -> some View {
        environment(indicator)
    }
}

/// Pull-to-Refresh als Gummiband: Beim Ziehen dehnt sich ein Kreis zu beiden
/// Seiten, wird in der Mitte dünner und schnürt sich ein; die Haptik zieht
/// in Stufen an. Beim Loslassen bleibt zufällig ein Ende stehen, das andere
/// schießt darauf zu und kurz darüber hinaus; der Kreis klatscht an und
/// pendelt in die Mitte. Beim Abruf atmet er leicht, zum Schluss schluckt er
/// sich weg, während der Titel zurückkommt. Nur iPhone; der Mac nutzt
/// `refreshable`.
private struct BubbleRefresh: ViewModifier {
    @Environment(\.syncBanksBeforeRefresh) private var syncBanksBeforeRefresh
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(PullRefreshIndicator.self) private var titleIndicator: PullRefreshIndicator?
    let action: @MainActor () async -> Void

    /// Ohne Titel-Gummiband zeichnet die Seite es selbst.
    @State private var ownIndicator = PullRefreshIndicator()
    /// Spannungsstufe 0 bis 3 beim Ziehen; jede höhere Stufe tickt etwas
    /// kräftiger, die Schwelle selbst gibt `armedTicks`.
    @State private var tensionLevel = 0
    @State private var armedTicks = 0
    @State private var slapTicks = 0
    @State private var doneTicks = 0
    /// Weit vom Seitenanfang weg gescrollt: beim Schließen nicht springen.
    @State private var isScrolledAway = false
    @State private var scrollPosition = ScrollPosition(edge: .top)

    /// Höhe, die das eigene Band während des Ladens freihält.
    private static let restingHeight: CGFloat = 60
    /// Höhe des Bereichs des Bands in der Titelleiste.
    private static let titleBarHeight: CGFloat = 44
    /// Abstand der Titelmitte über dem sicheren Bereich (iPhone, kleine
    /// Titelleiste, im Simulator nachgemessen).
    private static let titleBarCenterInset: CGFloat = 32
    /// Lang genug, dass der Kreis nach dem Loslassen in der Mitte auspendelt;
    /// kürzer wirkt der Abruf wie ein Flackern.
    private static let minimumDuration: Duration = .milliseconds(1000)

    private var indicator: PullRefreshIndicator { titleIndicator ?? ownIndicator }
    private var drawsOwnBand: Bool { titleIndicator == nil }
    private var reservesSpace: Bool { drawsOwnBand && indicator.isBusy }

    func body(content: Content) -> some View {
        content
            .safeAreaPadding(.top, reservesSpace ? Self.restingHeight : 0)
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            } action: { _, offset in
                track(offset: offset)
            }
            .onScrollPhaseChange { oldPhase, newPhase in
                guard oldPhase == .interacting, newPhase != .interacting,
                      indicator.phase == .armed else { return }
                Task { await refresh() }
            }
            .overlay(alignment: .top) {
                if drawsOwnBand {
                    PullBandIndicator(indicator: indicator, maxSpread: 60)
                        .frame(width: 150, height: 60)
                        .frame(height: indicator.isBusy ? max(indicator.pull, Self.restingHeight) : indicator.pull)
                        .clipped()
                } else {
                    // Mitte der Titelleiste, direkt über dem sicheren
                    // Bereich. Das Band reicht bis kurz vor den Rand, auch
                    // unter die Knöpfe der Leiste.
                    GeometryReader { proxy in
                        PullBandIndicator(indicator: indicator, maxSpread: proxy.size.width / 2 - 16)
                            .frame(width: proxy.size.width, height: Self.titleBarHeight)
                            .position(x: proxy.size.width / 2, y: -Self.titleBarCenterInset)
                    }
                    .allowsHitTesting(false)
                }
            }
            .sensoryFeedback(trigger: tensionLevel) { old, new in
                new > old ? .impact(weight: .light, intensity: 0.25 + 0.2 * Double(new)) : nil
            }
            .sensoryFeedback(.impact(weight: .medium), trigger: armedTicks)
            .sensoryFeedback(.impact(weight: .light, intensity: 0.7), trigger: slapTicks)
            .sensoryFeedback(.success, trigger: doneTicks)
            // Ziehen erreicht VoiceOver und Schaltersteuerung nicht; das
            // native `refreshable` bietet dafür eine Aktion, diese hier
            // ersetzt sie. Läuft schon ein Abruf, tut sie nichts.
            .accessibilityAction(named: Text("Aktualisieren")) {
                guard !indicator.isBusy else { return }
                Task { await refresh() }
            }
    }

    /// Ziehen: Form folgt dem Finger, Schwelle schaltet scharf.
    private func track(offset: CGFloat) {
        let indicator = indicator
        let newPull = max(0, -offset)
        indicator.pull = newPull
        isScrolledAway = offset > Self.restingHeight
        guard indicator.phase == .idle || indicator.phase == .armed else { return }
        let stretch = PullRefreshIndicator.stretch(forPull: newPull)
        indicator.left = -stretch
        indicator.right = stretch
        indicator.tension = indicator.progress
        tensionLevel = min(Int(indicator.progress * 4), 3)
        switch indicator.phase {
        case .idle where newPull >= PullRefreshIndicator.threshold:
            indicator.phase = .armed
            armedTicks += 1
        case .armed where newPull < PullRefreshIndicator.threshold:
            indicator.phase = .idle
        default:
            break
        }
    }

    private func refresh() async {
        let indicator = indicator
        // Nie zwei Abrufe übereinander (z. B. Bedienungshilfen-Aktion
        // während des Ziehens). `phase` wird unten vor dem ersten `await`
        // gesetzt, ein zweiter Aufruf sieht den laufenden also sicher.
        guard !indicator.isBusy else { return }
        if reduceMotion {
            withAnimation(.easeOut(duration: 0.2)) {
                indicator.phase = .refreshing
                indicator.left = 0
                indicator.right = 0
                indicator.tension = 0
            }
        } else {
            // Loslassen: Zufällig bleibt ein Ende stehen, das andere schießt
            // beschleunigt darauf zu und ein Stück darüber hinaus. Dabei
            // entspannt sich das Gummi, und der Kreis klatscht platt an …
            let held: CGFloat = Bool.random() ? indicator.left : indicator.right
            let beyond = held + (held < 0 ? -0.05 : 0.05)
            withAnimation(.easeIn(duration: 0.16)) {
                indicator.phase = .refreshing
                indicator.left = beyond
                indicator.right = beyond
                indicator.tension = 0
                indicator.squash = 1
            }
            try? await Task.sleep(for: .milliseconds(160))
            slapTicks += 1
            // … und pendelt schwungvoll in die Mitte; das Nachwippen ist der
            // einzige Moment, in dem er unrund ist.
            withAnimation(.spring(response: 0.42, dampingFraction: 0.45)) {
                indicator.left = 0
                indicator.right = 0
                indicator.squash = 0
            }
        }
        let clock = ContinuousClock()
        let start = clock.now
        await syncBanksBeforeRefresh()
        await action()
        let elapsed = clock.now - start
        if elapsed < Self.minimumDuration {
            try? await Task.sleep(for: Self.minimumDuration - elapsed)
        }
        // Fertig: Der Kreis schluckt sich weg, während der Titel an
        // derselben Stelle zurückkommt.
        withAnimation(.linear(duration: 0.4)) {
            indicator.phase = .done
            indicator.pop = 1
        }
        doneTicks += 1
        try? await Task.sleep(for: .milliseconds(400))
        // Fällt der freigehaltene Platz weg, bliebe die Seite um seine Höhe
        // verschoben; am Seitenanfang gleitet sie mit zurück.
        withAnimation(.smooth(duration: 0.4)) {
            indicator.phase = .idle
            if reservesSpace, !isScrolledAway { scrollPosition.scrollTo(edge: .top) }
        }
        try? await Task.sleep(for: .milliseconds(450))
        var reset = SwiftUI.Transaction()
        reset.disablesAnimations = true
        withTransaction(reset) {
            indicator.pop = 0
            indicator.squash = 0
            indicator.left = 0
            indicator.right = 0
            indicator.tension = 0
        }
    }
}

/// Übersetzt den Zustand in die Form des Gummibands.
private struct PullBandIndicator: View {
    let indicator: PullRefreshIndicator
    /// Wie weit das Band zu jeder Seite reichen darf.
    let maxSpread: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Bewegung reduziert: kein Anschwellen und Wegschlucken zum
        // Schluss, der Kreis blendet nur aus.
        RubberBand(
            left: indicator.left * maxSpread,
            right: indicator.right * maxSpread,
            tension: indicator.tension,
            squash: indicator.squash,
            pop: reduceMotion ? 0 : indicator.pop,
            breathes: indicator.phase == .refreshing && !reduceMotion
        )
        .opacity(Double(indicator.visibility) * (reduceMotion ? Double(1 - indicator.pop) : 1))
        .allowsHitTesting(false)
        .accessibilityElement()
        .accessibilityLabel(Text("Bankdaten werden abgerufen"))
        .accessibilityHidden(indicator.phase != .refreshing)
    }
}

/// Das Gummiband als Material: eine gefüllte Kapsel, deren Enden bei `left`
/// und `right` liegen (pt ab der Mitte). Liegen beide auf einem Punkt, ist
/// sie ein Kreis. Gespannt wird sie flacher, in der Mitte dünner und
/// eingeschnürt; von oben ist sie etwas heller. `squash` drückt sie platt
/// (negativ: höher als breit), `pop` lässt den Kreis kurz anschwellen und
/// sich dann wegschlucken. Alles ist animierbar und wird pro Bild gerechnet,
/// daher verwandelt sich die Form stufenlos statt zu springen.
private struct RubberBand: View, Animatable {
    var left: CGFloat
    var right: CGFloat
    var tension: CGFloat
    var squash: CGFloat
    var pop: CGFloat
    /// Beim Abruf: ganz leichtes Atmen.
    let breathes: Bool

    /// Radius des ungedehnten Rings.
    private static let radius: CGFloat = 8
    /// Dicke des ungedehnten Gummis; gespannt wird die Mitte bis auf ein
    /// gutes Viertel dünner.
    private static let thickness: CGFloat = 3
    private static let thinnest: CGFloat = 0.27
    /// Ein Pastellton aus der Kategoriepalette.
    private static let tone = CategoryColorToken.blue.pastel

    nonisolated var animatableData: AnimatablePair<
        AnimatablePair<CGFloat, CGFloat>,
        AnimatablePair<AnimatablePair<CGFloat, CGFloat>, CGFloat>
    > {
        get { AnimatablePair(AnimatablePair(left, right), AnimatablePair(AnimatablePair(tension, squash), pop)) }
        set {
            left = newValue.first.first
            right = newValue.first.second
            tension = newValue.second.first.first
            squash = newValue.second.first.second
            pop = newValue.second.second
        }
    }

    var body: some View {
        TimelineView(.animation(paused: !breathes)) { timeline in
            let time = breathes ? timeline.date.timeIntervalSinceReferenceDate : 0
            Canvas { context, size in
                draw(in: &context, size: size, time: time)
            }
        }
    }

    /// Ein Punkt der Mittellinie mit der Dicke des Gummis an dieser Stelle.
    private struct Sample {
        var point: CGPoint
        var width: CGFloat
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, time: Double) {
        // Schluss: erst kurz anschwellen, dann beschleunigt auf null.
        let scale: CGFloat
        if pop < 0.25 {
            scale = 1 + 0.06 * pop / 0.25
        } else {
            let q = (pop - 0.25) / 0.75
            scale = 1.06 * max(1 - q * q, 0)
        }
        guard scale > 0.01 else { return }
        let breath = CGFloat(0.03 * sin(time * 2 * .pi / 1.6))
        let radius = Self.radius * scale * (1 + breath)
        let thickness = Self.thickness * max(scale, 0.5)

        let mid = CGPoint(x: size.width / 2 + (left + right) / 2, y: size.height / 2)
        let samples = outline(mid: mid, length: max(right - left, 0), radius: radius, thickness: thickness)
        let reach = radius + 4
        let shading = GraphicsContext.Shading.linearGradient(
            Gradient(colors: [Self.tone.mix(with: .white, by: 0.3), Self.tone]),
            startPoint: CGPoint(x: mid.x, y: mid.y - reach),
            endPoint: CGPoint(x: mid.x, y: mid.y + reach)
        )
        var faded = context
        faded.opacity = Double(1 - max((pop - 0.6) / 0.4, 0))
        faded.fill(material(samples), with: shading, style: FillStyle(eoFill: true))
    }

    /// Mittellinie der Kapsel: Oberkante, rechtes Ende, Unterkante, linkes
    /// Ende. `length` ist der Abstand der beiden Endmittelpunkte.
    private func outline(mid: CGPoint, length: CGFloat, radius: CGFloat, thickness: CGFloat) -> [Sample] {
        let straight = length / 2
        // Je länger, desto flacher (das Band hat nur so viel Stoff).
        let cap = radius * pow(radius / (radius + straight), 0.3)
        let waist = 0.5 * tension
        let stretchX = 1 + 0.4 * squash
        let stretchY = 1 - 0.35 * squash
        func height(_ x: CGFloat) -> CGFloat {
            guard straight > 0 else { return cap }
            let u = x / straight
            return cap * (1 - waist * (1 - u * u))
        }
        func width(_ x: CGFloat) -> CGFloat {
            guard straight > 0 else { return thickness }
            let u = abs(x) / straight
            return thickness * (1 - (1 - Self.thinnest) * tension * (1 - pow(u, 4)))
        }
        func place(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat) -> Sample {
            Sample(point: CGPoint(x: mid.x + x * stretchX, y: mid.y + y * stretchY), width: w)
        }
        var samples: [Sample] = []
        let steps = max(Int(straight / 1.5), 2)
        let capSteps = 24
        for index in 0...steps {
            let x = -straight + 2 * straight * CGFloat(index) / CGFloat(steps)
            samples.append(place(x, -height(x), width(x)))
        }
        for index in 1..<capSteps {
            let angle = -Double.pi / 2 + Double.pi * Double(index) / Double(capSteps)
            samples.append(place(straight + cap * CGFloat(cos(angle)), cap * CGFloat(sin(angle)), thickness))
        }
        for index in stride(from: steps, through: 0, by: -1) {
            let x = -straight + 2 * straight * CGFloat(index) / CGFloat(steps)
            samples.append(place(x, height(x), width(x)))
        }
        for index in 1..<capSteps {
            let angle = Double.pi / 2 + Double.pi * Double(index) / Double(capSteps)
            samples.append(place(-straight + cap * CGFloat(cos(angle)), cap * CGFloat(sin(angle)), thickness))
        }
        // Ohne Länge liegen Ober- und Unterkante auf einem Punkt; doppelte
        // Punkte würden die Kantenrichtung unbestimmt machen.
        var unique: [Sample] = []
        for sample in samples {
            if let last = unique.last,
               abs(last.point.x - sample.point.x) < 0.01, abs(last.point.y - sample.point.y) < 0.01 { continue }
            unique.append(sample)
        }
        return unique
    }

    /// Fläche des Gummis: die Mittellinie zu beiden Seiten um die halbe
    /// Dicke versetzt; außen und innen ergeben mit gerade-ungerade-Füllung
    /// einen Ring.
    private func material(_ samples: [Sample]) -> Path {
        let count = samples.count
        guard count > 2 else { return Path() }
        var outer: [CGPoint] = []
        var inner: [CGPoint] = []
        for index in 0..<count {
            let previous = samples[(index - 1 + count) % count].point
            let next = samples[(index + 1) % count].point
            var nx = next.y - previous.y
            var ny = previous.x - next.x
            let length = max(sqrt(nx * nx + ny * ny), 0.0001)
            nx /= length
            ny /= length
            let sample = samples[index]
            let half = sample.width / 2
            outer.append(CGPoint(x: sample.point.x + nx * half, y: sample.point.y + ny * half))
            inner.append(CGPoint(x: sample.point.x - nx * half, y: sample.point.y - ny * half))
        }
        var path = Path()
        path.addLines(outer)
        path.closeSubpath()
        path.addLines(inner)
        path.closeSubpath()
        return path
    }
}
#endif
