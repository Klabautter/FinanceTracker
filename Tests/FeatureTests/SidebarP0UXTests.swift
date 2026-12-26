import Foundation
import Testing

@testable import FinanceTracker

/// P0 UX: Import ist über Konten & Verbindungen erreichbar; die Prüfliste
/// ist über die Command Palette und den macOS-Befehl erreichbar.
@MainActor
@Suite("SidebarP0UX")
struct SidebarP0UXTests {

    @Test("AppSection-Titel entsprechen den kanonischen Navigationsnamen")
    func sectionTitles() {
        #expect(AppSection.overview.title == "Übersicht")
        #expect(AppSection.transactions.title == "Transaktionen")
        #expect(AppSection.analytics.title == "Analyse")
        #expect(AppSection.budgets.title == "Budgets")
        #expect(AppSection.recurring.title == "Wiederkehrend")
        #expect(AppSection.pockets.title == "Sammlungen")
        #expect(AppSection.accounts.title == "Konten")
        #expect(AppSection.categories.title == "Kategorien")
    }

    @Test("Sidebar gruppiert alle Sektionen nach Alltag, Planung und Organisation")
    func sidebarGroupsWithoutEingang() {
        let groups = AppSection.sidebarGroups
        let all = groups.flatMap(\.sections)
        #expect(Set(all).count == all.count, "Sektion doppelt vergeben")
        #expect(Set(all) == Set(AppSection.allCases), "Nicht alle Sektionen in der Sidebar")
        #expect(groups.map(\.title) == ["Alltag", "Planung", "Organisation"])
        #expect(groups.map(\.sections) == [
            [.overview, .accounts, .transactions, .analytics],
            [.budgets, .recurring],
            [.pockets, .categories],
        ])
        #expect(AppSection.allCases.count == 8, "Import/Prüfliste/Tags sind keine Sektionen mehr")
    }

    @Test("⌘1…⌘9 folgen der Sidebar-Reihenfolge und decken alle Bereiche ab")
    func shortcutSectionsFollowSidebarOrder() {
        let shortcuts = AppSection.shortcutSections
        #expect(shortcuts.count <= 9)
        #expect(shortcuts == AppSection.sidebarGroups.flatMap(\.sections))
        #expect(shortcuts.first == .overview)
        #expect(Set(shortcuts) == Set(AppSection.allCases))
    }

    @Test("Command Palette führt Sektionen und Prüfliste mit aktuellem Status")
    func paletteListsSectionsAndReviewQueue() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let model = CommandPaletteModel(dependencies: dependencies, privacyState: PrivacyPresentationState())
        let entries = model.navigationEntries(reviewCount: 4)
        let titles = Set(entries.map(\.title))
        #expect(Set(AppSection.allCases.map(\.title)).isSubset(of: titles))
        #expect(titles.contains("Prüfliste"))
        #expect(entries.contains { $0.kind == .settings && $0.title == "Einstellungen" })
        #expect(!titles.contains("Import"))
        let queueEntry = try #require(entries.first { $0.kind == .reviewQueue })
        #expect(queueEntry.subtitle == "4 zu prüfen")
    }
}
