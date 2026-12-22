import SwiftUI

extension View {
    /// Herunterziehen zum Neuladen, überall gleich: Die Saite unter dem Titel
    /// gibt nach (`RefreshString`) statt des Standard-Spinners. Auch auf dem
    /// Mac, wo `refreshable` seit macOS 27 den Systemkreisel zeigt.
    /// Direkt an die ScrollView, Liste oder Tabelle, und nur einmal: Jede
    /// Anwendung lädt selbst und folgt nur einer Liste.
    ///
    /// - Parameter isTable: Mac-`Table`; sie meldet SwiftUI ihre Lage nicht.
    func pullToRefresh(isTable: Bool = false, _ action: @escaping @MainActor () async -> Void) -> some View {
        modifier(PullToRefresh(isTable: isTable, action: action))
    }
}

/// Zustand der Saite beim Neuladen: ziehen, ausschwingen, Welle, Aufleuchten.
///
/// iPhone: eine je Liste. Mac: eine für das Fenster (`MacRootView` legt sie in
/// die Umgebung und zeichnet sie), damit Ziehen und Bankabruf in jedem Bereich
/// an derselben Stelle zu sehen sind.
@MainActor
@Observable
final class RefreshString {
    enum Phase: Equatable {
        case idle, armed, refreshing, done
    }

    private(set) var phase: Phase = .idle
    private(set) var sag: CGFloat = 0
    /// 0 bis 1: wie weit bis zur Schwelle gezogen.
    private(set) var tension: CGFloat = 0
    /// 0 bis 1: Aufleuchten und Vergehen zum Schluss.
    private(set) var finish: CGFloat = 0
    /// Beginn des laufenden Abrufs; `nil`, wenn keiner läuft.
    private(set) var refreshStart: Date?
    /// Spannungsstufe 0 bis 3 beim Ziehen; jede höhere Stufe tickt etwas
    /// kräftiger, die Schwelle selbst gibt `armedTicks`.
    private(set) var tensionLevel = 0
    private(set) var armedTicks = 0
    private(set) var releaseTicks = 0
    private(set) var doneTicks = 0

    /// Gruppierte Listen melden den Finger nicht (iOS 27, `ScrollPhase`
    /// bleibt `idle`). Dort gilt das Zurückfedern unter die Schwelle als
    /// Loslassen.
    @ObservationIgnored private var reportsFinger = false
    /// Der laufende Abruf kam nicht vom Ziehen (`follow`).
    @ObservationIgnored private var followsOutside = false

    /// Ab diesem Zug (pt) wird neu geladen. Auf dem Mac kürzer: Dort gibt der
    /// Inhalt nur etwa ein Fünfzehntel des Trackpad-Wegs nach.
    #if os(macOS)
    static let threshold: CGFloat = 20
    #else
    static let threshold: CGFloat = 86
    #endif
    /// Durchhang an der Schwelle; darüber hinaus gibt sie kaum noch nach.
    private static let maximumSag: CGFloat = 17
    /// Lang genug, dass die Saite ausschwingt und die Welle zu sehen ist;
    /// kürzer wirkt der Abruf wie ein Flackern.
    private let minimumDuration: Duration
    /// Ein Abruf, der schneller fertig ist, zeigt nichts (`follow`): Der
    /// automatische prüft bei jeder Rückkehr in die App, meist ist nichts fällig.
    private let outsideDelay: Duration

    init(minimumDuration: Duration = .milliseconds(1200), outsideDelay: Duration = .milliseconds(300)) {
        self.minimumDuration = minimumDuration
        self.outsideDelay = outsideDelay
    }

    var isBusy: Bool { phase == .refreshing || phase == .done }

    private func stretch(to pull: CGFloat, reduceMotion: Bool) {
        let progress = min(pull / Self.threshold, 1)
        let beyond = max(pull - Self.threshold, 0)
        tension = progress
        sag = reduceMotion ? 0 : Self.maximumSag * pow(progress, 1.3) + 5 * (1 - exp(-beyond / 70))
        tensionLevel = min(Int(progress * 4), 3)
    }

    #if os(macOS)
    /// Lage der Liste: gescrollt, am Anfang oder darüber hinaus gezogen.
    enum Position: Equatable {
        case scrolled, top, pulled(CGFloat)

        init(offset: CGFloat) {
            self = offset > 0.5 ? .scrolled : offset < -0.5 ? .pulled(-offset) : .top
        }
    }

    /// Zieht diese Bewegung die Saite?
    @ObservationIgnored private var isPulling = false
    @ObservationIgnored private var reachedTop = Date.distantPast

