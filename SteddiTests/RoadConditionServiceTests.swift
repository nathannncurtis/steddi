import Testing
import Foundation
import SwiftData
import CoreLocation
@testable import Steddi

// MARK: - Helpers

private func inMemoryContainer() throws -> ModelContainer {
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    return try ModelContainer(for: ModelStoreLocator.schema, configurations: [config])
}

/// A coordinate offset roughly `meters` north of a base point. ~111,320 m per
/// degree of latitude, so the conversion is good enough for proximity tests.
private func north(of base: CLLocationCoordinate2D, meters: Double) -> CLLocationCoordinate2D {
    CLLocationCoordinate2D(latitude: base.latitude + meters / 111_320.0, longitude: base.longitude)
}

/// A coordinate offset roughly `meters` east of a base point, accounting for the
/// `cos(lat)` shrink of longitudinal spacing toward the poles.
private func east(of base: CLLocationCoordinate2D, meters: Double) -> CLLocationCoordinate2D {
    let metersPerDegLon = 111_320.0 * cos(base.latitude * .pi / 180)
    return CLLocationCoordinate2D(latitude: base.latitude, longitude: base.longitude + meters / metersPerDegLon)
}

private let downtown = CLLocationCoordinate2D(latitude: 34.0522, longitude: -118.2437)

private func makeCondition(
    kind: RoadConditionKind = .pothole,
    at coordinate: CLLocationCoordinate2D = downtown,
    status: RoadConditionStatus = .active,
    createdAt: Date = Date()
) -> RoadCondition {
    RoadCondition(kind: kind, coordinate: coordinate, route: nil, status: status, createdAt: createdAt)
}

private func makeSnapshot(
    kind: RoadConditionKind = .pothole,
    at coordinate: CLLocationCoordinate2D = downtown
) -> RoadConditionSnapshot {
    RoadConditionSnapshot(kind: kind, coordinate: coordinate)
}

private let day: TimeInterval = 86_400

// MARK: - Decay state machine (model-level)

@Suite("RoadCondition decay state machine")
struct RoadConditionDecayModelTests {

    @Test("A fresh condition does not need reconfirmation")
    func freshIsFine() {
        let condition = makeCondition(createdAt: Date())
        #expect(condition.needsReconfirmation(now: Date()) == false)
    }

    @Test("Just under 14 days does not yet prompt")
    func justUnderWindow() {
        let now = Date()
        let condition = makeCondition(createdAt: now.addingTimeInterval(-13.5 * day))
        #expect(condition.needsReconfirmation(now: now) == false)
    }

    @Test("Just over 14 days prompts for reconfirmation")
    func justOverWindow() {
        let now = Date()
        let condition = makeCondition(createdAt: now.addingTimeInterval(-15 * day))
        #expect(condition.needsReconfirmation(now: now) == true)
    }

    @Test("An expired condition never prompts, however old")
    func expiredNeverPrompts() {
        let now = Date()
        let condition = makeCondition(status: .expired, createdAt: now.addingTimeInterval(-30 * day))
        #expect(condition.needsReconfirmation(now: now) == false)
    }

    @Test("daysSinceConfirmed counts calendar days from last confirmation")
    func daysSinceConfirmedCounts() throws {
        let now = Date()
        let confirmed = try #require(Calendar.current.date(byAdding: .day, value: -20, to: now))
        let condition = makeCondition(createdAt: confirmed)
        #expect(condition.daysSinceConfirmed(now: now) == 20)
    }
}

// MARK: - Decay state machine (service + store)

@MainActor
@Suite("RoadConditionService lifecycle")
struct RoadConditionServiceLifecycleTests {

    /// Build a service over a fresh in-memory store and hand back the service's
    /// own context so tests insert routes where the service reads them.
    private func makeService(now: @escaping () -> Date) throws -> (RoadConditionService, ModelContext) {
        let container = try inMemoryContainer()
        let service = RoadConditionService(now: now)
        service.configure(container: container)
        let context = try #require(service.testContext)
        return (service, context)
    }

