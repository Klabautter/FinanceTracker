import SwiftUI

extension View {
    /// Herunterziehen zum Neuladen, überall gleich.
    ///
    /// iPhone: Die Saite unter dem Titel gibt nach (`PullString`) statt des
    /// Standard-Spinners. Mac: kein Ziehen, also das normale `refreshable`.
    /// Direkt an die ScrollView oder Liste, und nur einmal: Jede Anwendung
    /// zeichnet und lädt selbst und folgt nur einer Liste.
    func pullToRefresh(_ action: @escaping @MainActor () async -> Void) -> some View {
        #if os(iOS)
        modifier(PullString(action: action))
        #else
        refreshable { await action() }
        #endif
    }
}

#if os(iOS)
/// Pull-to-Refresh als Saite: Eine feine Linie direkt unter der Titelleiste
/// gibt beim Ziehen nach, die Haptik zieht in Stufen an. Beim Loslassen
/// schwingt sie aus, beim Abruf läuft eine kleine Welle hindurch, zum
/// Schluss leuchtet sie kurz auf und ist weg. Der Titel bleibt lesbar, und
/// die Seite muss keinen Platz freihalten.
private struct PullString: ViewModifier {
    private enum Phase: Equatable {
        case idle, armed, refreshing, done
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let action: @MainActor () async -> Void

    @State private var phase: Phase = .idle
    @State private var sag: CGFloat = 0
    /// 0 bis 1: wie weit bis zur Schwelle gezogen.
    @State private var tension: CGFloat = 0
    /// 0 bis 1: Aufleuchten und Vergehen zum Schluss.
    @State private var finish: CGFloat = 0
    @State private var refreshStart = Date.distantPast
    /// Gruppierte Listen melden den Finger nicht (iOS 27, `ScrollPhase`
    /// bleibt `idle`). Dort gilt das Zurückfedern unter die Schwelle als
    /// Loslassen.
    @State private var reportsFinger = false
    /// Spannungsstufe 0 bis 3 beim Ziehen; jede höhere Stufe tickt etwas
    /// kräftiger, die Schwelle selbst gibt `armedTicks`.
    @State private var tensionLevel = 0
    @State private var armedTicks = 0
    @State private var releaseTicks = 0
    @State private var doneTicks = 0

    /// Ab diesem Zug (pt) lädt das Loslassen neu.
    private static let threshold: CGFloat = 86
    /// Durchhang an der Schwelle; darüber hinaus gibt sie kaum noch nach.
    private static let maximumSag: CGFloat = 17
    /// Lang genug, dass die Saite ausschwingt und die Welle zu sehen ist;
    /// kürzer wirkt der Abruf wie ein Flackern.
    private static let minimumDuration: Duration = .milliseconds(1200)

    private var isBusy: Bool { phase == .refreshing || phase == .done }

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                max(0, -(geometry.contentOffset.y + geometry.contentInsets.top))
            } action: { _, pull in
                track(pull: pull)
            }
            .onScrollPhaseChange { oldPhase, newPhase in
                if newPhase == .interacting { reportsFinger = true }
                guard oldPhase == .interacting, newPhase != .interacting, phase == .armed else { return }
                Task { await refresh() }
            }
            .overlay(alignment: .top) {
                PullStringShape(
                    sag: sag,
                    tension: tension,
                    finish: finish,
                    refreshStart: phase == .refreshing ? refreshStart : nil,
                    reduceMotion: reduceMotion
                )
                .accessibilityElement()
                .accessibilityLabel(Text("Seite wird aktualisiert"))
                .accessibilityHidden(phase != .refreshing)
            }
            .sensoryFeedback(trigger: tensionLevel) { old, new in
                new > old ? .impact(weight: .light, intensity: 0.25 + 0.2 * Double(new)) : nil
            }
            .sensoryFeedback(.impact(weight: .medium), trigger: armedTicks)
            .sensoryFeedback(.impact(weight: .light, intensity: 0.7), trigger: releaseTicks)
            .sensoryFeedback(.success, trigger: doneTicks)
            // Ziehen erreicht VoiceOver und Schaltersteuerung nicht; das
            // native `refreshable` bietet dafür eine Aktion, diese hier
            // ersetzt sie. Läuft schon ein Abruf, tut sie nichts.
            .accessibilityAction(named: Text("Aktualisieren")) {
                Task { await refresh() }
            }
    }

    /// Ziehen: Die Saite folgt dem Finger, die Schwelle schaltet scharf.
    private func track(pull: CGFloat) {
        guard !isBusy else { return }
        let progress = min(pull / Self.threshold, 1)
        let beyond = max(pull - Self.threshold, 0)
        tension = progress
        sag = reduceMotion ? 0 : Self.maximumSag * pow(progress, 1.3) + 5 * (1 - exp(-beyond / 70))
        tensionLevel = min(Int(progress * 4), 3)
        if phase == .idle, pull >= Self.threshold {
            phase = .armed
            armedTicks += 1
        } else if phase == .armed, pull < Self.threshold {
            if reportsFinger {
                phase = .idle
            } else {
                Task { await refresh() }
            }
        }
    }

    private func refresh() async {
        // Nie zwei Abrufe übereinander (z. B. Bedienungshilfen-Aktion
        // während des Ziehens). `phase` wird vor dem ersten `await` gesetzt,
        // ein zweiter Aufruf sieht den laufenden also sicher.
        guard !isBusy else { return }
        phase = .refreshing
        refreshStart = Date()
        finish = 0
        tensionLevel = 0
        releaseTicks += 1
        // Loslassen: Die Saite schnellt zurück und schwingt kurz aus.
        withAnimation(.spring(response: 0.24, dampingFraction: 0.23)) { sag = 0 }
        withAnimation(.easeOut(duration: 0.4)) { tension = 0 }

        let clock = ContinuousClock()
        let start = clock.now
        await action()
        let elapsed = clock.now - start
        if elapsed < Self.minimumDuration {
            try? await Task.sleep(for: Self.minimumDuration - elapsed)
        }

        phase = .done
        doneTicks += 1
        withAnimation(.easeOut(duration: 0.7)) { finish = 1 }
        try? await Task.sleep(for: .milliseconds(700))
        finish = 0
        sag = 0
        tension = 0
        phase = .idle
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
        .offset(y: -Self.headroom)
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
#endif