    /// Mac: Wie im System lädt schon das Erreichen der Schwelle; das Loslassen
    /// meldet der Mac nicht, Tabellen nicht einmal den Finger. Damit Schwung
    /// beim Hochscrollen nichts auslöst, zählt nur ein Zug, vor dem die Liste
    /// kurz am Anfang stand.
    func track(_ old: Position, _ new: Position, now: Date = Date(), reduceMotion: Bool, action: @escaping @MainActor () async -> Void) {
        if old == .scrolled { reachedTop = now }
        guard case .pulled(let pull) = new else {
            isPulling = false
            if !isBusy { stretch(to: 0, reduceMotion: reduceMotion) }
            return
        }
        if old == .top, now.timeIntervalSince(reachedTop) > Self.restBeforePull { isPulling = true }
        guard isPulling, !isBusy else { return }
        stretch(to: pull, reduceMotion: reduceMotion)
        guard pull >= Self.threshold else { return }
        isPulling = false
        armedTicks += 1
        Task { await refresh(action) }
    }

    private static let restBeforePull: TimeInterval = 0.2
    #endif

    /// Ziehen: Die Saite folgt dem Finger, die Schwelle schaltet scharf.
    func track(pull: CGFloat, reduceMotion: Bool, action: @escaping @MainActor () async -> Void) {
        guard !isBusy else { return }
        stretch(to: pull, reduceMotion: reduceMotion)
        if phase == .idle, pull >= Self.threshold {
            phase = .armed
            armedTicks += 1
        } else if phase == .armed, pull < Self.threshold {
            if reportsFinger {
                phase = .idle
            } else {
                Task { await refresh(action) }
            }
        }
    }

    func scrollPhaseChanged(from old: ScrollPhase, to new: ScrollPhase, action: @escaping @MainActor () async -> Void) {
        if new == .interacting { reportsFinger = true }
        guard old == .interacting, new != .interacting, phase == .armed else { return }
        Task { await refresh(action) }
    }

    /// Nie zwei Abrufe übereinander (z. B. Bedienungshilfen-Aktion während
    /// des Ziehens): `phase` steht vor dem ersten `await`.
    func refresh(_ action: @MainActor () async -> Void) async {
        guard !isBusy else { return }
        releaseTicks += 1
        begin()
        let start = ContinuousClock().now
        await action()
        await end(startedAt: start)
    }

    /// Zeigt einen Abruf, den nicht das Ziehen gestartet hat (Knopf, Menü,
    /// Automatik). Läuft schon einer vom Ziehen, bleibt es bei dessen Welle.
    /// Gedacht für `.task(id: isRunning)`.
    func follow(isRunning: Bool) async {
        if isRunning {
            try? await Task.sleep(for: outsideDelay)
            guard !Task.isCancelled, !isBusy else { return }
            followsOutside = true
            begin()
        } else if followsOutside {
            followsOutside = false
            let shown = refreshStart.map { Date().timeIntervalSince($0) } ?? 0
            await end(startedAt: ContinuousClock().now - .seconds(shown))
        }
    }

    private func begin() {
        phase = .refreshing
        refreshStart = Date()
        finish = 0
        tensionLevel = 0
        // Loslassen: Die Saite schnellt zurück und schwingt kurz aus.
        withAnimation(.spring(response: 0.24, dampingFraction: 0.23)) { sag = 0 }
        withAnimation(.easeOut(duration: 0.4)) { tension = 0 }
    }

    private func end(startedAt start: ContinuousClock.Instant) async {
        let elapsed = ContinuousClock().now - start
        if elapsed < minimumDuration { await Self.pause(minimumDuration - elapsed) }
        phase = .done
        refreshStart = nil
        doneTicks += 1
        withAnimation(.easeOut(duration: 0.7)) { finish = 1 }
        await Self.pause(.milliseconds(700))
        finish = 0
        sag = 0
        tension = 0
        phase = .idle
    }

    /// Wartet auch dann zu Ende, wenn der Aufrufer abgebrochen wird: Sonst
    /// bräche das Aufleuchten mitten in der Bewegung ab.
    private static func pause(_ duration: Duration) async {
        await Task { try? await Task.sleep(for: duration) }.value
    }
}