    @Test("createCondition persists an active condition tied to the route")
    func createPersists() throws {
        var clock = Date()
        let (service, context) = try makeService(now: { clock })
        let route = Route(rank: 0, encodedPolyline: "abc")
        context.insert(route)

        let created = service.createCondition(kind: .pothole, coordinate: downtown, route: route)
        #expect(created != nil)
        #expect(created?.status == .active)

        clock = clock.addingTimeInterval(1)
        let onRoute = service.fetchConditionsOnRoute(route)
        #expect(onRoute.count == 1)
        #expect(onRoute.first?.kind == .pothole)
    }

    @Test("updateConfirmation resets the decay timer and reactivates")
    func confirmResetsTimer() throws {
        let start = Date()
        var clock = start
        let (service, context) = try makeService(now: { clock })
        let route = Route(rank: 0, encodedPolyline: "abc")
        context.insert(route)

        let condition = try #require(service.createCondition(kind: .pothole, coordinate: downtown, route: route))
        // Backdate so it's well into the reconfirm window.
        condition.lastConfirmedAt = start.addingTimeInterval(-20 * day)
        #expect(condition.needsReconfirmation(now: clock) == true)

        clock = start.addingTimeInterval(100)
        service.updateConfirmation(condition)
        #expect(condition.lastConfirmedAt == clock)
        #expect(condition.status == .active)
        #expect(condition.needsReconfirmation(now: clock) == false)
    }

    @Test("Skip keeps the question away for a week")
    func skipRests() throws {
        let start = Date()
        var clock = start
        let (service, context) = try makeService(now: { clock })
        let route = Route(rank: 0, encodedPolyline: "abc")
        context.insert(route)
        let condition = try #require(service.createCondition(kind: .pothole, coordinate: downtown, route: route))
        condition.lastConfirmedAt = start.addingTimeInterval(-20 * day)
        #expect(service.staleConditionsOnRoute(route).count == 1)
        service.skipReconfirmation(condition)
        clock = start.addingTimeInterval(6 * day)
        #expect(service.staleConditionsOnRoute(route).isEmpty)
        clock = start.addingTimeInterval(7 * day + 1)
        #expect(service.staleConditionsOnRoute(route).count == 1)
    }

    @Test("expireCondition soft-deletes and drops it from the active route set")
    func expireHides() throws {
        var clock = Date()
        let (service, context) = try makeService(now: { clock })
        let route = Route(rank: 0, encodedPolyline: "abc")
        context.insert(route)

        let condition = try #require(service.createCondition(kind: .debris, coordinate: downtown, route: route))
        clock = clock.addingTimeInterval(1)
        service.expireCondition(condition)
        #expect(condition.status == .expired)
        #expect(service.fetchConditionsOnRoute(route).isEmpty)
    }

    @Test("After a drive, only the old conditions it really passed are asked about")
    func onlyPassedConditions() throws {
        let now = Date()
        let service = RoadConditionService(now: { now })
        service.configure(container: try inMemoryContainer())
        let context = try #require(service.testContext)
        let route = Route(rank: 0, encodedPolyline: "abc")
        context.insert(route)
        func add(_ coordinate: CLLocationCoordinate2D, daysOld: Double) throws -> UUID {
            let condition = try #require(service.createCondition(kind: .pothole, coordinate: coordinate, route: route))
            condition.lastConfirmedAt = now.addingTimeInterval(-daysOld * day)
            return condition.id
        }
        let passed = try add(north(of: downtown, meters: 315), daysOld: 20)
        _ = try add(north(of: downtown, meters: 400), daysOld: 2)
        _ = try add(north(of: downtown, meters: 1_500), daysOld: 20)
        _ = try add(east(of: north(of: downtown, meters: 500), meters: 50), daysOld: 20)

        let drive = DriveRecord()
        drive.rawGPSPoints = stride(from: 0.0, through: 1_000, by: 30).map { meters in
            let spot = north(of: downtown, meters: meters)
            return GPSPoint(
                latitude: spot.latitude, longitude: spot.longitude, altitude: 0, horizontalAccuracy: 5,
                timestamp: now, speed: 15
            )
        }
        #expect(service.staleConditions(on: route, passedBy: drive).map(\.id) == [passed])
        #expect(service.staleConditions(on: route, passedBy: DriveRecord()).isEmpty)
    }

