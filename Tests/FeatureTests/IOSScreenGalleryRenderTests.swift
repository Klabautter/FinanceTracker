#if DEBUG && os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit

@testable import FinanceTracker

/// Offscreen-Galerie der iOS-Screens auf iPhone-Größe (393 × 852 pt).
/// Nur aktiv, wenn `TEST_RUNNER_IOS_GALLERY_DIR` gesetzt ist.
@MainActor
@Suite("IOSScreenGalleryRender", .serialized)
struct IOSScreenGalleryRenderTests {
    private var outputDirectory: URL? {
        let env = ProcessInfo.processInfo.environment
        return (env["TEST_RUNNER_IOS_GALLERY_DIR"] ?? env["IOS_GALLERY_DIR"]).map(URL.init(fileURLWithPath:))
    }

    @Test("Monatsverlauf und Tagesbuchungen auf iPhone-Breite")
    func rendersDaySelection() async throws {
        guard let outputDirectory else { return }
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let (dependencies, model, date) = try await selectedDayPreview()
        let defaults = try #require(UserDefaults(suiteName: "day-gallery-\(UUID().uuidString)"))
        let privacy = PrivacyPresentationState(defaults: defaults, forcedHidesAmounts: false)
        let size = CGSize(width: 393, height: 852)
        let overview = NavigationStack { DashboardView(dependencies: dependencies, model: model) }
        let sheet = DayBookingsSheet(date: date, model: model, dependencies: dependencies)
        try await render(NavigationStack { DashboardView(dependencies: dependencies) }, size: size, style: .light, privacy: privacy, to: outputDirectory.appendingPathComponent("overview.png"))
        try await render(NavigationStack { TransactionsView(dependencies: dependencies, pendingRoute: .constant(nil)) }, size: size, style: .light, privacy: privacy, to: outputDirectory.appendingPathComponent("transactions.png"))
        for hidden in [false, true] {
            privacy.hidesAmounts = hidden
            let style: UIUserInterfaceStyle = hidden ? .dark : .light
            let suffix = hidden ? "-hidden" : ""
            try await render(overview, size: size, style: style, privacy: privacy, to: outputDirectory.appendingPathComponent("day\(suffix).png"))
            try await render(sheet, size: size, style: style, privacy: privacy, to: outputDirectory.appendingPathComponent("bookings\(suffix).png"))
        }
    }

    @Test("Alle iOS-Hauptbereiche rendern auf iPhone-Breite")
    func rendersIOSGallery() async throws {
        guard let outputDirectory else { return }
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let dependencies = PreviewDependencies.dependencies()
        let capture = CaptureWalletPayment(dependencies: dependencies)
        for (card, merchant, body) in [
            ("Beispielkarte", "Bistro Nord. Musterstadt, Musterstadt", "12,30 €"),
            ("Beispielkarte", "Spar Gourmet", "Zahlung über 5,00 € abgelehnt"),
            ("Girokonto", "Spar Gourmet", "4,50 €"),
        ] {
            _ = try? await capture.execute(.init(notificationText: body, merchant: merchant, cardName: card))
        }
        let privacy = PrivacyPresentationState(defaults: UserDefaults(suiteName: "ios-gallery-\(UUID().uuidString)") ?? .standard)
        let size = CGSize(width: 393, height: 852)

        let screens: [(String, AnyView)] = [
            ("01-overview", AnyView(NavigationStack { DashboardView(dependencies: dependencies) })),
            ("02-transactions", AnyView(NavigationStack { TransactionsView(dependencies: dependencies, pendingRoute: .constant(nil)) })),
            ("03-analytics", AnyView(NavigationStack { AnalyticsView(dependencies: dependencies, pendingRoute: .constant(nil)) })),
            ("04-accounts", AnyView(NavigationStack { AccountsView(dependencies: dependencies, pendingRoute: .constant(nil)) })),
            ("05-budgets", AnyView(NavigationStack { BudgetsView(dependencies: dependencies) })),
            ("06-recurring", AnyView(NavigationStack { FixkostenView(dependencies: dependencies) })),
            ("07-pockets", AnyView(NavigationStack { PocketsView(dependencies: dependencies) })),
            ("08-categories", AnyView(NavigationStack { CategoriesView(dependencies: dependencies) })),
            ("09-settings", AnyView(NavigationStack { SettingsView(dependencies: dependencies) })),
            ("10-import", AnyView(NavigationStack { ImportView(dependencies: dependencies) })),
            ("12-wallet-capture", AnyView(NavigationStack { WalletCaptureView(dependencies: dependencies) })),
            ("11-bank-connect", AnyView(NavigationStack { BankConnectView(dependencies: dependencies, onDone: {}) })),
        ]

        for (name, view) in screens {
            try await render(view, size: size, style: .light, privacy: privacy, to: outputDirectory.appendingPathComponent("\(name).png"))
        }
        for (name, view) in screens where ["01-overview", "04-accounts", "09-settings"].contains(name) {
            try await render(view, size: size, style: .dark, privacy: privacy, to: outputDirectory.appendingPathComponent("\(name)-dark.png"))
        }
    }

    private func render<V: View>(
        _ view: V,
        size: CGSize,
        style: UIUserInterfaceStyle,
        privacy: PrivacyPresentationState,
        to url: URL
    ) async throws {
        let root = view
            .environment(privacy)
            .environment(ImportFileInbox())
        let controller = UIHostingController(rootView: root)
        controller.overrideUserInterfaceStyle = style

        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window: UIWindow
        if let scene {
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
        } else {
            window = UIWindow(frame: CGRect(origin: .zero, size: size))
        }
        window.overrideUserInterfaceStyle = style
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()

        // Asynchrone `.task`-Loads der Models abwarten.
        for _ in 0..<18 {
            try? await Task.sleep(for: .milliseconds(80))
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
        }

        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        window.isHidden = true
        window.rootViewController = nil

        if let data = image.pngData() {
            try data.write(to: url, options: .atomic)
        }
    }
}
#endif
