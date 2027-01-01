import CarPlay
import MapKit
import UIKit

let mode = ProcessInfo.processInfo.environment["MODE"] ?? "details"
func say(_ text: String) { NSLog("LOOK %@", text) }

final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ app: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        say("launched \(mode)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            say("screens \(UIScreen.screens.map { "\($0.bounds) \($0.traitCollection.userInterfaceIdiom.rawValue)" })")
            say("sessions \(app.openSessions.map { $0.role.rawValue })")
            let request = UISceneSessionActivationRequest(role: .carTemplateApplication)
            app.activateSceneSession(for: request) { say("activate failed \($0)") }
        }
        return true
    }
    func application(_ a: UIApplication, configurationForConnecting s: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        say("connecting \(s.role.rawValue)")
        let c = UISceneConfiguration(name: nil, sessionRole: s.role)
        if s.role == .carTemplateApplication {
            c.sceneClass = CPTemplateApplicationScene.self
            c.delegateClass = CarDelegate.self
        } else {
            c.delegateClass = PhoneDelegate.self
        }
        return c
    }
}

final class PhoneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo s: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        window = UIWindow(windowScene: scene)
        window?.rootViewController = UIViewController()
        window?.rootViewController?.view.backgroundColor = .systemTeal
        window?.makeKeyAndVisible()
    }
}

final class CarDelegate: UIResponder, CPTemplateApplicationSceneDelegate, CPMapTemplateDelegate {
    var controller: CPInterfaceController?
    var window: CPWindow?
    var template: CPMapTemplate?
    var session: CPNavigationSession?

    func templateApplicationScene(_ s: CPTemplateApplicationScene, didConnect c: CPInterfaceController, to w: CPWindow) {
        say("car connected \(w.bounds)")
        controller = c; window = w
        w.rootViewController = UIViewController()
        w.rootViewController?.view.backgroundColor = .darkGray
        let t = CPMapTemplate()
        t.mapDelegate = self
        t.guidanceBackgroundColor = UIColor(red: 0.17, green: 0.17, blue: 0.18, alpha: 1)
        t.hidesButtonsWithNavigationBar = false
        template = t
        c.setRootTemplate(t, animated: false) { ok, error in
            say("root \(ok) \(String(describing: error))")
            self.drive()
        }
    }

    func estimates(_ meters: Double, trip: Bool, speed: String) -> CPTravelEstimates {
        let d = Measurement(value: meters / 1609.34, unit: UnitLength.miles)
        if trip, mode != "plain" {
            let detail: CPRouteDetail
            switch mode {
            case "info": detail = CPRouteDetail(info: speed)
            case "fuel": detail = CPRouteDetail(symbolName: "fuelpump", value: speed)
            default: detail = CPRouteDetail(symbolName: "speedometer", value: speed)
            }
            return CPTravelEstimates(distanceRemaining: d, distanceRemainingToDisplay: d, timeRemaining: 1500, routeDetails: [detail])
        }
        return CPTravelEstimates(distanceRemaining: d, distanceRemainingToDisplay: d, timeRemaining: 1500)
    }

    func drive() {
        guard let template else { return }
        let end = MKMapItem(location: CLLocation(latitude: 40.0, longitude: -100.0), address: nil)
        end.name = "Library"
        let trip = CPTrip(origin: .forCurrentLocation(), destination: end, routeChoices: [
            CPRouteChoice(summaryVariants: ["Library"], additionalInformationVariants: [], selectionSummaryVariants: ["Library"]),
        ])
        let nav = template.startNavigationSession(for: trip)
        session = nav
        let turn = CPManeuver()
        turn.instructionVariants = ["Turn right onto Prairie Road"]
        turn.symbolImage = UIImage(systemName: "arrow.turn.up.right")
        turn.initialTravelEstimates = estimates(900, trip: false, speed: "")
        nav.add([turn])
        nav.upcomingManeuvers = [turn]
        nav.updateEstimates(estimates(900, trip: false, speed: ""), for: turn)
        template.update(estimates(20000, trip: true, speed: "62 mph · limit 65"), for: trip, with: .green)
        say("driving")
        for step in 1...40 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(step)) {
                if mode == "still" { return }
                template.update(self.estimates(20000 - Double(step) * 30, trip: true, speed: "\(60 + step % 7) mph · limit 65"), for: trip, with: .green)
                if step == 8 { say("safe \(self.window!.safeAreaInsets) buttons \(self.window!.mapButtonSafeAreaLayoutGuide.layoutFrame)") }
            }
        }
    }
}

UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDelegate.self))