    @Test("staleConditionsOnRoute returns only conditions past the 14-day window, oldest first")
    func staleOrdering() throws {
        let now = Date()
        var clock = now
        let (service, context) = try makeService(now: { clock })
        let route = Route(rank: 0, encodedPolyline: "abc")
        context.insert(route)

        let fresh = try #require(service.createCondition(kind: .pothole, coordinate: downtown, route: route))
        let stale = try #require(service.createCondition(kind: .construction, coordinate: downtown, route: route))
        let stalest = try #require(service.createCondition(kind: .debris, coordinate: downtown, route: route))
        fresh.lastConfirmedAt = now.addingTimeInterval(-1 * day)
        stale.lastConfirmedAt = now.addingTimeInterval(-15 * day)
        stalest.lastConfirmedAt = now.addingTimeInterval(-40 * day)

        clock = now
        let result = service.staleConditionsOnRoute(route)
        #expect(result.map(\.id) == [stalest.id, stale.id])
    }

    @Test("sweep deletes conditions older than 90 days, keeps younger ones")
    func sweepBoundary() throws {
        let now = Date()
        var clock = now
        let (service, context) = try makeService(now: { clock })
        let route = Route(rank: 0, encodedPolyline: "abc")
        context.insert(route)

        let young = try #require(service.createCondition(kind: .pothole, coordinate: downtown, route: route))
        let old = try #require(service.createCondition(kind: .debris, coordinate: downtown, route: route))
        let expiredOld = try #require(service.createCondition(kind: .other, coordinate: downtown, route: route))
        young.lastConfirmedAt = now.addingTimeInterval(-30 * day)
        old.lastConfirmedAt = now.addingTimeInterval(-91 * day)
        expiredOld.status = .expired
        expiredOld.lastConfirmedAt = now.addingTimeInterval(-120 * day)
        // Persist the backdated timestamps so the sweep's fresh-context fetch
        // sees them (the sweep queries the store, not these in-memory objects).
        try context.save()

        clock = now
        let deleted = service.sweepExpiredConditions()
        #expect(deleted == 2)

        let remaining = try context.fetch(FetchDescriptor<RoadCondition>())
        #expect(remaining.count == 1)
        #expect(remaining.first?.id == young.id)
    }

    @Test("sweep just under 90 days keeps the condition")
    func sweepJustUnderKeeps() throws {
        let now = Date()
        let (service, context) = try makeService(now: { now })
        let route = Route(rank: 0, encodedPolyline: "abc")
        context.insert(route)

        let condition = try #require(service.createCondition(kind: .pothole, coordinate: downtown, route: route))
        condition.lastConfirmedAt = now.addingTimeInterval(-89 * day)
        try context.save()

        #expect(service.sweepExpiredConditions() == 0)
        #expect(try context.fetch(FetchDescriptor<RoadCondition>()).count == 1)
    }

}

// MARK: - Adversarial edge cases

@Suite("RoadCondition adversarial edges")
struct RoadConditionAdversarialTests {

    // MARK: Raw-value forward compatibility

    @Test("Unknown kind raw value degrades to .other, not a decode failure")
    func unknownKindDegrades() {
        let condition = makeCondition()
        condition.kindRaw = "futureKindFromANewerBuild"
        #expect(condition.kind == .other)
    }

    @Test("Unknown status raw value stays visible by degrading to .active")
    func unknownStatusDegrades() {
        let condition = makeCondition()
        condition.statusRaw = "quarantined"
        #expect(condition.status == .active)
    }

    @Test("kind setter round-trips through the raw column")
    func kindSetterRoundTrips() {
        let condition = makeCondition()
        condition.kind = .construction
        #expect(condition.kindRaw == "construction")
        #expect(condition.kind == .construction)
    }

