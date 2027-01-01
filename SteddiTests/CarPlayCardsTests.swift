import CarPlay
import ObjectiveC
import Testing
import UIKit
@testable import Steddi

/// Steddi's screen on one side and, on the other, the code the car's process uses, which ships with the simulator.
@MainActor
private final class TestCar {
    let interface: CPInterfaceController
    let screen: CarPlayScreen
    private let instance: NSObject
    private let window: UIWindow
    private var undoEntitlements: (() -> Void)?

    init(takesDestinations: Bool = false, report: CarPlayReport? = nil) throws {
        // CarPlay's own start also makes the list of templates it knows; a plain init leaves that out.
        let space = (CPInterfaceController.self as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue()
        interface = try #require(space?.perform(NSSelectorFromString("_init"))?.takeUnretainedValue() as? CPInterfaceController)
        let report = report ?? CarPlayReport(folder: .temporaryDirectory.appending(path: UUID().uuidString))
        screen = CarPlayScreen(interfaceController: interface, map: CarPlayMapController(), report: report)
        try #require(dlopen("/System/Library/PrivateFrameworks/CarPlaySupport.framework/CarPlaySupport", RTLD_NOW) != nil)
        let type = try Self.instanceType() as AnyObject
        let blank = try #require(type.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue())
        let made = blank.perform(NSSelectorFromString("initWithBundleIdentifier:"), with: Bundle.main.bundleIdentifier)
        instance = try #require(made?.takeUnretainedValue() as? NSObject)
        objc_setAssociatedObject(instance, Self.takesDestinationsKey, takesDestinations, .OBJC_ASSOCIATION_RETAIN)
        objc_setAssociatedObject(instance, Self.rootKey, screen.mapTemplate.value(forKey: "identifier"), .OBJC_ASSOCIATION_RETAIN)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 775, height: 291)
        window.traitOverrides.userInterfaceIdiom = .carPlay
        window.rootViewController = try #require(instance.value(forKey: "overlayViewController") as? UIViewController)
        window.isHidden = false
        window.layoutIfNeeded()
    }

    func plugIn(then start: @escaping @MainActor () -> Void = {}) async throws {
        undoEntitlements = Self.answerEntitlements()
        let listener = try #require(instance.value(forKey: "interfaceControllerListener") as? NSXPCListener)
        _ = interface.perform(NSSelectorFromString("_connectToListenerEndpoint:"), with: listener.endpoint)
        var isSet: Bool?
        interface.setRootTemplate(screen.mapTemplate, animated: false) { done, _ in
            isSet = done
            if done { start() }
        }
        await wait { isSet != nil }
        try #require(isSet == true, "the car never took the map")
    }

    /// What the car's side does when it meets an error: it lets go of the connection and keeps Steddi running.
    func loseCarPlay() {
        (instance.value(forKey: "interfaceControllerConnection") as? NSXPCConnection)?.invalidate()
    }

    func unplug() {
        screen.close()
        (interface.value(forKey: "connection") as? NSXPCConnection)?.invalidate()
        _ = instance.perform(NSSelectorFromString("invalidate"))
        window.isHidden = true
        window.rootViewController = nil
        window.windowScene = nil
        undoEntitlements?()
        undoEntitlements = nil
    }

    /// Ten seconds at most.
    func wait(until isDone: () -> Bool) async {
        for _ in 0..<100 where !isDone() {
            try? await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()
        }
    }

    func expectCards(_ moment: String, _ location: SourceLocation = #_sourceLocation) async {
        try? await Task.sleep(for: .seconds(1))
        await wait { missing.isEmpty }
        #expect(missing.isEmpty, "\(moment): no \(missing.joined(separator: " and no "))", sourceLocation: location)
    }

    var arrival: CPTravelEstimates? {
        let card = Self.value("navigationETAView", of: map) as? NSObject
        let text = Self.value("routeEstimatesView", of: card) as? NSObject
        return Self.value("currentTravelEstimates", of: text) as? CPTravelEstimates
    }

    private var missing: [String] {
        let turn = Self.value("navigationCardViewController", of: map) as? NSObject
        var gone: [String] = []
        if isHidden("etaViewHidden", map) || !isOnScreen("navigationETAView", map) { gone.append("arrival card") }
        let hasTurn = isOnScreen("currentManeuversCardView", turn) || isOnScreen("currentPausedCardView", turn)
        if isHidden("navigationCardHidden", turn) || !hasTurn { gone.append("turn card") }
        return gone
    }

    private var map: NSObject? {
        let all = instance.value(forKey: "identifierToViewControllerDictionary") as? [AnyHashable: NSObject]
        return (screen.mapTemplate.value(forKey: "identifier") as? AnyHashable).flatMap { all?[$0] }
    }

