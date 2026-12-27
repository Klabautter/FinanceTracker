import SwiftUI

struct ImportColumnSheet: View {
    @State var selection: ImportColumns
    let apply: (ImportColumns) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(PrivacyPresentationState.self) private var privacy

    var body: some View {
        FormSheetScaffold(title: String(localized: "Spalten zuordnen"),
                          subtitle: String(localized: "Die Auswahl gilt nur für diese Datei.")) {
            VStack(alignment: .leading, spacing: AppSpacing.m) {
                if selection.headerless {
                    Label("Keine Kopfzeile erkannt. Die erste Transaktion wird mitgelesen.", systemImage: "text.line.first.and.arrowtriangle.forward")
                        .font(.callout)
                }
                field("Buchungsdatum", $selection.mapping.dateColumn, id: "date")
                Toggle("Getrennte Spalten für Soll und Haben", isOn: $selection.separateAmounts)
                if selection.separateAmounts {
                    optionalField("Soll · Ausgaben", $selection.mapping.debitColumn, id: "debit")
                    optionalField("Haben · Einnahmen", $selection.mapping.creditColumn, id: "credit")
                    optionalField("Kontrollbetrag", $selection.mapping.controlAmountColumn, id: "control-amount")
                } else {
                    field("Betrag", $selection.mapping.amountColumn, id: "amount")
                    optionalField("Soll/Haben-Kennzeichen", $selection.mapping.signColumn, id: "sign")
                }
                optionalField("Währung", $selection.mapping.currencyColumn, id: "currency")
                optionalField("Beschreibung", $selection.mapping.descriptionColumn, id: "description")
                optionalField("Händler", $selection.mapping.merchantColumn, id: "merchant")
                optionalField("Status", $selection.mapping.statusColumn, id: "status")
                optionalField("Buchungsart", $selection.mapping.typeColumn, id: "type")
                DisclosureGroup("Weitere Spalten") {
                    VStack(alignment: .leading, spacing: AppSpacing.m) {
                        optionalField("Uhrzeit", $selection.mapping.timeColumn, id: "time")
                        optionalField("Ersatzdatum bei leerem Feld", $selection.mapping.fallbackDateColumn, id: "fallback-date")
                        optionalField("Eindeutige Transaktions-ID", $selection.mapping.externalIDColumn, id: "id")
                        optionalField("Kontostand", $selection.mapping.balanceColumn, id: "balance")
                        optionalField("Gebühr", $selection.mapping.feeColumn, id: "fee")
                        optionalField("Währung der Gebühr", $selection.mapping.feeCurrencyColumn, id: "fee-currency")
                        optionalField("Originalbetrag", $selection.mapping.originalAmountColumn, id: "original")
                        optionalField("Originalwährung", $selection.mapping.originalCurrencyColumn, id: "original-currency")
                        optionalField("Cashback", $selection.mapping.cashbackColumn, id: "cashback")
                        optionalField("Cashback-Währung", $selection.mapping.cashbackCurrencyColumn, id: "cashback-currency")
                        optionalField("Kryptowährung", $selection.mapping.cryptoAssetColumn, id: "asset")
                        optionalField("Kryptomenge", $selection.mapping.cryptoAmountColumn, id: "quantity")
                        optionalField("Händlerkategorie", $selection.mapping.merchantCategoryColumn, id: "category")
                    }
                    .padding(.top, AppSpacing.s)
                }
                if selection.validated == nil {
                    Text("Wähle das Datum und mindestens eine Betragsspalte. Jede Spalte darf nur einmal verwendet werden.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        } actions: {
            Button("Abbrechen") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Vorschau aktualisieren") { dismiss(); apply(selection) }
                .primaryActionStyle()
                .disabled(selection.validated == nil)
                .accessibilityIdentifier("import-columns-apply")
        }
        .frame(minHeight: 360, idealHeight: 590)
    }

    private func field(_ title: LocalizedStringKey, _ binding: Binding<String>, id: String) -> some View {
        Picker(title, selection: binding) {
            Text("Nicht zugeordnet").tag("")
            ForEach(selection.columns) { column in
                let prefix = "\(column.position) · \(column.id)"
                Text(verbatim: privacy.hidesAmounts || column.example.isEmpty ? prefix : "\(prefix) — \(column.example)")
                    .tag(column.id)
            }
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("import-column-" + id)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func optionalField(_ title: LocalizedStringKey, _ binding: Binding<String?>, id: String) -> some View {
        field(title, Binding(get: { binding.wrappedValue ?? "" }, set: { binding.wrappedValue = $0.isEmpty ? nil : $0 }), id: id)
    }
}

/// Eingelesene Zeilen und Änderungen sind verschiedene Größen. Eine Zeile
/// kann z. B. einen Kauf und eine separate Gebühr enthalten.
struct ImportPreviewCounts: View {
    let prepared: PreparedImport

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.s) {
            LabeledContent("Erkannte Datensätze", value: "\(prepared.totalRows)")
                .foregroundStyle(.secondary)
            Divider()
            LabeledContent("Neue Transaktionen", value: "\(prepared.transactions.count)")
                .fontWeight(.semibold)
            if !prepared.updates.isEmpty {
                LabeledContent("Aktualisiert", value: "\(prepared.updates.count)")
            }
            if prepared.duplicateCount > 0 {
                LabeledContent(ImportResult.duplicateLabel, value: "\(prepared.duplicateCount)")
            }
            if !prepared.crossSourceDuplicates.isEmpty {
                LabeledContent("Bereits vorhanden (andere Quelle)", value: "\(prepared.crossSourceDuplicates.count)")
            }
            if prepared.failedCount > 0 {
                LabeledContent {
                    Text("\(prepared.failedCount)")
                } label: {
                    Label("Nicht importierbare Zeilen", systemImage: "exclamationmark.triangle")
                }
                .foregroundStyle(AppPalette.warning)
            }
        }
        .monospacedDigit()
        .padding(.vertical, AppSpacing.xs)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("import-preview-counts")
    }
}

struct ImportPreviewList<Row: View>: View {
    let transactions: [Transaction]
    let title: String
    @ViewBuilder var row: (Transaction) -> Row
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var matches: [Transaction] = []
    @State private var completedQuery = ""

    var body: some View {
        NavigationStack {
            List(query.isEmpty ? transactions : matches) { transaction in
                row(transaction)
            }
            .overlay {
                if !query.isEmpty, query == completedQuery, matches.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .searchable(text: $query, prompt: "Händler oder Datum")
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Schließen") { dismiss() }
                        .accessibilityIdentifier("import-preview-close")
                }
            }
            .task(id: query) {
                let term = query
                if term.isEmpty {
                    matches = []
                    completedQuery = ""
                    return
                }
                try? await Task.sleep(for: .milliseconds(130))
                guard !Task.isCancelled,
                      let result = try? await ImportPreviewPresentation.search(term, in: transactions),
                      !Task.isCancelled else { return }
                matches = result
                completedQuery = term
            }
        }
        .frame(idealWidth: 620, minHeight: 360, idealHeight: 560)
    }
}

/// Laufender Schritt; dazu läuft oben die Linie (`ImportView`).
struct ImportBusyRow: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        Text(title)
            .foregroundStyle(.secondary)
    }
}

