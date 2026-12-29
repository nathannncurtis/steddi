import Testing
import Foundation
import CoreLocation
import SwiftData
@testable import Steddi

@Suite("ZoneValidationEngine")
struct ZoneValidationEngineTests {

    private let engine = ZoneValidationEngine()

    /// Encode a coordinate list to a precision-6 polyline (route under test).
    private func polyline(_ coords: [CLLocationCoordinate2D]) -> String {
        PolylineEncoder.encode(coords, precision: 6)
    }

    // A route running east near the equator, away from the test zones below.
    private var clearRoute: String {
        polyline([
            CLLocationCoordinate2D(latitude: 10, longitude: 10),
            CLLocationCoordinate2D(latitude: 10, longitude: 10.01),
        ])
    }

    @Test("Route clear of all zones is valid")
    func clear() {
        let zone = NoGoZone(latitude: 0, longitude: 0, radiusMeters: 100)
        let result = engine.validateRoute(clearRoute, againstZones: [zone])
        #expect(result.isValid)
        #expect(result.severity == .clear)
    }

    @Test("Route through a circle zone is flagged point-in-zone")
    func circleViolation() {
        let route = polyline([
            CLLocationCoordinate2D(latitude: -0.001, longitude: 0),
            CLLocationCoordinate2D(latitude: 0.001, longitude: 0),
        ])
        let zone = NoGoZone(latitude: 0, longitude: 0, radiusMeters: 200)
        let result = engine.validateRoute(route, againstZones: [zone])
        #expect(!result.isValid)
        #expect(result.violationCount == 1)
        #expect(result.violations.first?.violationType == .pointInZone)
    }

    @Test("Route through a polygon zone is flagged polygon violation")
    func polygonViolation() {
        let square = [
            CLLocationCoordinate2D(latitude: 0, longitude: 0),
            CLLocationCoordinate2D(latitude: 0, longitude: 1),
            CLLocationCoordinate2D(latitude: 1, longitude: 1),
            CLLocationCoordinate2D(latitude: 1, longitude: 0),
            CLLocationCoordinate2D(latitude: 0, longitude: 0),
        ]
        let zone = NoGoZone(geometry: .polygon(encodedPolyline: PolylineEncoder.encode(square, precision: 6)))
        let route = polyline([
            CLLocationCoordinate2D(latitude: 0.5, longitude: -0.5),
            CLLocationCoordinate2D(latitude: 0.5, longitude: 0.5),  // inside square
        ])
        let result = engine.validateRoute(route, againstZones: [zone])
        #expect(!result.isValid)
        #expect(result.violations.first?.violationType == .polygonViolation)
    }

    @Test("Route within a corridor buffer is flagged with its distance")
    func corridorViolation() {
        let centerline = [
            CLLocationCoordinate2D(latitude: 0, longitude: 0),
            CLLocationCoordinate2D(latitude: 0, longitude: 0.01),
        ]
        let zone = NoGoZone(geometry: .corridor(
            encodedPolyline: PolylineEncoder.encode(centerline, precision: 6),
            bufferMeters: 50
        ))
        // Route point sits right on the corridor.
        let route = polyline([
            CLLocationCoordinate2D(latitude: 0, longitude: 0.004),
            CLLocationCoordinate2D(latitude: 0, longitude: 0.006),
        ])
        let result = engine.validateRoute(route, againstZones: [zone])
        #expect(!result.isValid)
        if case .corridorViolation(let d) = result.violations.first?.violationType {
            #expect(d <= 50)
        } else {
            Issue.record("expected corridor violation")
        }
    }

    @Test("Severity escalates clear -> warning -> critical with violation count")
    func severityLevels() {
        let z1 = NoGoZone(latitude: 0, longitude: 0, radiusMeters: 300)
        let z2 = NoGoZone(latitude: 0.0001, longitude: 0, radiusMeters: 300)
        let route = polyline([
            CLLocationCoordinate2D(latitude: 0, longitude: 0),
            CLLocationCoordinate2D(latitude: 0.0001, longitude: 0),
        ])
        #expect(engine.validateRoute(route, againstZones: [z1]).severity == .warning)
        #expect(engine.validateRoute(route, againstZones: [z1, z2]).severity == .critical)
    }

