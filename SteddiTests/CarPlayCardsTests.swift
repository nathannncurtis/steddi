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
    private var line: CarLine?

    init?(template: CPMapTemplate, size: CGSize = CGSize(width: 775, height: 291), overWire: Bool = false) {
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
        if overWire {
            guard let line = CarLine(host: controller) else { return nil }
            self.line = line
            _ = template.perform(NSSelectorFromString("connectTemplateProvider:"), with: line.template)
            _ = template.perform(NSSelectorFromString("setNavigationSessionProvider:"), with: line.navigation)
            return
        }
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

    /// Nil when the turn card and the arrival card are both on the screen.
    var missing: String? {
        let card = value("navigationCardViewController") as? UIViewController
        func flag(_ key: String, _ object: NSObject?) -> Bool { Self.value(key, of: object) as? Bool ?? true }
        func onScreen(_ view: UIView?) -> Bool {
            guard let view, view.window != nil, view.bounds.width > 50, view.bounds.height > 20, view.alpha > 0.5 else { return false }
            return window.bounds.contains(view.convert(view.bounds, to: window))
        }
        var gone: [String] = []
        if flag("etaViewHidden", controller) || !onScreen(value("navigationETAView") as? UIView) { gone.append("arrival card") }
        let turns = Self.value("currentManeuversCardView", of: card) as? UIView
        let held = Self.value("currentPausedCardView", of: card) as? UIView
        if flag("navigationCardHidden", card) || !(onScreen(turns) || onScreen(held)) { gone.append("turn card") }
        return gone.isEmpty ? nil : gone.joined(separator: " and ") + " missing: " + summary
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

/// The same kind of connection, with the same lists of allowed classes, as between the app and the car's process.
final class CarLine: NSObject, NSXPCListenerDelegate {
    private let listener = NSXPCListener.anonymous()
    private let host: NSObject
    private var connections: [NSXPCConnection] = []
    private var pending: [NSXPCInterface] = []
    private(set) var template: AnyObject = NSNull()
    private(set) var navigation: AnyObject = NSNull()

    init?(host: NSObject) {
        self.host = host
        super.init()
        guard let top = (CPInterfaceController.self as AnyObject)
            .perform(NSSelectorFromString("_templateProvidingInterface"))?.takeUnretainedValue() as? NSXPCInterface
        else { print("CARDS no interface"); return nil }
        guard let map = Self.find("hostUpdateTravelEstimates:forTripIdentifier:", in: top),
              let session = Self.find("hostStartNavigationSessionForTrip:sendsNavigationMetadata:supportsRouteSharing:reply:", in: top)
        else { print("CARDS no map interface"); return nil }
        print("CARDS wire \(NSStringFromProtocol(map.protocol)) \(NSStringFromProtocol(session.protocol))")
        listener.delegate = self
        listener.resume()
        template = connect(map, "template")
        navigation = connect(session, "navigation")
    }

    private func connect(_ interface: NSXPCInterface, _ name: String) -> AnyObject {
        pending.append(interface)
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = interface
        connection.interruptionHandler = { print("CARDS line \(name) interrupted") }
        connection.invalidationHandler = { print("CARDS line \(name) invalid") }
        connection.resume()
        connections.append(connection)
        return connection.remoteObjectProxyWithErrorHandler { print("CARDS line \(name) error \($0)") } as AnyObject
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard !pending.isEmpty else { return false }
        connection.exportedInterface = pending.removeFirst()
        connection.exportedObject = host
        connection.invalidationHandler = { print("CARDS host end invalid") }
        connection.resume()
        return true
    }

    private static func selectors(_ found: Protocol) -> [Selector] {
        var all: [Selector] = []
        for required in [true, false] {
            var count: UInt32 = 0
            guard let list = protocol_copyMethodDescriptionList(found, required, true, &count) else { continue }
            all += (0..<Int(count)).compactMap { list[$0].name }
            free(list)
        }
        var count: UInt32 = 0
        if let parents = protocol_copyProtocolList(found, &count) {
            for index in 0..<Int(count) where NSStringFromProtocol(parents[index]) != "NSObject" { all += selectors(parents[index]) }
        }
        return all
    }

    private static func find(_ name: String, in interface: NSXPCInterface, depth: Int = 0) -> NSXPCInterface? {
        let names = selectors(interface.protocol)
        if names.contains(NSSelectorFromString(name)) { return interface }
        guard depth < 4 else { return nil }
        for selector in names {
            for (reply, last) in [(true, 2), (false, 4)] {
                for index in 0..<last {
                    var nested: NSXPCInterface?
                    _ = Catching { nested = interface.forSelector(selector, argumentIndex: index, ofReply: reply) }
                    guard let inner = nested,
                          let found = find(name, in: inner, depth: depth + 1) else { continue }
                    print("CARDS \(name.prefix(28)) by \(selector) \(index) \(reply)")
                    return found
                }
            }
        }
        return nil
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

    @available(iOS 27.0, *)
    private func panel(_ name: String, _ sections: [CPMapPanelSection]) async throws {
        let (screen, host) = try await begin(overWire: true)
        guide(screen)
        await host.settle(2)
        let panel = CPMapPanel(title: nil, sections: sections, buttonConfiguration: nil)
        panel.showsCloseButton = false
        screen.mapTemplate.showPanel(panel) { done, error in print("CARDS panel \(name) \(done) \(String(describing: error))") }
        await host.settle(3)
        host.picture(name)
        print("\(name) \(host.summary)")
    }

    @Test func panelArrival() async throws {
        guard #available(iOS 27.0, *) else { return }
        let sent = CarPlayScreen.estimates(estimate(20_000, 1500, trip: true), speed: speed(45))
        try await panel("panel-arrival", [CPMapPanelSection(title: nil, items: [CPMapPanelItem(travelEstimates: sent, handler: nil)])])
    }

    @Test func panelArrivalAndSpeed() async throws {
        guard #available(iOS 27.0, *) else { return }
        let sent = CarPlayScreen.estimates(estimate(20_000, 1500, trip: true), speed: nil)
        try await panel("panel-both", [CPMapPanelSection(title: nil, items: [
            CPMapPanelItem(travelEstimates: sent, handler: nil),
            CPMapPanelItem(routeDetails: [CPRouteDetail(symbolName: "speedometer", value: "45 mph")], handler: nil),
        ])])
    }

    @Test func panelSpeed() async throws {
        guard #available(iOS 27.0, *) else { return }
        try await panel("panel-speed", [CPMapPanelSection(title: nil, items: [
            CPMapPanelItem(routeDetails: [CPRouteDetail(symbolName: "speedometer", value: "45 mph")], handler: nil),
        ])])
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

    private func begin(overWire: Bool = false) async throws -> (CarPlayScreen, CarPlayCardHost) {
        let interface = (CPInterfaceController.self as NSObject.Type).init() as! CPInterfaceController
        let screen = CarPlayScreen(interfaceController: interface, map: CarPlayMapController())
        let host = try #require(CarPlayCardHost(template: screen.mapTemplate, overWire: overWire))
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

    private func wire(_ name: String, _ speed: CarPlaySpeed?) async throws {
        let interface = (CPInterfaceController.self as NSObject.Type).init() as! CPInterfaceController
        let screen = CarPlayScreen(interfaceController: interface, map: CarPlayMapController())
        let host = try #require(CarPlayCardHost(template: screen.mapTemplate, overWire: true))
        await host.settle(0.5)
        screen.showIdle()
        screen.beginTrip(to: "Library", destination: far, route: [near, far])
        screen.setManeuvers([turn(1, "Turn right onto Maple Avenue"), turn(2, "Turn left onto Oak Street")])
        screen.updateManeuver(id: 1, estimate(900, 60))
        screen.updateTrip(estimate(20_000, 1500, trip: true), speed: speed)
        await host.settle(3)
        host.picture(name)
        print("\(name) \(host.summary)")
        screen.updateTrip(estimate(10_000, 700, trip: true), speed: speed)
        await host.settle(2)
        host.picture(name + "-later")
        print("\(name) later \(host.summary)")
        #expect(host.missing == nil)
    }

    @Test func wirePlain() async throws { try await wire("wire-plain", nil) }
    @Test func wireSpeed() async throws { try await wire("wire-speed", speed(45)) }
    @Test func wireRed() async throws { try await wire("wire-red", speed(80, .wellOver)) }

    private func pauseAndResume(_ name: String, _ reason: CarPlayPause) async throws {
        let (screen, host) = try await begin(overWire: true)
        guide(screen)
        screen.pause(reason)
        await host.settle(3)
        host.picture(name + "-held")
        #expect(host.missing == nil)
        print("\(name) held \(host.summary)")
        screen.resume([turn(3, "Turn right onto Elm Street")], maneuver: estimate(500, 30), trip: estimate(19_000, 1400, trip: true), speed: speed(20))
        await host.settle(3)
        host.picture(name + "-resumed")
        #expect(host.missing == nil)
        print("\(name) resumed \(host.summary)")
    }

    @Test func loadingThenOn() async throws { try await pauseAndResume("loading", .loadingLeg("Museum")) }
    @Test func offRouteThenOn() async throws { try await pauseAndResume("offroute", .offRoute) }
    @Test func lostThenOn() async throws { try await pauseAndResume("lost", .noPosition(LocationProblem.approximate)) }

    /// A whole drive through the same objects as in the car: session, guidance, coordinator, screen and connection.
    private func realDrive(_ name: String, connectsLate: Bool = false, lostAtFirst: Bool = false) async throws {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: 10_000)
        let interface = (CPInterfaceController.self as NSObject.Type).init() as! CPInterfaceController
        let screen = CarPlayScreen(interfaceController: interface, map: CarPlayMapController())
        let host = try #require(CarPlayCardHost(template: screen.mapTemplate, overWire: true))
        await host.settle(0.5)
        var isLost = lostAtFirst
        let clock = h.clock
        let car = CarPlayDriveCoordinator(
            session: h.session, mirror: h.mirror, surface: screen, locationProblem: { isLost ? .approximate : nil },
            unit: { .miles }, now: { clock.now }, sleep: { _ in }
        )
        if !connectsLate { car.start() }
        h.placeFreshFix()
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        h.drive(from: 0, to: 60)
        if connectsLate { car.start() }
        car.refresh()
        await host.settle(2)
        host.picture(name + "-start")
        print("\(name) start \(host.summary)")
        #expect(host.missing == nil)
        isLost = false
        var east = 65.0
        for step in 1...40 {
            h.drive(from: east, to: east + 5, speed: 10 + Double(step % 12))
            east += 20
            car.refresh()
            await host.settle(0.1)
        }
        await host.settle(2)
        host.picture(name + "-driving")
        print("\(name) driving \(host.summary)")
        #expect(host.missing == nil)
        car.stop()
        await host.settle(1)
    }

    @Test func carConnectedFirst() async throws { try await realDrive("real-first") }
    @Test func carConnectedLate() async throws { try await realDrive("real-late", connectsLate: true) }
    @Test func startedWithoutPosition() async throws { try await realDrive("real-lost", lostAtFirst: true) }
}