/// Fortschritt und „Abbrechen“ in einer Zeile.
struct ImportProgressRow: View {
    let progress: ImportProgress
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: AppSpacing.m) {
            Group {
                switch progress {
                case .reading:
                    ImportBusyRow("Datei wird gelesen …")
                case .parsing:
                    ImportBusyRow("Transaktionen werden erkannt …")
                case .pdf(let page, let total, let ocr):
                    ProgressView(value: Double(page - 1), total: Double(total)) {
                        if ocr {
                            Text("Lokale Texterkennung · Seite \(page) von \(total)")
                        } else {
                            Text("PDF wird gelesen · Seite \(page) von \(total)")
                        }
                    }
                case .matching(let done, let total):
                    ProgressView(value: Double(done), total: Double(total)) {
                        Text("Transaktionen abgleichen · \(done) von \(total)")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Abbrechen", action: cancel)
                #if os(iOS)
                .buttonStyle(.borderless)
                #endif
                .accessibilityIdentifier("import-cancel-preparation")
        }
    }
}

struct ImportPageReview: View {
    let pages: [StatementPage]
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            LazyVStack(alignment: .leading, spacing: AppSpacing.s) {
                ForEach(pages) { page in
                    VStack(alignment: .leading, spacing: AppSpacing.xs) {
                        Text("Seite \(page.id) · \(page.rowCount) Datensätze")
                            .font(.subheadline.weight(.medium))
                        Text(page.statusDescription)
                            .font(AppTypography.metadata)
                            .foregroundStyle(page.needsReview ? AppPalette.warning : .secondary)
                        if page.expandedContent {
                            Text("Eingebettete PDF-Tabelle rekonstruiert")
                                .font(AppTypography.metadata).foregroundStyle(AppPalette.warning)
                        }
                        if page.paginationMismatch {
                            Text("Seitennummer passt nicht zur Datei")
                                .font(AppTypography.metadata).foregroundStyle(AppPalette.warning)
                        }
                        if page.usedOCR {
                            Text(page.lowConfidence ? "Texterkennung unsicher" : "Lokal per Texterkennung gelesen")
                                .font(AppTypography.metadata).foregroundStyle(AppPalette.warning)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                Text("PDF-Seiten mit Transaktionen · \(pages.filter { $0.rowCount > 0 }.count) von \(pages.count)")
                if pages.contains(where: \.paginationMismatch) {
                    Text("Die Seitenangaben passen nicht zur Datei. Bitte prüfe, ob Seiten fehlen oder vertauscht sind.")
                        .font(.callout).foregroundStyle(AppPalette.warning)
                }
                if pages.contains(where: \.usedOCR) {
                    Text("Scan erkannt. Prüfe besonders Dezimalstellen und Vorzeichen am Original.")
                        .font(.callout).foregroundStyle(AppPalette.warning)
                }
                if pages.contains(where: { $0.status == .unclear || $0.status == .unreadable }) {
                    Text("Auf mindestens einer Seite konnten keine Transaktionen sicher erkannt werden. Die Vorschau kann unvollständig sein.")
                        .font(.callout).foregroundStyle(AppPalette.warning)
                }
            }
        }
        .accessibilityIdentifier("import-page-review")
    }
}

private extension StatementPage {
    var statusDescription: String {
        switch status {
        case .verifiedBalance: String(localized: "Transaktionen mit der Kontoübersicht abgeglichen")
        case .table: String(localized: "Transaktionstabelle erkannt")
        case .inferred: String(localized: "Spalten ohne Überschrift aus dem Inhalt ermittelt")
        case .continuation: String(localized: "Fortsetzung der vorherigen Tabelle")
        case .blank: String(localized: "Leere Seite")
        case .notes: String(localized: "Hinweisseite ohne erkannte Transaktionen")
        case .unclear: String(localized: "Keine eindeutige Tabelle erkannt")
        case .unreadable: String(localized: "Seite nicht lesbar")
        }
    }
}

struct StatementTotalsView: View {
    let check: StatementReconciliation

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            Text("Gebuchte Transaktionen der Datei · \(check.currency.rawValue)")
                .font(.subheadline.weight(.medium))
            line("Eingänge", check.credit)
            line("Ausgänge", -check.debit)
            line("Veränderung", check.net)
            if check.feesIncluded > 0 { line("Im Betrag enthaltene Gebühren", -check.feesIncluded) }
            if check.feesSeparate > 0 { line("Zusätzlich berechnete Gebühren", -check.feesSeparate) }
            if let opening = check.opening, let closing = check.closing {
                line("Anfangsstand", opening)
                line("Endstand", closing)
            }
            if check.needsReview {
                Label("Transaktionen und Kontostände stimmen nicht überein.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(AppPalette.warning)
                if let delta = check.difference, delta != 0 { line("Differenz", delta) }
            } else if check.difference != nil {
                Label("Kontostände stimmen rechnerisch überein", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .accessibilityIdentifier("import-totals-" + check.id)
    }

    private func line(_ label: LocalizedStringKey, _ amount: Decimal) -> some View {
        LabeledContent(label) { MoneyText(money: Money(amount: amount, currency: check.currency)) }
    }
}

struct ImportDateQuestion: View {
    let example: String
    let apply: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.s) {
            Label("Welches Datum ist „\(example)“?", systemImage: "calendar.badge.questionmark")
                .font(.subheadline.weight(.medium))
            Text("Die Vorschau ist vorläufig. Die Auswahl wird für dieses Konto und Tabellenformat gespeichert.")
                .font(AppTypography.metadata).foregroundStyle(.secondary)
            ForEach(ImportDateOption.choices(for: example)) { option in
                let day = option.day.formatted(Date.FormatStyle(date: .long, time: .omitted, timeZone: .gmt))
                Button(option.monthFirst ? String(localized: "Monat zuerst · \(day)") : String(localized: "Tag zuerst · \(day)")) {
                    apply(option.monthFirst)
                }
                .accessibilityIdentifier(option.monthFirst ? "import-month-first" : "import-day-first")
            }
        }
    }
}

/// Kartenabrechnungen schreiben Käufe positiv, Kontoauszüge negativ.
struct ImportDirectionQuestion: View {
    let example: ImportedDirectionExample
    let apply: (AmountConvention) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.s) {
            Label("Ist dieser Betrag ein Kauf oder ein Geldeingang?", systemImage: "plus.forwardslash.minus")
                .font(.subheadline.weight(.medium))
            LabeledContent(example.label) { MoneyText(money: example.amount) }
            Text("Die Vorschau ist vorläufig. Die Auswahl wird für dieses Konto und Tabellenformat gespeichert.")
                .font(AppTypography.metadata).foregroundStyle(.secondary)
            Button("Kauf: Positive Beträge sind Ausgaben") { apply(.card) }
                .accessibilityIdentifier("import-positive-is-spending")
            Button("Geldeingang: Positive Beträge sind Einnahmen") { apply(.account) }
                .accessibilityIdentifier("import-positive-is-income")
        }
    }
}

/// Auf dem iPhone brauchen lange Bestätigungen die ganze Zeile. Die
/// Nebenaktionen bleiben auch bei größeren Schriftgraden vollständig lesbar.
struct ImportActionRow<Content: View>: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @ViewBuilder var content: Content

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: AppSpacing.s) { content }
                .labelStyle(.titleOnly)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
        } else if sizeClass == .compact {
            VStack(alignment: .leading, spacing: AppSpacing.s) { content }
        } else {
            ActionRow { content }
        }
    }
}
