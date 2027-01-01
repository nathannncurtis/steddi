import SwiftUI
import Testing
import UIKit
@testable import Steddi

@Suite("Panels follow the theme", .serialized)
@MainActor
struct GlassRefreshTests {
    private final class Seen {
        var revisions: [Int] = []
    }

    private struct Probe: View {
        let seen: Seen
        @Environment(\.glassRevision) private var revision

        var body: some View {
            let _ = seen.revisions.append(revision)
            Color.clear
        }
    }

    private func settle(until done: () -> Bool) async throws {
        for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test("The panels behind the words are drawn again when light and dark flip or a theme is picked")
    func redraws() async throws {
        #expect(GlassRefresh.triggers.contains(.steddiThemeModeChanged))

        let seen = Seen()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        window.rootViewController = UIHostingController(rootView: Probe(seen: seen).refreshesGlass())
        window.isHidden = false
        window.layoutIfNeeded()
        try await settle { !seen.revisions.isEmpty }

        for trigger in GlassRefresh.triggers {
            let before = try #require(seen.revisions.last)
            NotificationCenter.default.post(name: trigger, object: nil)
            try await settle { seen.revisions.last != before }
            #expect(seen.revisions.last != before, "\(trigger.rawValue)")
        }
    }
}
