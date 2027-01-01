import CarPlay
import MapKit
import ObjectiveC
import Testing
import UIKit
@testable import Steddi

/// Draws Steddi's drive with the code CarPlay itself uses for its cards, which ships with the simulator.
@MainActor
final class CarPlayCardHost: NSObject {
    let controller: UIViewController
    let window: UIWindow
    private let relay: CardRelay

    init?(template: CPMapTemplate, size: CGSize = CGSize(width: 775, height: 291)) {
        dlopen("/System/Library/PrivateFrameworks/CarPlaySupport.framework/CarPlaySupport", RTLD_NOW)
        guard let type = NSClassFromString("CPSMapTemplateViewController") else { return nil }
        let start = NSSelectorFromString("initWithMapTemplate:templateDelegate:safeAreaDelegate:destinationSharingDelegate:applicationStateMonitor:templateEnvironment:")
        guard let code = class_getMethodImplementation(type, start) else { return nil }
        typealias Start = @convention(c) (AnyObject, Selector, AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> Unmanaged<AnyObject>?
        guard let blank = (type as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
              let made = unsafeBitCast(code, to: Start.self)(blank, start, template, nil, nil, nil, nil, nil)?.takeUnretainedValue(),
              let controller = made as? UIViewController else { return nil }
        self.controller = controller
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
        } else {
            print("CARDS no window scene")
            window = UIWindow(frame: CGRect(origin: .zero, size: size))
        }
        window.traitOverrides.userInterfaceIdiom = .carPlay
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        relay = CardRelay(controller)
        super.init()
        _ = template.perform(NSSelectorFromString("connectTemplateProvider:"), with: relay)
        _ = template.perform(NSSelectorFromString("setNavigationSessionProvider:"), with: relay)
    }

    func value(_ key: String) -> Any? { Self.value(key, of: controller) }

    static func value(_ key: String, of object: NSObject?) -> Any? {
        guard let object else { return nil }
        guard object.responds(to: NSSelectorFromString(key)) else { return "no \(key)" }
        return object.value(forKey: key)
    }

    func tree(_ name: String) {
        let text = Self.value("recursiveDescription", of: window) as? String ?? "none"
        keep(Data(text.utf8), as: name + ".txt")
    }

    private func keep(_ data: Data?, as file: String) {
        let path = "/tmp/cards/" + file
        do {
            try FileManager.default.createDirectory(atPath: "/tmp/cards", withIntermediateDirectories: true)
            guard let data else { return print("CARDS no picture for \(path)") }
            try data.write(to: URL(fileURLWithPath: path))
            print("CARDS wrote \(path) \(data.count)")
        } catch {
            print("CARDS could not write \(path): \(error)")
        }
    }

    func settle(_ seconds: Double = 1.5) async {
        try? await Task.sleep(for: .seconds(seconds))
        window.layoutIfNeeded()
    }

    func picture(_ name: String) {
        var didDraw = false
        let drawn = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in
            didDraw = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        print("CARDS drew \(name): \(didDraw)")
        keep(drawn.pngData(), as: name + ".png")
        tree(name)
    }

    var summary: String {
        let card = value("navigationCardViewController") as? UIViewController
        var parts: [String] = ["CARDS"]
        func add(_ name: String, _ found: Any?) {
            let text: String = found.map { String(describing: $0) } ?? "none"
            parts.append(name + "=" + text)
        }
        func frame(_ found: Any?) -> String? {
            guard let view = found as? UIView else { return nil }
            return NSCoder.string(for: view.frame)
        }
        add("etaHidden", value("etaViewHidden"))
        add("etaBy", value("etaViewHiddenRequesters"))
        add("eta", frame(value("navigationETAView")))
        add("turnHidden", Self.value("navigationCardHidden", of: card))
        add("turnBy", Self.value("navigationCardHiddenRequesters", of: card))
        add("turnView", frame(card?.view))
        add("now", frame(Self.value("currentManeuversCardView", of: card)))
        add("paused", frame(Self.value("currentPausedCardView", of: card)))
        add("safe", NSCoder.string(for: controller.view.safeAreaInsets))
        return parts.joined(separator: " ")
    }
}

/// Stands where the connection to the car's process stands: what crosses it is archived, as it is for real.
final class CardRelay: NSObject, @unchecked Sendable {
    private let target: NSObject
    nonisolated(unsafe) static var failure: String?

