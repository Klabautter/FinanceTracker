import SwiftUI

/// Textfeld mit fester Beschriftung und einem Beispiel als Platzhalter: Die
/// Beschriftung bleibt auch im ausgefüllten Feld stehen.
struct LabeledTextField: View {
    let title: String
    var example: String?
    @Binding var text: String

    var body: some View {
        #if os(iOS)
        // Ohne eigenen Titel: `LabeledContent` benennt das Feld bereits,
        // sonst liest VoiceOver „Name, Name“.
        LabeledContent(title) {
            TextField("", text: $text, prompt: prompt)
                .multilineTextAlignment(.trailing)
        }
        #else
        TextField(title, text: $text, prompt: prompt)
            .accessibilityLabel(title)
        #endif
    }

    private var prompt: Text {
        Text(verbatim: example ?? "")
    }
}