    @Test("Inactive time-window zones are skipped")
    func timeWindowSkipped() {
        // Build a zone the route would violate, but with a window inactive at `now`.
        let zone = NoGoZone(
            geometry: .circle(center: CLLocationCoordinate2D(latitude: 0, longitude: 0), radiusMeters: 300),
            timeWindow: TimeWindow(daysOfWeek: [2], startHour: 7, endHour: 8)
        )
        let route = polyline([
            CLLocationCoordinate2D(latitude: 0, longitude: 0),
            CLLocationCoordinate2D(latitude: 0.0001, longitude: 0),
        ])
        // A Sunday — window inactive, so no violation despite geometric overlap.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let sunday = utc.date(from: DateComponents(year: 2023, month: 12, day: 31, hour: 9))!
        let result = engine.validateRoute(route, againstZones: [zone], now: sunday)
        #expect(result.isValid)
    }

    @Test("No zones means every route is valid")
    func emptyZones() {
        let route = polyline([
            CLLocationCoordinate2D(latitude: 0, longitude: 0),
            CLLocationCoordinate2D(latitude: 0.5, longitude: 0.5),
        ])
        let result = engine.validateRoute(route, againstZones: [])
        #expect(result.isValid)
        #expect(result.violationCount == 0)
    }

    @Test("Empty route polyline never violates a zone")
    func emptyRoute() {
        let z = NoGoZone(latitude: 0, longitude: 0, radiusMeters: 1_000_000)
        let result = engine.validateRoute("", againstZones: [z])
        #expect(result.isValid)
    }

    // MARK: - Segment crossing (zone pierced between two outside vertices)

