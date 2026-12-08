import AppKit
import SwiftUI

/// Fenster-Befehle (⌘1…⌘8, ⌘K, Prüfliste öffnen) dürfen nicht hinter einer
/// offenen Rückfrage wirken. SwiftUI-Sheets sperren sie über den Fokus von
/// selbst; `confirmationDialog` und `alert` sind dagegen AppKit-Sheets, bei
/// denen die Szenenwerte des Hauptfensters aktiv bleiben. Ohne diese Sperre
/// wechselte der Bereich, während die Rückfrage (z. B. „Konto und
/// Transaktionen löschen?“) über dem fremden Bereich stehen blieb.
enum WindowModality {
    /// `true`, wenn das Fenster selbst ein Sheet ist oder eines zeigt.
    @MainActor
    static func isPresentingModal(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window.sheetParent != nil || window.attachedSheet != nil || !window.sheets.isEmpty
    }

    /// Führt einen Fenster-Befehl nur ohne offene Rückfrage aus; sonst ein
    /// Hinweiston wie bei jedem gesperrten Menübefehl.
    @MainActor
    static func performUnlessModal(in window: NSWindow?, _ action: () -> Void) {
        guard !isPresentingModal(window) else {
            NSSound.beep()
            return
        }
        action()
    }
}

/// Merkt sich das Fenster, in dem eine Ansicht hängt (schwach), damit
/// Fenster-Befehle auch dann das richtige Fenster prüfen, wenn mehrere
/// Hauptfenster offen sind oder die App gerade nicht vorn ist.
@MainActor
final class HostWindowReference {
    weak var window: NSWindow?
}

private struct HostWindowReader: NSViewRepresentable {
    let reference: HostWindowReference

    func makeNSView(context: Context) -> NSView {
        let view = WindowTrackingView()
        view.reference = reference
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? WindowTrackingView)?.reference = reference
        reference.window = nsView.window
    }

    private final class WindowTrackingView: NSView {
        var reference: HostWindowReference?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reference?.window = window
        }
    }
}

extension View {
    /// Trägt das Host-Fenster dieser Ansicht in `reference` ein.
    func readingHostWindow(into reference: HostWindowReference) -> some View {
        background(HostWindowReader(reference: reference).frame(width: 0, height: 0))
    }
}