    // MARK: Decay window boundaries

    @Test("Exactly 14 days does not yet prompt (window is strictly greater-than)")
    func exactlyFourteenDaysDoesNotPrompt() {
        let now = Date()
        let condition = makeCondition(createdAt: now.addingTimeInterval(-14 * day))
        #expect(condition.needsReconfirmation(now: now) == false)
    }

    @Test("A hair past 14 days prompts")
    func hairPastFourteenPrompts() {
        let now = Date()
        let condition = makeCondition(createdAt: now.addingTimeInterval(-14 * day - 1))
        #expect(condition.needsReconfirmation(now: now) == true)
    }

    @Test("daysSinceConfirmed never reports a positive count for a future confirmation")
    func futureConfirmationDoesNotReportPositiveAge() {
        // Clock skew: lastConfirmedAt is in the future relative to `now`.
        let now = Date()
        let condition = makeCondition(createdAt: now.addingTimeInterval(2 * day))
        #expect(condition.daysSinceConfirmed(now: now) <= 0)
        // And a future-confirmed condition is never offered for reconfirmation.
        #expect(condition.needsReconfirmation(now: now) == false)
    }

    @Test("An archived condition never prompts for reconfirmation")
    func archivedNeverPrompts() {
        let now = Date()
        let condition = makeCondition(status: .archived, createdAt: now.addingTimeInterval(-60 * day))
        #expect(condition.needsReconfirmation(now: now) == false)
    }
}

// MARK: - Wording

@Suite("Road condition wording")
struct RoadConditionWordingTests {

    @Test("The still-there question reads as a sentence for every kind", arguments: [
        (RoadConditionKind.pothole, "a pothole"), (.construction, "construction"),
        (.roughSurface, "a rough road"), (.debris, "debris"), (.other, "a road problem")
    ])
    func stillThere(kind: RoadConditionKind, phrase: String) {
        #expect(kind.stillTherePrompt(routeName: nil) == "You passed \(phrase). Is it still there?")
        #expect(kind.stillTherePrompt(routeName: "  ") == "You passed \(phrase). Is it still there?")
        #expect(kind.stillTherePrompt(routeName: "Mine") == "You passed \(phrase) on “Mine”. Is it still there?")
    }

    @Test("The map callout names the condition and says when it was reported")
    func callout() {
        func date(_ daysAgo: Int) -> Date {
            Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date()) ?? .distantPast
        }
        func annotation(_ kind: RoadConditionKind, daysAgo: Int, note: String? = nil) -> RoadConditionAnnotation {
            RoadConditionAnnotation(
                id: UUID(), coordinate: downtown, kind: kind,
                createdAt: date(daysAgo), note: note
            )
        }
        #expect(annotation(.other, daysAgo: 0).title == "Road problem")
        #expect(annotation(.roughSurface, daysAgo: 0).title == "Rough road")
        #expect(annotation(.pothole, daysAgo: 0).subtitle == "Reported today")
        #expect(annotation(.pothole, daysAgo: 1).subtitle == "Reported 1 day ago")
        #expect(annotation(.pothole, daysAgo: 3, note: "Left lane").subtitle == "Reported 3 days ago · Left lane")
        let confirmed = RoadConditionAnnotation(
            id: UUID(), coordinate: downtown, kind: .pothole, createdAt: date(20),
            lastConfirmedAt: date(2), note: nil
        )
        #expect(confirmed.subtitle == "Confirmed 2 days ago")
    }
}

// MARK: - Mid-drive deletion safety