    private func isHidden(_ key: String, _ owner: NSObject?) -> Bool { Self.value(key, of: owner) as? Bool ?? true }

    private func isOnScreen(_ key: String, _ owner: NSObject?) -> Bool {
        guard let view = Self.value(key, of: owner) as? UIView, view.window === window,
              view.bounds.width > 50, view.bounds.height > 20, view.alpha > 0.5 else { return false }
        return window.bounds.contains(view.convert(view.bounds, to: window))
    }

    private static func value(_ key: String, of object: NSObject?) -> Any? {
        guard let object, object.responds(to: NSSelectorFromString(key)) else { return nil }
        return object.value(forKey: key)
    }

    private nonisolated static let rootKey = UnsafeRawPointer(UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))
    private nonisolated static let takesDestinationsKey = UnsafeRawPointer(UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))

    /// A subclass, so that nothing is added to CarPlay's own class.
    private static func instanceType() throws -> AnyClass {
        let name = "SteddiTestsCarInstance"
        if let known = NSClassFromString(name) { return known }
        let parent: AnyClass = try #require(NSClassFromString("CPSTemplateInstance"))
        let type: AnyClass = try #require(objc_allocateClassPair(parent, name, 0))
        // The simulator has no code for this one, and CarPlay asks it as a trip begins.
        let takes: @convention(block) (AnyObject) -> Bool = {
            objc_getAssociatedObject($0, Self.takesDestinationsKey) as? Bool ?? false
        }
        class_addMethod(type, NSSelectorFromString("vehicleSupportsDestinationSharing"), imp_implementationWithBlock(takes), "B@:")
        // Steddi waits for this on the main thread, where the car's side would answer it if both were not one process.
        let presented = NSSelectorFromString("getPresentedTemplateWithReply:")
        let answer: @convention(block) (AnyObject, @convention(block) (AnyObject?) -> Void) -> Void = { _, reply in reply(nil) }
        let method = try #require(class_getInstanceMethod(parent, presented))
        class_addMethod(type, presented, imp_implementationWithBlock(answer), method_getTypeEncoding(method))
        let top = NSSelectorFromString("getTopTemplateWithReply:")
        let root: @convention(block) (AnyObject, @convention(block) (AnyObject?) -> Void) -> Void = { car, reply in
            reply(objc_getAssociatedObject(car, Self.rootKey) as AnyObject?)
        }
        let topMethod = try #require(class_getInstanceMethod(parent, top))
        class_addMethod(type, top, imp_implementationWithBlock(root), method_getTypeEncoding(topMethod))
        objc_registerClassPair(type)
        return type
    }

    /// A simulator build carries no entitlements that a connection can read. Returns what puts the real lookup back.
    private static func answerEntitlements() -> (() -> Void)? {
        let selector = NSSelectorFromString("valueForEntitlement:")
        guard let method = class_getInstanceMethod(NSXPCConnection.self, selector) else { return nil }
        let original = method_getImplementation(method)
        typealias Lookup = @convention(c) (AnyObject, Selector, NSString) -> Unmanaged<AnyObject>?
        let lookup = unsafeBitCast(original, to: Lookup.self)
        let bundle = Bundle.main.bundleIdentifier ?? ""
        let answer: @convention(block) (NSXPCConnection, NSString) -> AnyObject? = { connection, name in
            if let found = lookup(connection, selector, name)?.takeUnretainedValue() { return found }
            guard connection.processIdentifier == getpid() else { return nil }
            switch name as String {
            case "com.apple.developer.carplay-maps": return true as NSNumber
            case "application-identifier": return "TEAM000000.\(bundle)" as NSString
            default: return nil
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(answer))
        return { method_setImplementation(method, original) }
    }
}

@Suite(.serialized, .timeLimit(.minutes(2)))
@MainActor
struct CarPlayCardsTests {
    private func estimate(_ meters: Double, _ seconds: Double) -> CarPlayEstimate {
        CarPlayEstimate(meters: meters, seconds: seconds, unit: .miles, now: Date())
    }

    private func turn(_ id: Int, _ text: String) -> CarPlayManeuver {
        CarPlayManeuver(id: id, instructions: [text], symbol: "arrow.turn.up.right", leadMeters: 900, leadSeconds: 60)
    }

    private func guide(_ screen: CarPlayScreen, speed: CarPlaySpeed?) {
        screen.beginTrip(to: "Library", destination: DriveTestRoad.point(east: 20_000), route: DriveTestRoad.line(lengthMeters: 20_000))
        screen.setManeuvers([turn(1, "Turn right onto Street 1"), turn(2, "Turn left onto Street 2")])
        screen.updateManeuver(id: 1, estimate(900, 60))
        screen.updateTrip(estimate(20_000, 1500), speed: speed)
    }

