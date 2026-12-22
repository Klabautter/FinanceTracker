import SwiftUI

/// Ein neues Backup erstellen oder ein geschütztes öffnen. Ein Enum für EIN item-basiertes Sheet (mehrere
/// `sheet(isPresented:)` am selben View erzeugen auf macOS leere Sheets).
enum BackupSheetRequest: Identifiable, Equatable {
    case export
    case restore(fileName: String)

    var id: String {
        switch self {
        case .export: "export"
        case .restore(let fileName): "restore-\(fileName)"
        }
    }
}

/// Umfang und Schutz eines neuen Backups wählen oder das Passwort eines
/// geschützten eingeben. Das Passwort bleibt in diesem Dialog und wird
/// nirgends gespeichert.
struct BackupSheet: View {
    let request: BackupSheetRequest
    /// Fehler vom Öffnen (falsches Passwort).
    let errorMessage: String?
    let onExport: (_ password: String?, _ includeAttachments: Bool) async -> Void
    let onUnlock: (_ password: String) async -> Void

    @State private var password = ""
    @State private var repeated = ""
    @State private var includeAttachments = true
    @State private var usesPassword = false
    @State private var isWorking = false
    @Environment(\.dismiss) private var dismiss

    private var isExport: Bool { request == .export }

    /// Beim Festlegen: Mindestlänge und gleiche Wiederholung.
    private var problem: String? {
        isExport && usesPassword ? SettingsModel.backupPasswordProblem(password, repeated: repeated) : nil
    }

    private var canConfirm: Bool {
        !isWorking && (isExport && !usesPassword || !password.isEmpty) && problem == nil
    }

    var body: some View {
        #if os(iOS)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: AppSpacing.m) {
                    fields
                }
                .padding(.horizontal, AppLayout.pageHorizontalPadding)
                .padding(.vertical, AppSpacing.m)
            }
            .background(AppPalette.canvas.ignoresSafeArea())
            .loadingLine(while: isWorking)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCancelButton { dismiss() }
                        .disabled(isWorking)
                }
                ToolbarItem(placement: .confirmationAction) {
                    confirmButton
                }
            }
        }
        .interactiveDismissDisabled(isWorking)
        #else
        VStack(alignment: .leading, spacing: AppSpacing.m) {
            Text(title)
                .font(.headline)
            fields
            HStack {
                if isWorking {
                    Text(workingLabel)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Abbrechen", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isWorking)
                confirmButton
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(AppSpacing.l)
        .frame(width: 420)
        .loadingLine(while: isWorking)
        .background(AppPalette.canvas.ignoresSafeArea())
        .interactiveDismissDisabled(isWorking)
        #endif
    }

    @ViewBuilder
    private var fields: some View {
        if isExport {
            option("Belege einschließen", isOn: $includeAttachments, note: includeAttachments
                ? String(localized: "Fotos und Dateien an deinen Buchungen kommen mit ins Backup.")
                : String(localized: "Das Backup ist kleiner. Nach einer Wiederherstellung fehlen die Belegdateien."))
            option("Mit Passwort verschlüsseln", isOn: $usesPassword, note: usesPassword
                ? String(localized: "Ohne dieses Passwort lässt sich das Backup nicht öffnen. Die App speichert es nicht.")
                : String(localized: "Unverschlüsselt: Wer die Datei hat, kann alle Transaktionen und Kontokennungen lesen."))
        } else {
            note(String(localized: "Dieses Backup ist mit einem Passwort geschützt."))
        }
        if !isExport || usesPassword {
            SecureField("Passwort", text: $password)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("backup-password")
                .onSubmit { if !isExport { confirm() } }
        }
        if isExport && usesPassword {
            SecureField("Passwort wiederholen", text: $repeated)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("backup-password-repeat")
                .onSubmit { confirm() }
        }
        if let message = visibleMessage {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(AppPalette.critical)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("backup-password-error")
        }
    }

    private func option(_ title: LocalizedStringKey, isOn: Binding<Bool>, note text: String) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            Toggle(title, isOn: isOn)
                .disabled(isWorking)
            note(text)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var confirmButton: some View {
        Button(isExport ? "Erstellen" : "Öffnen") { confirm() }
            .disabled(!canConfirm)
            .accessibilityIdentifier("backup-password-confirm")
    }

    private var workingLabel: String {
        isExport ? String(localized: "Backup wird erstellt …") : String(localized: "Backup wird geöffnet …")
    }

    private var title: String {
        switch request {
        case .export: String(localized: "Backup exportieren")
        case .restore(let fileName): String(localized: "Passwort für „\(fileName)“")
        }
    }

    /// Erst ab der ersten Wiederholung meckern, nicht beim ersten Zeichen.
    private var visibleMessage: String? {
        if isExport {
            return repeated.isEmpty ? nil : problem
        }
        return errorMessage
    }

    private func confirm() {
        guard canConfirm else { return }
        isWorking = true
        Task {
            if isExport {
                await onExport(usesPassword ? password : nil, includeAttachments)
            } else {
                await onUnlock(password)
            }
            isWorking = false
        }
    }
}