/// The navigation engine's `roadConditionProvider` is retained for the WHOLE
/// drive and invoked every GPS fix. It used to capture the @Model
/// `RoadCondition` objects directly and read their persisted properties
/// (`status`, `coordinate`) per fix; if the route/conditions were deleted
/// mid-drive (Settings "delete all data", route/commute deletion on a
/// CarPlay-only drive that never tore down), the next fix dereferenced an
/// invalidated SwiftData model and trapped.
///
/// The fix captures the conditions into `Sendable` `RoadConditionSnapshot`s at
/// wire time (while the @Model graph is valid) and the provider operates on
/// THOSE — never the relationship. These tests exercise that contract over an
/// in-memory store, simulating the deletion, and assert the snapshot path keeps
/// answering proximity queries without touching the deleted models.
@Suite("RoadCondition mid-drive deletion safety")
@MainActor
struct RoadConditionMidDriveDeletionTests {

    private func makeService() throws -> (RoadConditionService, ModelContext) {
        let container = try inMemoryContainer()
        let service = RoadConditionService(now: { Date() })
        service.configure(container: container)
        let context = try #require(service.testContext)
        return (service, context)
    }

    @Test("Snapshots capture active conditions as detached Sendable values")
    func snapshotCapturesActive() throws {
        let (service, context) = try makeService()
        let route = Route(rank: 0, encodedPolyline: "abc", name: "Main St")
        context.insert(route)
        let condition = try #require(service.createCondition(
            kind: .pothole, coordinate: north(of: downtown, meters: 40), route: route
        ))

        let snapshots = RoadConditionService.conditionSnapshots(on: route)
        #expect(snapshots.count == 1)
        #expect(snapshots.first?.id == condition.id)
        #expect(snapshots.first?.kind == .pothole)
        #expect(snapshots.first?.routeName == "Main St")
    }

    @Test("Snapshots taken before deletion stay readable AFTER the models are deleted — no crash")
    func snapshotSurvivesConditionDeletion() throws {
        let (service, context) = try makeService()
        let route = Route(rank: 0, encodedPolyline: "abc", name: "Main St")
        context.insert(route)
        let condition = try #require(service.createCondition(
            kind: .pothole, coordinate: north(of: downtown, meters: 40), route: route
        ))
        let conditionID = condition.id

        // Capture at wire time (as wireRoadConditions does).
        let snapshots = RoadConditionService.conditionSnapshots(on: route)

        // Now the condition is deleted out from under the live drive.
        context.delete(condition)
        try context.save()

        // The already-captured value snapshot is still safe to read AND query —
        // it holds plain UUID/kind/coordinate/routeName, not the invalidated
        // @Model. The provider runs exactly this every fix, so a mid-drive delete
        // can't trap it.
        let line = [downtown, north(of: downtown, meters: 1_000)]
        let hit = RoadConditionLookahead(snapshots: snapshots, along: line)
            .conditions(ahead: downtown, speedMPS: 13).first
        #expect(hit?.id == conditionID)
        #expect(hit?.routeName == "Main St")
    }

    @Test("Driving the engine's road-condition provider after a mid-drive delete does not crash")
    func engineProviderSurvivesDeletion() throws {
        let (service, context) = try makeService()
        // A short straight route running north through `downtown`.
        let polyline = (0..<20).map { north(of: downtown, meters: Double($0) * 30) }
        let route = Route(rank: 0, encodedPolyline: PolylineEncoder.encode(polyline, precision: 6))
        context.insert(route)
        let condition = try #require(service.createCondition(
            kind: .pothole, coordinate: north(of: downtown, meters: 120), route: route
        ))

        let snapshots = RoadConditionService.conditionSnapshots(on: route)
        let engine = NavigationEngine()
        var announced: [UUID] = []
        let lookahead = RoadConditionLookahead(snapshots: snapshots, along: polyline)
        engine.roadConditionProvider = { lookahead.conditions(ahead: $0, speedMPS: $1) }
        engine.onRoadConditionApproaching = { snapshot in announced.append(snapshot.id) }

        let steps = polyline.map {
            NavStep(instruction: "Continue", distance: 30, coordinate: $0, maneuverSymbol: "arrow.up")
        }
        engine.startNavigation(polyline: polyline, steps: steps)

        // DELETE the route+conditions mid-drive — Settings "delete all data".
        context.delete(condition)
        context.delete(route)
        try context.save()

        // Now drive through the corridor. Every fix runs the provider; if it
        // touched the deleted @Model it would trap here. It must complete and
        // still announce the (snapshotted) condition exactly once.
        for coord in polyline {
            let loc = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
            engine.updateLocation(loc)
        }

        #expect(announced == [condition.id], "Snapshot path announces the pre-deletion condition once, no crash")
    }
}