    @Test("Route segment crossing a circle between two outside vertices is flagged")
    func circleCrossedMidSegment() {
        // A small 100m-radius circle at the origin. Both route vertices sit
        // ~222m from the center (outside the radius), but the connecting segment
        // runs straight through the center. A vertex-only test misses this;
        // the segment-vs-circle test must flag it.
        let route = polyline([
            CLLocationCoordinate2D(latitude: 0, longitude: -0.002),
            CLLocationCoordinate2D(latitude: 0, longitude: 0.002),
        ])
        let zone = NoGoZone(latitude: 0, longitude: 0, radiusMeters: 100)
        // Sanity: neither vertex is within the radius.
        #expect(!RouteGeometry.isPoint(CLLocationCoordinate2D(latitude: 0, longitude: -0.002),
                                       withinCircleCenter: CLLocationCoordinate2D(latitude: 0, longitude: 0),
                                       radiusMeters: 100))
        let result = engine.validateRoute(route, againstZones: [zone])
        #expect(!result.isValid)
        #expect(result.violations.first?.violationType == .pointInZone)
    }

    @Test("Route segment crossing a polygon between two outside vertices is flagged")
    func polygonCrossedMidSegment() {
        // A small square zone. Both route vertices lie outside the square, but
        // the segment crosses straight through it (entering one edge, leaving
        // the opposite). No vertex is inside, so only segment-vs-edge catches it.
        let square = [
            CLLocationCoordinate2D(latitude: 0, longitude: 0),
            CLLocationCoordinate2D(latitude: 0, longitude: 0.001),
            CLLocationCoordinate2D(latitude: 0.001, longitude: 0.001),
            CLLocationCoordinate2D(latitude: 0.001, longitude: 0),
            CLLocationCoordinate2D(latitude: 0, longitude: 0),
        ]
        let zone = NoGoZone(geometry: .polygon(encodedPolyline: PolylineEncoder.encode(square, precision: 6)))
        let route = polyline([
            CLLocationCoordinate2D(latitude: 0.0005, longitude: -0.001),  // west of the square
            CLLocationCoordinate2D(latitude: 0.0005, longitude: 0.002),   // east of the square
        ])
        // Sanity: neither vertex is inside the square.
        #expect(!RouteGeometry.isPoint(CLLocationCoordinate2D(latitude: 0.0005, longitude: -0.001), insidePolygon: square))
        #expect(!RouteGeometry.isPoint(CLLocationCoordinate2D(latitude: 0.0005, longitude: 0.002), insidePolygon: square))
        let result = engine.validateRoute(route, againstZones: [zone])
        #expect(!result.isValid)
        #expect(result.violations.first?.violationType == .polygonViolation)
    }

    @Test("A road that crosses an avoided road is allowed")
    func corridorCrossedIsAllowed() {
        let centerline = [
            CLLocationCoordinate2D(latitude: -0.01, longitude: 0),
            CLLocationCoordinate2D(latitude: 0.01, longitude: 0),
        ]
        let zone = NoGoZone(geometry: .corridor(
            encodedPolyline: PolylineEncoder.encode(centerline, precision: 6),
            bufferMeters: 30
        ))
        let sparse = polyline([
            CLLocationCoordinate2D(latitude: 0, longitude: -0.002),
            CLLocationCoordinate2D(latitude: 0, longitude: 0.002),
        ])
        let vertexInside = polyline([
            CLLocationCoordinate2D(latitude: 0, longitude: -0.002),
            CLLocationCoordinate2D(latitude: 0, longitude: 0),
            CLLocationCoordinate2D(latitude: 0, longitude: 0.002),
        ])
        #expect(engine.validateRoute(sparse, againstZones: [zone]).isValid)
        #expect(engine.validateRoute(vertexInside, againstZones: [zone]).isValid)
    }

    @Test("Vertex-only sampling would miss a small zone on a sparse segment (regression)")
    func sparseSegmentVertexOnlyMiss() {
        // Reproduce the exact false-negative the segment fix closes: a 100m
        // circle whose midpoint the segment pierces while both ~222m-distant
        // vertices fall outside. validateRoute must now flag it.
        let route = polyline([
            CLLocationCoordinate2D(latitude: -0.002, longitude: 0),
            CLLocationCoordinate2D(latitude: 0.002, longitude: 0),
        ])
        let zone = NoGoZone(latitude: 0, longitude: 0, radiusMeters: 100)
        #expect(!engine.validateRoute(route, againstZones: [zone]).isValid)
    }

    @Test("A point exactly on the corridor centerline is a violation")
    func corridorOnCenterline() {
        let centerline = [
            CLLocationCoordinate2D(latitude: 0, longitude: 0),
            CLLocationCoordinate2D(latitude: 0, longitude: 0.01),
        ]
        let zone = NoGoZone(geometry: .corridor(
            encodedPolyline: PolylineEncoder.encode(centerline, precision: 6),
            bufferMeters: 10
        ))
        // Route point coincident with the centerline midpoint -> ~0m distance.
        let route = polyline([
            CLLocationCoordinate2D(latitude: 0, longitude: 0.005),
            CLLocationCoordinate2D(latitude: 0, longitude: 0.006),
        ])
        let result = engine.validateRoute(route, againstZones: [zone])
        #expect(!result.isValid)
        if case .corridorViolation(let d) = result.violations.first?.violationType {
            #expect(d < 1)
        } else {
            Issue.record("expected corridor violation on the centerline")
        }
    }
}

// MARK: - Migration

@Suite("NoGoZone migration & geometry resolution")
struct NoGoZoneMigrationTests {