    @Test func wirePlain() async throws {
        let car = try TestCar()
        defer { car.unplug() }
        try await car.plugIn()
        guide(car.screen, speed: nil)
        await car.expectCards("guiding")
    }

    @Test func wireSpeed() async throws {
        let car = try TestCar()
        defer { car.unplug() }
        try await car.plugIn()
        guide(car.screen, speed: CarPlaySpeed(mph: 45, unit: .miles))
        await car.expectCards("guiding")
        let next = estimate(10_000, 700)
        car.screen.updateTrip(next, speed: CarPlaySpeed(mph: 45, unit: .miles))
        let meters = next.display.converted(to: .meters).value
        func shown() -> Double { car.arrival?.distanceRemaining.converted(to: .meters).value ?? 0 }
        await car.wait { abs(shown() - meters) < 1 }
        #expect(abs(shown() - meters) < 1)
        #expect(car.arrival?.distanceRemaining.unit.symbol == "mi · 45 mph")
        #expect(car.arrival?.timeRemaining == 700)
        await car.expectCards("after an update")
    }

    @Test func savesAReportWhenCarPlayLetsGo() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let report = CarPlayReport(folder: folder)
        let car = try TestCar(report: report)
        defer { car.unplug() }
        try await car.plugIn()
        guide(car.screen, speed: CarPlaySpeed(mph: 45, unit: .miles))
        await car.expectCards("guiding")
        #expect(car.screen.checkCar())
        #expect(report.savedFile == nil)

        car.loseCarPlay()
        await car.wait { car.interface.topTemplate == nil }
        #expect(!car.screen.checkCar())
        await report.saving?.value
        let text = try String(contentsOf: #require(report.savedFile), encoding: .utf8)
        print("REPORT\n\(text)")
        #expect(text.contains("arrival with speed"))
        #expect(text.contains("ERROR "), "CarPlay's own log is missing")
        #expect(!text.contains("Library"))
        #expect(!text.contains("Street"))
    }

    private func holdAndResume(_ reason: CarPlayPause) async throws {
        let car = try TestCar()
        defer { car.unplug() }
        try await car.plugIn()
        let speed = CarPlaySpeed(mph: 20, unit: .miles)
        guide(car.screen, speed: speed)
        car.screen.pause(reason)
        await car.expectCards("held")
        car.screen.resume(
            [turn(3, "Turn right onto Street 3")], maneuver: estimate(500, 30), trip: estimate(19_000, 1400), speed: speed
        )
        await car.expectCards("resumed")
    }

    @Test func loadingThenOn() async throws { try await holdAndResume(.loadingLeg("Museum")) }
    @Test func offRouteThenOn() async throws { try await holdAndResume(.offRoute) }
    @Test func lostThenOn() async throws { try await holdAndResume(.noPosition(.approximate)) }

    private func commute() -> DriveHarness {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: 10_000)
        return h
    }

    private func start(_ h: DriveHarness) async {
        h.placeFreshFix()
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        h.drive(from: 0, to: 60)
    }

    /// A drive through everything Steddi uses in the car, plugged in before it starts or while it runs.
    private func drive(
        _ h: DriveHarness, isRunning: Bool, from first: Double = 65, isLostAtFirst: Bool = false, takesDestinations: Bool = false
    ) async throws {
        let car = try TestCar(takesDestinations: takesDestinations)
        var isLost = isLostAtFirst
        let clock = h.clock
        let coordinator = CarPlayDriveCoordinator(
            session: h.session, mirror: h.mirror, surface: car.screen, locationProblem: { isLost ? .approximate : nil },
            unit: { .miles }, now: { clock.now }, sleep: { _ in }
        )
        car.screen.coordinator = coordinator
        defer {
            coordinator.stop()
            car.unplug()
        }
        try await car.plugIn { coordinator.start() }
        if !isRunning { await start(h) }
        coordinator.refresh()
        await car.expectCards("as the drive shows up")
        isLost = false
        for step in 0..<30 {
            let east = first + Double(step) * 20
            h.drive(from: east, to: east + 5, speed: 10 + Double(step % 12))
            coordinator.refresh()
            try? await Task.sleep(for: .milliseconds(50))
        }
        await car.expectCards("driving")
    }

    @Test func pushedThenDriven() async throws { try await drive(commute(), isRunning: false) }
    @Test func startedWithoutPosition() async throws { try await drive(commute(), isRunning: false, isLostAtFirst: true) }
    @Test func carTakesDestinations() async throws { try await drive(commute(), isRunning: false, takesDestinations: true) }

    @Test func drivenThenPushed() async throws {
        let h = commute()
        await start(h)
        try await drive(h, isRunning: true)
    }

    @Test func pluggedInAgain() async throws {
        let h = commute()
        try await drive(h, isRunning: false)
        try await drive(h, isRunning: true, from: 800)
    }
}