    init(_ target: NSObject) { self.target = target }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || target.responds(to: selector)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? { target }

    private func code<T>(_ name: String, as type: T.Type) -> (T, Selector)? {
        let selector = NSSelectorFromString(name)
        return class_getMethodImplementation(object_getClass(target), selector).map { (unsafeBitCast($0, to: type), selector) }
    }

    @objc(hostStartNavigationSessionForTrip:sendsNavigationMetadata:supportsRouteSharing:reply:)
    func start(_ trip: AnyObject, sends: Bool, shares: Bool, reply: AnyObject) {
        typealias Call = @convention(c) (AnyObject, Selector, AnyObject, Bool, Bool, AnyObject) -> Void
        guard let (call, selector) = code("hostStartNavigationSessionForTrip:sendsNavigationMetadata:supportsRouteSharing:reply:", as: Call.self),
              let kept = reply.copy() as AnyObject? else { return }
        nonisolated(unsafe) let (one, two) = (trip, kept)
        let target = self.target
        DispatchQueue.global().async { call(target, selector, one, sends, shares, two) }
    }

    @objc(hostUpdateTravelEstimates:forTripIdentifier:)
    func update(_ estimates: CPTravelEstimates, trip: NSUUID) {
        typealias Call = @convention(c) (AnyObject, Selector, AnyObject, AnyObject) -> Void
        guard let (call, selector) = code("hostUpdateTravelEstimates:forTripIdentifier:", as: Call.self) else { return }
        do {
            let data = try NSKeyedArchiver.archivedData(withRootObject: estimates, requiringSecureCoding: true)
            guard let read = try NSKeyedUnarchiver.unarchivedObject(ofClass: CPTravelEstimates.self, from: data) else { return }
            call(target, selector, read, trip)
        } catch {
            Self.failure = "\(error)"
            print("CARDS lost on the way: \(error)")
        }
    }
}

@Suite(.serialized)
@MainActor
struct CarPlayCardsTests {
    private let near = CLLocationCoordinate2D(latitude: 38.8893, longitude: -77.0502)
    private let far = CLLocationCoordinate2D(latitude: 38.8899, longitude: -77.0091)

    private func estimate(_ meters: Double, _ seconds: Double, trip: Bool = false) -> CarPlayEstimate {
        CarPlayEstimate(meters: meters, seconds: seconds, unit: .miles, now: Date(), isTrip: trip)
    }

    private func speed(_ mph: Double, _ level: SpeedWarning.Level = .none) -> CarPlaySpeed {
        CarPlaySpeed(mph: mph, limitMph: 55, isEstimated: false, level: level, unit: .miles)
    }

    private func turn(_ id: Int, _ text: String) -> CarPlayManeuver {
        CarPlayManeuver(id: id, instructions: [text], symbol: "arrow.turn.up.right", leadMeters: 900, leadSeconds: 60)
    }

    private func drive(_ name: String, speed: CarPlaySpeed?, pausedFirst: Bool = false) async throws -> String {
        let interface = (CPInterfaceController.self as NSObject.Type).init() as! CPInterfaceController
        let screen = CarPlayScreen(interfaceController: interface, map: CarPlayMapController())
        let host = try #require(CarPlayCardHost(template: screen.mapTemplate))
        await host.settle(0.5)
        screen.showIdle()
        screen.beginTrip(to: "Library", destination: far, route: [near, far])
        screen.setManeuvers([turn(1, "Turn right onto Maple Avenue"), turn(2, "Turn left onto Oak Street")])
        screen.updateManeuver(id: 1, estimate(900, 60))
        screen.updateTrip(estimate(20_000, 1500, trip: true), speed: speed)
        if pausedFirst { screen.pause(.rerouting) }
        await host.settle(3)
        host.picture(name + "-1")
        print("\(name) first \(host.summary)")
        for step in 1...4 {
            let moved = Double(step)
            var now = speed
            if speed != nil { now = self.speed(50 + moved * 5, step > 2 ? SpeedWarning.Level.over : .none) }
            screen.updateTrip(estimate(20_000 - moved * 200, 1500, trip: true), speed: now)
            await host.settle(0.5)
        }
        host.picture(name + "-2")
        let last = host.summary
        print("\(name) last \(last)")
        if pausedFirst {
            screen.resume([turn(3, "Turn right onto Elm Street")], maneuver: estimate(500, 30), trip: estimate(19_000, 1400, trip: true), speed: speed)
            await host.settle(3)
            host.picture(name + "-3")
            print("\(name) resumed \(host.summary)")
        }
        return last
    }