private struct PullToRefresh: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Saite des Fensters (Mac); ohne sie zeichnet die Liste ihre eigene.
    @Environment(RefreshString.self) private var shared: RefreshString?
    @State private var own = RefreshString()
    let isTable: Bool
    let action: @MainActor () async -> Void

    private var string: RefreshString { shared ?? own }

    func body(content: Content) -> some View {
        content
            #if os(macOS)
            // Auch eine kurze Liste lässt sich ziehen.
            .scrollBounceBehavior(.always, axes: .vertical)
            .onScrollGeometryChange(for: RefreshString.Position.self) { geometry in
                RefreshString.Position(offset: geometry.contentOffset.y + geometry.contentInsets.top)
            } action: { old, new in
                string.track(old, new, reduceMotion: reduceMotion, action: action)
            }
            .background {
                if isTable {
                    TablePositionReader { old, new in
                        string.track(old, new, reduceMotion: reduceMotion, action: action)
                    }
                }
            }
            #else
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                max(0, -(geometry.contentOffset.y + geometry.contentInsets.top))
            } action: { _, pull in
                string.track(pull: pull, reduceMotion: reduceMotion, action: action)
            }
            .onScrollPhaseChange { oldPhase, newPhase in
                string.scrollPhaseChanged(from: oldPhase, to: newPhase, action: action)
            }
            #endif
            .overlay(alignment: .top) {
                if shared == nil { RefreshStringLine(string: own) }
            }
            // Ziehen erreicht VoiceOver und Schaltersteuerung nicht; das
            // native `refreshable` bietet dafür eine Aktion, diese hier
            // ersetzt sie. Läuft schon ein Abruf, tut sie nichts.
            .accessibilityAction(named: Text("Aktualisieren")) {
                Task { await string.refresh(action) }
            }
    }
}

/// Die Saite selbst, direkt unter der Titelleiste. Der Titel bleibt lesbar,
/// und die Seite muss keinen Platz freihalten.
struct RefreshStringLine: View {
    let string: RefreshString
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        PullStringShape(
            sag: string.sag,
            tension: string.tension,
            finish: string.finish,
            refreshStart: string.refreshStart,
            reduceMotion: reduceMotion
        )
        .accessibilityElement()
        .accessibilityLabel(Text("Seite wird aktualisiert"))
        .accessibilityHidden(string.phase != .refreshing)
        #if os(macOS)
        // Das Trackpad kennt nur einen Tick: an der Schwelle.
        .sensoryFeedback(.levelChange, trigger: string.armedTicks)
        #else
        .sensoryFeedback(trigger: string.tensionLevel) { old, new in
            new > old ? .impact(weight: .light, intensity: 0.25 + 0.2 * Double(new)) : nil
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: string.armedTicks)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.7), trigger: string.releaseTicks)
        .sensoryFeedback(.success, trigger: string.doneTicks)
        #endif
    }
}

extension View {
    /// Die Linie oben über die ganze Breite, solange etwas lädt. An die Seite
    /// oder das Sheet, außen an die ScrollView oder Liste (innen schneidet
    /// diese sie ab). Im Mac-Fenster steht sie immer unter der Titelleiste.
    func loadingLine(while isLoading: Bool) -> some View {
        overlay { LoadingLine(isLoading: isLoading) }
    }
}

struct LoadingLine: View {
    let isLoading: Bool

    /// Was schneller lädt, zeigt nichts: Sonst flackert jeder Wechsel.
    static let delay: Duration = .milliseconds(300)
    /// Inhaltsfläche des Mac-Fensters (`MacRootView`).
    static let windowSpace = NamedCoordinateSpace.named("window-content")

    @State private var start: Date?
    /// Linie des Fensters (Mac): Läuft sie schon, reicht die eine.
    @Environment(RefreshString.self) private var windowString: RefreshString?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            if let start {
                // Im Sheet gibt es die Fensterfläche nicht: eigene Fläche.
                let window = proxy.bounds(of: Self.windowSpace)
                let area = window ?? CGRect(origin: .zero, size: proxy.size)
                PullStringShape(sag: 0, tension: 0, finish: 0, refreshStart: start, reduceMotion: reduceMotion)
                    .frame(width: area.width)
                    .offset(x: area.minX, y: area.minY)
                    .opacity(window != nil && windowString?.isBusy == true ? 0 : 1)
                    .accessibilityElement()
                    .accessibilityLabel("Wird geladen")
            }
        }
        .allowsHitTesting(false)
        .task(id: isLoading) {
            guard isLoading else {
                start = nil
                return
            }
            try? await Task.sleep(for: Self.delay)
            guard !Task.isCancelled else { return }
            start = Date()
        }
    }
}

/// Übersetzt den Zustand in die Linie. `sag`, `tension` und `finish` sind
/// animierbar, damit das Ausschwingen pro Bild gerechnet wird.
private struct PullStringShape: View, Animatable {
    var sag: CGFloat
    var tension: CGFloat
    var finish: CGFloat
    /// Beginn des laufenden Abrufs; `nil`, wenn keiner läuft.
    let refreshStart: Date?
    let reduceMotion: Bool

