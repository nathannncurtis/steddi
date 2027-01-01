import Testing
import Foundation
import SwiftUI
import UIKit
@testable import Steddi

@Suite("Platform compliance")
@MainActor
struct ComplianceTests {
    private let app = Bundle(for: AppDelegate.self)
    private let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()

    private func manifest(in bundle: Bundle) throws -> [String: Any] {
        let url = try #require(bundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        return try #require(plist as? [String: Any])
    }

    @Test("The app and both extensions carry a valid privacy manifest")
    func privacyManifests() throws {
        let plugIns = try #require(app.builtInPlugInsURL)
        let extensions = try FileManager.default
            .contentsOfDirectory(at: plugIns, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "appex" }
            .compactMap { Bundle(url: $0) }
        #expect(extensions.count == 2)

        for bundle in [app] + extensions {
            let plist = try manifest(in: bundle)
            #expect(plist["NSPrivacyTracking"] as? Bool == false)
            let apis = try #require(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
            #expect(apis.first?["NSPrivacyAccessedAPITypeReasons"] as? [String] == ["CA92.1", "1C8F.1"])
        }
    }

    @Test("The built Info.plist has every key the app relies on")
    func infoPlist() throws {
        let info = try #require(app.infoDictionary)
        let scenes = try #require(info["UIApplicationSceneManifest"] as? [String: Any])
        #expect(scenes["CPSupportsDashboardNavigationScene"] as? Bool == true)

        let precise = info["NSLocationTemporaryUsageDescriptionDictionary"] as? [String: String]
        #expect(precise?[LocationService.temporaryAccuracyPurposeKey]?.isEmpty == false)
        #expect(info["NSLocationWhenInUseUsageDescription"] is String)
        #expect(info["NSAppleMusicUsageDescription"] is String)
        #expect(info["NSLocationAlwaysAndWhenInUseUsageDescription"] == nil)
    }

    @Test("The privacy policy names every host in the app")
    func policyNamesEveryHost() throws {
        let policy = try String(contentsOf: repo.appendingPathComponent("docs/PRIVACY_POLICY.md"), encoding: .utf8)
        let files = try #require(FileManager.default.enumerator(
            at: repo.appendingPathComponent("Steddi"), includingPropertiesForKeys: nil
        ))
        var hosts: Set<String> = []
        for case let file as URL in files where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            for match in source.matches(of: #/https://([A-Za-z0-9.\-]+)/#) {
                hosts.insert(String(match.1))
            }
        }
        #expect(hosts.contains("router.project-osrm.org"))
        for host in hosts {
            #expect(policy.contains(host), "\(host) is not in the privacy policy")
        }
    }

    @Test("The extensions use the app's accent colors")
    func accentsMatch() throws {
        #expect(SharedAccent.hues.count == SteddiTheme.AccentOption.allCases.count)
        for option in SteddiTheme.AccentOption.allCases {
            let hue = try #require(SharedAccent.hues[option.rawValue])
            #expect([hue.red, hue.green, hue.blue] == [option.rgb.r, option.rgb.g, option.rgb.b])
        }
    }

    @Test("The widget and the Lock Screen card sit on the app's own dark")
    func backgroundsMatch() {
        let shade = SharedAccent.backgroundShade
        #expect(RGBColor(shade.red, shade.green, shade.blue) == ThemePalette.dark.surfacePrimary)
    }

    @Test("Text on cards grows with Larger Text")
    func cardTextGrows() {
        var fonts: [Font] = []
        for size in [UIContentSizeCategory.large, .extraExtraLarge] {
            UITraitCollection(preferredContentSizeCategory: size).performAsCurrent {
                fonts.append(SteddiTheme.text(12, .medium))
            }
        }
        #expect(fonts[0] == Font.system(size: 12, weight: .medium, design: .default))
        #expect(fonts[0] != fonts[1])
    }

    @Test("Opening the phone app refreshes the widget through the scene")
    func sceneHandlesActivation() {
        #expect(PhoneSceneDelegate().responds(to: #selector(UISceneDelegate.sceneDidBecomeActive(_:))))
    }

    @Test("Once the app has made the offer, the notification goes, waiting or already on the Lock Screen")
    func routePromptIsRemoved() {
        final class Center: NotificationRemoving {
            var pending: [String] = []
            var delivered: [String] = []
            func removePendingNotificationRequests(withIdentifiers identifiers: [String]) { pending += identifiers }
            func removeDeliveredNotifications(withIdentifiers identifiers: [String]) { delivered += identifiers }
        }
        let center = Center()
        ArrivalNotificationService.shared.cancelPending(in: center)
        #expect(center.pending == [ArrivalNotificationService.notificationIdentifier])
        #expect(center.delivered == [ArrivalNotificationService.notificationIdentifier])
    }

    @Test("Arriving posts a notification only where the driver has already said yes")
    func arrivingNeverAsks() {
        #expect(!ArrivalNotificationService.mayPost(.notDetermined))
        #expect(!ArrivalNotificationService.mayPost(.denied))
        #expect(ArrivalNotificationService.mayPost(.authorized))
    }

    @Test("The save-route notification carries the drive it is about")
    func routePromptCarriesDrive() throws {
        let id = UUID()
        let content = ArrivalNotificationService.promptContent(destinationName: "Office", driveRecordID: id)
        #expect(content.body == "Steddi can guide you the same way to Office next time.")
        #expect(ArrivalNotificationService.driveRecordID(from: content.userInfo) == id)

        let suite = "steddi.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        PendingRouteSaveStore(defaults: defaults).request(driveRecordID: id)

        let afterRelaunch = PendingRouteSaveStore(defaults: defaults)
        #expect(afterRelaunch.consume() == id)
        #expect(afterRelaunch.consume() == nil)
        #expect(PendingRouteSaveStore(defaults: defaults).consume() == nil)
    }
}