    @Test func plain() async throws { _ = try await drive("plain", speed: nil) }
    @Test func withSpeed() async throws { _ = try await drive("speed", speed: speed(45)) }
    @Test func withRedSpeed() async throws { _ = try await drive("red", speed: speed(80, .wellOver)) }

    @Test func everythingSentToTheCarArrives() throws {
        func cross<T: NSObject & NSSecureCoding>(_ item: T) throws -> T? {
            let data = try NSKeyedArchiver.archivedData(withRootObject: item, requiringSecureCoding: true)
            return try NSKeyedUnarchiver.unarchivedObject(ofClass: T.self, from: data)
        }
        let trip = CarPlayScreen.trip(to: "Library", at: far, choices: [CPRouteChoice(
            summaryVariants: ["Library"], additionalInformationVariants: [], selectionSummaryVariants: ["Library"]
        )])
        #expect(try cross(trip) != nil)
        let item = CarPlayScreen.maneuver(turn(1, "Turn right onto Maple Avenue"))
        #expect(try cross(item)?.instructionVariants == item.instructionVariants)
        for level in [SpeedWarning.Level.none, .over, .wellOver] {
            #expect(try cross(CarPlayScreen.estimates(estimate(900, 60), speed: speed(60, level))) != nil)
        }
        print("CARDS round trip done")
    }
    @Test func paused() async throws { _ = try await drive("paused", speed: speed(52), pausedFirst: true) }

    private func begin() async throws -> (CarPlayScreen, CarPlayCardHost) {
        let interface = (CPInterfaceController.self as NSObject.Type).init() as! CPInterfaceController
        let screen = CarPlayScreen(interfaceController: interface, map: CarPlayMapController())
        let host = try #require(CarPlayCardHost(template: screen.mapTemplate))
        await host.settle(0.5)
        screen.showIdle()
        screen.beginTrip(to: "Library", destination: far, route: [near, far])
        return (screen, host)
    }

    private func guide(_ screen: CarPlayScreen) {
        screen.setManeuvers([turn(1, "Turn right onto Maple Avenue")])
        screen.updateManeuver(id: 1, estimate(900, 60))
        screen.updateTrip(estimate(20_000, 1500, trip: true), speed: speed(0))
    }

    @Test func noTurnsYet() async throws {
        let (screen, host) = try await begin()
        screen.updateTrip(estimate(20_000, 1500, trip: true), speed: speed(0))
        await host.settle(3)
        host.picture("no-turns")
        print("no-turns \(host.summary)")
    }

    @Test func secondTripOnTheSameScreen() async throws {
        let (screen, host) = try await begin()
        guide(screen)
        await host.settle(2)
        screen.finishTrip()
        screen.beginTrip(to: "Museum", destination: near, route: [far, near])
        guide(screen)
        await host.settle(3)
        host.picture("second")
        print("second \(host.summary)")
    }

    private func pauseAndResume(_ name: String, _ reason: CarPlayPause) async throws {
        let (screen, host) = try await begin()
        guide(screen)
        screen.pause(reason)
        await host.settle(3)
        host.picture(name + "-held")
        print("\(name) held \(host.summary)")
        screen.resume([turn(3, "Turn right onto Elm Street")], maneuver: estimate(500, 30), trip: estimate(19_000, 1400, trip: true), speed: speed(20))
        await host.settle(3)
        host.picture(name + "-resumed")
        print("\(name) resumed \(host.summary)")
    }

    @Test func loadingThenOn() async throws { try await pauseAndResume("loading", .loadingLeg("Museum")) }
    @Test func offRouteThenOn() async throws { try await pauseAndResume("offroute", .offRoute) }
    @Test func lostThenOn() async throws { try await pauseAndResume("lost", .noPosition(LocationProblem.approximate)) }
}
