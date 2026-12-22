import SwiftUI

/// Wofür ein Passwort gebraucht wird: ein neues Backup schützen oder ein
/// geschütztes öffnen. Ein Enum für EIN item-basiertes Sheet (mehrere
/// `sheet(isPresented:)` am selben View erzeugen auf macOS leere Sheets).
enum BackupPasswordRequest: Identifiable, Equatable {
    case export
    case restore(fileName: String)

    var id: String {
        switch self {
        case .export: "export"
        case .restore(let fileName): "restore-\(fileName)"
        }
    }
}

/// Passwort für ein Backup festlegen oder eingeben. Das Passwort bleibt in
/// diesem Dialog und wird nirgends gespeichert.
struct BackupPasswordSheet: View {
    let request: BackupPasswordRequest
    /// Fehler vom Öffnen (falsches Passwort).
    let errorMessage: String?
    let onExport: (_ password: String, _ includeAttachments: Bool) async -> Void
    let onUnlock: (_ password: String) async -> Void

    @State private var password = ""
    @State private var repeated = ""
    @State private var includeAttachments = true
    @State private var isWorking = false
    @Environment(\.dismiss) private var dismiss

    private var isExport: Bool { request == .export }

    /// Beim Festlegen: Mindestlänge und gleiche Wiederholung.
    private var problem: String? {
        isExport ? SettingsModel.backupPasswordProblem(password, repeated: repeated) : nil
    }

    private var canConfirm: Bool {
        !isWorking && !password.isEmpty && problem == nil
    }

    var body: some View {
        #if os(iOS)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: AppSpacing.m) {
                    explanationText
                    fields
                }
                .padding(.horizontal, AppLayout.pageHorizontalPadding)
                .padding(.vertical, AppSpacing.m)
            }
            .background(AppPalette.canvas.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCancelButton { dismiss() }
                        .disabled(isWorking)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isWorking {
                        ProgressView()
                            .accessibilityLabel(workingLabel)
                    } else {
                        confirmButton
                    }
                }
            }
        }
        .interactiveDismissDisabled(isWorking)
        #else
        VStack(alignment: .leading, spacing: AppSpacing.m) {
            Text(title)
                .font(.headline)
            explanationText
            fields
            HStack {
                if isWorking {
                    ProgressView()
                        .controlSize(.small)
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
        .background(AppPalette.canvas.ignoresSafeArea())
        .interactiveDismissDisabled(isWorking)
        #endif
    }

    private var explanationText: some View {
        Text(explanation)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var fields: some View {
        SecureField("Passwort", text: $password)
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier("backup-password")
            .onSubmit { if !isExport { confirm() } }
        if isExport {
            SecureField("Passwort wiederholen", text: $repeated)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("backup-password-repeat")
                .onSubmit { confirm() }
            Toggle("Belege einschließen", isOn: $includeAttachments)
        }
        if let message = visibleMessage {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(AppPalette.critical)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("backup-password-error")
        }
    }

    private var confirmButton: some View {
        Button(isExport ? "Erstellen" : "Öffnen") { confirm() }
            .disabled(!canConfirm)
            .accessibilityIdentifier("backup-password-confirm")
    }

    private var workingLabel: String {
        isExport ? String(localized: "Backup wird verschlüsselt …") : String(localized: "Backup wird geöffnet …")
    }

    private var title: String {
        switch request {
        case .export: String(localized: "Backup schützen")
        case .restore(let fileName): String(localized: "Passwort für „\(fileName)“")
        }
    }

    private var explanation: String {
        isExport
            ? String(localized: "Ohne dieses Passwort lässt sich das Backup nicht öffnen. Die App speichert es nicht.")
            : String(localized: "Dieses Backup ist mit einem Passwort geschützt.")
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
                await onExport(password, includeAttachments)
            } else {
                await onUnlock(password)
            }
            isWorking = false
        }
    }
}