    /// Platz über der Ruhelage für Welle und Ausschwingen.
    private static let headroom: CGFloat = 16
    /// Mac: etwas unter der Titelleiste, die sonst die Welle abschneidet.
    #if os(macOS)
    private static let rest: CGFloat = 5
    #else
    private static let rest: CGFloat = 0
    #endif
    private static let height: CGFloat = 44
    /// Die Welle kommt erst, wenn die Saite ausgeschwungen ist.
    private static let settleTime: TimeInterval = 0.35

    nonisolated var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(sag, AnimatablePair(tension, finish)) }
        set {
            sag = newValue.first
            tension = newValue.second.first
            finish = newValue.second.second
        }
    }

    var body: some View {
        TimelineView(.animation(paused: refreshStart == nil)) { timeline in
            Canvas { context, size in
                guard let line = line(at: timeline.date) else { return }
                line.draw(in: &context, size: size, y: Self.headroom, lineWidth: 1.6, color: AppPalette.brand)
            }
        }
        .frame(height: Self.height)
        .offset(y: Self.rest - Self.headroom)
        .allowsHitTesting(false)
    }

    private func line(at date: Date) -> StringLine? {
        var line = StringLine(sag: sag, crestWidth: 0.15, edge: 0.35)
        if let refreshStart {
            let time = date.timeIntervalSince(refreshStart)
            line.tension = 0.75 * Double(tension)
            if reduceMotion {
                line.base = StringLine.pulse(at: time)
            } else {
                let strength = min(max((time - Self.settleTime) / 0.4, 0), 1)
                line.crest = StringLine.crest(at: time - Self.settleTime, period: 1.9)
                line.crestHeight = 3.2 * CGFloat(strength)
                line.glow = 0.95 * strength
            }
            return line
        }
        if finish > 0 {
            // Fertig: Das Leuchten läuft aus der Mitte nach außen und vergeht.
            line.base = 0.2 * Double(1 - finish)
            line.crestWidth = 0.05 + finish
            line.glow = 0.7 * Double(1 - max((finish - 0.4) / 0.6, 0))
            return line
        }
        guard tension > 0 else { return nil }
        line.base = 0.2 * Double(min(tension * 3, 1))
        line.tension = 0.75 * Double(tension)
        return line
    }
}

#if os(macOS)
/// Lage einer `Table`: `onScrollGeometryChange` meldet dort nichts (macOS 27),
/// deshalb direkt von der AppKit-Scrollansicht hinter der Tabelle.
private struct TablePositionReader: NSViewRepresentable {
    let onChange: @MainActor (RefreshString.Position, RefreshString.Position) -> Void

    func makeNSView(context: Context) -> ReaderView { ReaderView() }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.onChange = onChange
        view.attachIfNeeded()
    }

    final class ReaderView: NSView {
        var onChange: (@MainActor (RefreshString.Position, RefreshString.Position) -> Void)?
        private weak var observed: NSClipView?
        private var position = RefreshString.Position.top

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Die Tabelle daneben kann einen Durchlauf später entstehen.
            Task { [weak self] in self?.attachIfNeeded() }
        }

        override func layout() {
            super.layout()
            attachIfNeeded()
        }

        func attachIfNeeded() {
            guard window != nil, observed?.window == nil, let clip = findTableClipView() else { return }
            NotificationCenter.default.removeObserver(self)
            observed = clip
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: clip
            )
        }

        @objc private func boundsChanged(_ notification: Notification) {
            guard let clip = observed else { return }
            // Der Spaltenkopf liegt als Rand über den Zeilen.
            let new = RefreshString.Position(offset: clip.bounds.minY + clip.contentInsets.top)
            guard new != position else { return }
            let old = position
            position = new
            onChange?(old, new)
        }

        /// Die Tabelle mit genau dieser Fläche: Ausgeblendete Bereiche liegen
        /// mit eigenen Tabellen an derselben Stelle im Fenster.
        private func findTableClipView() -> NSClipView? {
            let own = convert(bounds, to: nil)
            var container = superview
            while let current = container {
                if let clip = Self.tableClipView(in: current, covering: own) { return clip }
                container = current.superview
            }
            return nil
        }

        private static func tableClipView(in view: NSView, covering frame: CGRect) -> NSClipView? {
            if let table = view as? NSTableView, let scroll = table.enclosingScrollView {
                let found = scroll.convert(scroll.bounds, to: nil)
                let matches = abs(found.minX - frame.minX) < 2 && abs(found.minY - frame.minY) < 2
                    && abs(found.width - frame.width) < 2 && abs(found.height - frame.height) < 2
                return matches ? scroll.contentView : nil
            }
            for child in view.subviews {
                if let clip = tableClipView(in: child, covering: frame) { return clip }
            }
            return nil
        }
    }
}
#endif