    private func makeContext() throws -> ModelContext {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: ModelStoreLocator.schema, configurations: [config])
        return ModelContext(container)
    }

    @Test("Legacy circle zone (scalar columns only) resolves to a circle geometry")
    func legacyResolvesToCircle() throws {
        let context = try makeContext()
        // The legacy initializer leaves geometryData nil, mimicking a pre-v2 row.
        let zone = NoGoZone(latitude: 37.5, longitude: -122.3, radiusMeters: 250, name: "School")
        context.insert(zone)
        try context.save()

        #expect(zone.geometryData == nil)
        if case .circle(let center, let radius) = zone.geometry {
            #expect(abs(center.latitude - 37.5) < 1e-9)
            #expect(abs(center.longitude - -122.3) < 1e-9)
            #expect(radius == 250)
        } else {
            Issue.record("legacy zone should resolve to a circle")
        }
        #expect(zone.isActive())  // no window -> always active
    }

    @Test("v2 corridor zone persists and round-trips through the store")
    func v2CorridorPersists() throws {
        let context = try makeContext()
        let coords = [
            CLLocationCoordinate2D(latitude: 41.7, longitude: -72.6),
            CLLocationCoordinate2D(latitude: 41.8, longitude: -72.6),
        ]
        let encoded = PolylineEncoder.encode(coords, precision: 6)
        let zone = NoGoZone(
            geometry: .corridor(encodedPolyline: encoded, bufferMeters: 40),
            name: "I-87"
        )
        context.insert(zone)
        try context.save()

        // Re-fetch from the same context and confirm geometry decodes.
        let fetched = try context.fetch(FetchDescriptor<NoGoZone>())
        #expect(fetched.count == 1)
        if case .corridor(let polyline, let buffer) = fetched.first!.geometry {
            #expect(polyline == encoded)
            #expect(buffer == 40)
        } else {
            Issue.record("v2 zone should resolve to a corridor")
        }
    }

    @Test("Geometry and hours saved by earlier versions still load")
    func earlierPayloadsLoad() {
        let zone = NoGoZone(latitude: 0, longitude: 0, radiusMeters: 0)
        zone.geometryData = Data(#"{"kind":"circle","latitude":10,"longitude":20,"radiusMeters":300}"#.utf8)
        zone.timeWindowData = Data(#"{"daysOfWeek":[2,3],"startHour":22,"endHour":6}"#.utf8)
        #expect(zone.geometry == .circle(
            center: CLLocationCoordinate2D(latitude: 10, longitude: 20), radiusMeters: 300))
        #expect(zone.timeWindow == TimeWindow(daysOfWeek: [2, 3], startHour: 22, endHour: 6))

        zone.geometryData = Data(#"{"kind":"corridor","encodedPolyline":"abc","bufferMeters":30}"#.utf8)
        #expect(zone.geometry == .corridor(encodedPolyline: "abc", bufferMeters: 30))
        zone.geometryData = Data(#"{"kind":"polygon","encodedPolyline":"abc"}"#.utf8)
        #expect(zone.geometry == .polygon(encodedPolyline: "abc"))
    }

    @Test("A windowed zone's row shows its hours")
    func rowShowsHours() {
        let zone = NoGoZone(
            geometry: .circle(center: CLLocationCoordinate2D(latitude: 0, longitude: 0), radiusMeters: 100),
            timeWindow: TimeWindow(daysOfWeek: [2, 3, 4, 5, 6], startHour: 7, endHour: 15)
        )
        #expect(zone.displayLabel.hasSuffix("Weekdays, 7 AM to 3 PM"))
    }

    @Test("Setting geometry keeps the legacy scalar columns coherent")
    func scalarColumnsStayCoherent() throws {
        let zone = NoGoZone(latitude: 0, longitude: 0, radiusMeters: 100)
        zone.geometry = .circle(
            center: CLLocationCoordinate2D(latitude: 12.34, longitude: 56.78),
            radiusMeters: 500
        )
        #expect(abs(zone.latitude - 12.34) < 1e-9)
        #expect(abs(zone.longitude - 56.78) < 1e-9)
        #expect(zone.radiusMeters == 500)
        #expect(zone.coordinate != nil)
    }

    @Test("Time window persists and gates activity")
    func timeWindowPersists() throws {
        let context = try makeContext()
        let zone = NoGoZone(
            geometry: .circle(center: CLLocationCoordinate2D(latitude: 0, longitude: 0), radiusMeters: 100),
            timeWindow: TimeWindow(daysOfWeek: [2, 3, 4, 5, 6], startHour: 7, endHour: 15)
        )
        context.insert(zone)
        try context.save()

        let fetched = try context.fetch(FetchDescriptor<NoGoZone>()).first!
        #expect(fetched.timeWindow != nil)
        #expect(fetched.timeWindow?.startHour == 7)
        #expect(fetched.timeWindow?.daysOfWeek == [2, 3, 4, 5, 6])
    }
}