// MARK: - Road ahead

@Suite("Road conditions ahead on the route")
@MainActor
struct RoadConditionLookaheadTests {

    private let route = (0...20).map { north(of: downtown, meters: Double($0) * 100) }

    private func announcements(
        of conditions: [RoadConditionSnapshot], speed: Double, step: Double
    ) -> [(id: UUID, at: Double)] {
        let lookahead = RoadConditionLookahead(snapshots: conditions, along: route)
        var heard: [(id: UUID, at: Double)] = []
        for along in stride(from: 0.0, through: 1_900, by: step) {
            for alert in lookahead.conditions(ahead: north(of: downtown, meters: along), speedMPS: speed)
            where !heard.contains(where: { $0.id == alert.id }) {
                heard.append((alert.id, along))
            }
        }
        return heard
    }

    @Test("A pothole and a construction zone 60 m apart are both announced before they are reached")
    func closePairBothAnnounced() {
        let pothole = makeSnapshot(kind: .pothole, at: north(of: downtown, meters: 1_000))
        let construction = makeSnapshot(kind: .construction, at: north(of: downtown, meters: 1_060))
        let heard = announcements(of: [construction, pothole], speed: 13, step: 13)
        #expect(heard.map { $0.id } == [pothole.id, construction.id])
        #expect(heard.first.map { $0.at < 1_000 } == true)
        #expect(heard.last.map { $0.at < 1_060 } == true)
    }

    @Test("At 70 mph the warning comes about ten seconds ahead")
    func leadGrowsWithSpeed() throws {
        let pothole = makeSnapshot(at: north(of: downtown, meters: 1_000))
        let heard = announcements(of: [pothole], speed: 31.3, step: 10)
        let first = try #require(heard.first)
        #expect(1_000 - first.at > 290)
        #expect(1_000 - first.at < 320)
    }

    @Test("Nothing is said about a condition already passed or on another road")
    func behindAndAsideStaySilent() {
        let conditions = [
            makeSnapshot(at: north(of: downtown, meters: 460)),
            makeSnapshot(at: east(of: north(of: downtown, meters: 540), meters: 90)),
        ]
        let lookahead = RoadConditionLookahead(snapshots: conditions, along: route)
        #expect(lookahead.conditions(ahead: north(of: downtown, meters: 500), speedMPS: 13).isEmpty)
    }

    @Test("At walking pace the warning starts 100 m out, and an empty list stays silent")
    func shortestLead() {
        let pothole = makeSnapshot(at: north(of: downtown, meters: 600))
        let lookahead = RoadConditionLookahead(snapshots: [pothole], along: route)
        #expect(lookahead.conditions(ahead: north(of: downtown, meters: 490), speedMPS: 1).isEmpty)
        #expect(lookahead.conditions(ahead: north(of: downtown, meters: 510), speedMPS: 1).map(\.id) == [pothole.id])
        #expect(RoadConditionLookahead(snapshots: [], along: route)
            .conditions(ahead: north(of: downtown, meters: 510), speedMPS: 13).isEmpty)
    }

    @Test("A pothole pinned on the way back is not announced on the way out one street over")
    func parallelStreetStaysSilent() throws {
        let loop = TestGeometry.path(legs: [(bearing: 0, meters: 1_000), (bearing: 90, meters: 50), (bearing: 180, meters: 1_000)])
        let wayOut = RouteGeometry.offsetCoordinate(TestGeometry.origin, distanceMeters: 500, bearingDegrees: 0)
        let pinned = RouteGeometry.offsetCoordinate(wayOut, distanceMeters: 50, bearingDegrees: 90)
        let lookahead = RoadConditionLookahead(snapshots: [makeSnapshot(at: pinned)], along: loop)
        let before = RouteGeometry.offsetCoordinate(wayOut, distanceMeters: 60, bearingDegrees: 180)
        #expect(lookahead.conditions(ahead: before, speedMPS: 13).isEmpty)

        let returning = RoadConditionLookahead(snapshots: [makeSnapshot(at: pinned)], along: loop)
        let approach = RouteGeometry.offsetCoordinate(pinned, distanceMeters: 60, bearingDegrees: 0)
        #expect(returning.conditions(ahead: approach, speedMPS: 13).count == 1)
    }

    @Test("A tap beside the line is pinned on it, and the warning fires there")
    func tapBesideLineWarns() throws {
        let tap = east(of: north(of: downtown, meters: 1_050), meters: 400)
        #expect(RoadConditionLookahead(snapshots: [makeSnapshot(at: tap)], along: route)
            .conditions(ahead: north(of: downtown, meters: 1_000), speedMPS: 13).isEmpty)

        let pin = try #require(RoadConditionPin.place(tap, on: route))
        #expect(RouteGeometry.haversineDistance(from: pin, to: north(of: downtown, meters: 1_050)) < 5)
        let heard = announcements(of: [makeSnapshot(at: pin)], speed: 13, step: 10)
        let first = try #require(heard.first)
        #expect(1_050 - first.at > 110 && 1_050 - first.at <= 135)
    }

    @Test("A tap between two streets of the route goes to the nearer one, and no line means no pin")
    func tapPicksNearerStreet() throws {
        let loop = TestGeometry.path(legs: [(bearing: 0, meters: 1_000), (bearing: 90, meters: 300), (bearing: 180, meters: 1_000)])
        let wayOut = RouteGeometry.offsetCoordinate(TestGeometry.origin, distanceMeters: 500, bearingDegrees: 0)
        let wayBack = RouteGeometry.offsetCoordinate(wayOut, distanceMeters: 300, bearingDegrees: 90)
        let tap = RouteGeometry.offsetCoordinate(wayOut, distanceMeters: 200, bearingDegrees: 90)
        let pin = try #require(RoadConditionPin.place(tap, on: loop))
        #expect(RouteGeometry.haversineDistance(from: pin, to: wayBack) < 5)
        #expect(RoadConditionPin.place(tap, on: []) == nil)
        #expect(RoadConditionPin.place(tap, on: [wayOut]) == nil)
    }

    @Test("Two conditions on the same spot are both announced")
    func sameSpotBothAnnounced() {
        let spot = north(of: downtown, meters: 550)
        let pair = [makeSnapshot(kind: .pothole, at: spot), makeSnapshot(kind: .debris, at: spot)]
        let alerts = RoadConditionLookahead(snapshots: pair, along: route)
            .conditions(ahead: north(of: downtown, meters: 500), speedMPS: 13)
        #expect(Set(alerts.map(\.id)) == Set(pair.map(\.id)))
    }

    @Test("An approaching condition is decided as a spoken alert")
    func alertClassIsSpoken() {
        let lookahead = RoadConditionLookahead(
            snapshots: [makeSnapshot(at: north(of: downtown, meters: 550))], along: route
        )
        let alerts = lookahead.conditions(ahead: north(of: downtown, meters: 500), speedMPS: 13)
        #expect(alerts.map(\.alertClass) == [.speak])
    }

    @Test("Expired conditions never reach the drive")
    func snapshotsSkipExpired() throws {
        let service = RoadConditionService()
        service.configure(container: try inMemoryContainer())
        let context = try #require(service.testContext)
        let savedRoute = Route(rank: 0, encodedPolyline: "abc")
        context.insert(savedRoute)
        let condition = try #require(service.createCondition(kind: .pothole, coordinate: downtown, route: savedRoute))
        #expect(RoadConditionService.conditionSnapshots(on: savedRoute).count == 1)
        service.expireCondition(condition)
        #expect(RoadConditionService.conditionSnapshots(on: savedRoute).isEmpty)
    }
}
