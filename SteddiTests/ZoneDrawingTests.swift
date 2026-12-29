import Testing
import Foundation
import CoreLocation
import MapKit
@testable import Steddi

private func at(_ latitude: Double, _ longitude: Double) -> CLLocationCoordinate2D {
    CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
}

private func encoded(_ line: [CLLocationCoordinate2D]) -> String {
    PolylineEncoder.encode(line, precision: 6)
}

private func line(of geometry: ZoneGeometry) -> [CLLocationCoordinate2D] {
    guard case .corridor(let polyline, _) = geometry else { return [] }
    return PolylineEncoder.decode(polyline, precision: 6)
}

private actor RequestLog {
    private(set) var urls: [URL] = []
    func add(_ request: URLRequest) { if let url = request.url { urls.append(url) } }
}

@Suite("Drawn zones")
struct DrawnZoneTests {
    private let stroke = [at(0, 0), at(0, 0.009)]

    private func service(
        matchings: [([CLLocationCoordinate2D], Double)], log: RequestLog = RequestLog()
    ) throws -> ZoneDrawingService {
        let body = try JSONSerialization.data(withJSONObject: [
            "code": "Ok",
            "matchings": matchings.map { ["geometry": encoded($0.0), "distance": $0.1] as [String: Any] },
        ] as [String: Any])
        return ZoneDrawingService(roads: ZoneRoadService(transport: { request in
            await log.add(request)
            return body
        }))
    }

    @Test("A stroke matched in two pieces keeps both")
    func keepsEveryPiece() async throws {
        let log = RequestLog()
        let drawing = try service(
            matchings: [([at(0, 0), at(0, 0.004)], 445), ([at(0, 0.005), at(0, 0.009)], 445)], log: log)
        let snapped = line(of: try await drawing.snapFreehandStroke(stroke))
        #expect(abs((snapped.first?.longitude ?? 1) - 0) < 1e-5)
        #expect(abs((snapped.last?.longitude ?? 0) - 0.009) < 1e-5)

        let url = try #require(await log.urls.first?.absoluteString)
        #expect(url.contains("radiuses="))
        #expect(!url.contains("timestamps"))
    }

    @Test("A stroke that is mostly off the road is rejected")
    func rejectsPartialMatch() async throws {
        let drawing = try service(matchings: [([at(0, 0), at(0, 0.002)], 222)])
        await #expect(throws: ZoneDrawingError.partialMatch) {
            try await drawing.snapFreehandStroke(stroke)
        }
    }

    @Test("Strokes are evenly spaced and long ones stay within a few requests")
    func resampling() {
        let short = ZoneRoadService.resample(stroke)
        #expect(short.count == 42)
        #expect(ZoneRoadService.resample([at(0, 0), at(0, 2)]).count == 496)
        #expect(ZoneRoadService.resample([at(0, 0), at(0, 0)]).isEmpty)
    }
}

@Suite("Named road zones")
struct NamedRoadZoneTests {
    private func service(steps: [(name: String, ref: String?, from: Double, to: Double)]) throws -> ZoneDrawingService {
        let payload: [[String: Any]] = steps.map { step in
            var json: [String: Any] = [
                "name": step.name,
                "distance": (step.to - step.from) * 111_195,
                "geometry": encoded([at(0, step.from), at(0, step.to)]),
            ]
            if let ref = step.ref { json["ref"] = ref }
            return json
        }
        let body = try JSONSerialization.data(
            withJSONObject: ["code": "Ok", "routes": [["legs": [["steps": payload]]]]] as [String: Any])
        return ZoneDrawingService(
            roads: ZoneRoadService(transport: { _ in body }),
            findPlace: { query, _ in query.hasSuffix("First St") ? at(0, 0) : at(0, 0.05) }
        )
    }

    @Test("A route along a different road is an error, not a zone")
    func rejectsParallelRoad() async throws {
        let drawing = try service(steps: [("Main Street", nil, 0, 0.002), ("Parallel Freeway", "I 91", 0.002, 0.05)])
        await #expect(throws: ZoneDrawingError.roadNotMatched) {
            try await drawing.namedRoadCorridor(roadName: "Main St", startLocation: "First St", endLocation: "Ninth St")
        }
    }

    @Test("Only the named stretch becomes the zone")
    func keepsNamedStretch() async throws {
        let drawing = try service(steps: [("First Street", nil, 0, 0.01), ("Main Street", nil, 0.01, 0.05)])
        let zone = line(of: try await drawing.namedRoadCorridor(
            roadName: "Main St", startLocation: "First St", endLocation: "Ninth St"))
        #expect(abs((zone.first?.longitude ?? 0) - 0.01) < 1e-5)
        #expect(abs((zone.last?.longitude ?? 0) - 0.05) < 1e-5)
    }

    @Test("Typed names match map names and route numbers", arguments: [
        ("Main St", "North Main Street", nil, true),
        ("I-91", "", "I 91;US 5", true),
        ("Interstate 91", "", "I 91", true),
        ("the 60", "", "CA 60", true),
        ("CA-60", "", "CA 60", true),
        ("Route 15", "", "US 15", true),
        ("I-91", "", "US 91", false),
        ("I-91", "", "I 191", false),
        ("42nd St", "", "NY 42", false),
        ("5 Mile Road", "", "US 5", false),
        ("Main St", "Maple Street", nil, false),
        ("", "Main Street", nil, false),
    ] as [(String, String, String?, Bool)])
    func names(_ row: (String, String, String?, Bool)) {
        #expect(RoadName.matches(row.0, name: row.1, ref: row.2) == row.3)
    }
}

@Suite("Zone draft")
struct ZoneDraftTests {
    private func closedSquare() -> ZoneDraft {
        var draft = ZoneDraft()
        draft.select(.polygonDraw)
        for corner in [at(0, 0), at(0, 0.01), at(0.01, 0.01), at(0.01, 0)] { _ = draft.tap(corner) }
        draft.closePolygon()
        return draft
    }

    @Test("A point added after closing must be closed again before saving")
    func tapAfterClosing() {
        var draft = closedSquare()
        #expect(draft.canSave(timeWindow: nil))
        _ = draft.tap(at(0.005, -0.01))
        #expect(!draft.canSave(timeWindow: nil))

        draft.closePolygon()
        guard case .polygon(let ring) = draft.geometry else {
            Issue.record("expected a polygon")
            return
        }
        #expect(PolylineEncoder.decode(ring, precision: 6).count == 6)
    }

    @Test("A window with no days cannot be saved")
    func noDays() {
        let draft = closedSquare()
        #expect(!draft.canSave(timeWindow: TimeWindow(daysOfWeek: [], startHour: 7, endHour: 9)))
        #expect(draft.canSave(timeWindow: TimeWindow(daysOfWeek: [2], startHour: 7, endHour: 9)))
    }

    @Test("Only the answer for the latest tap is used")
    func lateAnswerIsDropped() {
        var draft = ZoneDraft()
        draft.select(.dotToDot)
        _ = draft.tap(at(0, 0))
        let second = draft.tap(at(0, 0.01))
        #expect(second == .needsRoute([at(0, 0), at(0, 0.01)]))
        let earlier = draft.revision
        _ = draft.tap(at(0, 0.02))
        let latest = draft.revision
        let short = ZoneGeometry.corridor(encodedPolyline: "short", bufferMeters: 30)
        let long = ZoneGeometry.corridor(encodedPolyline: "long", bufferMeters: 30)
        let tookLatest = draft.accept(long, for: latest)
        let tookEarlier = draft.accept(short, for: earlier)
        #expect(tookLatest)
        #expect(!tookEarlier)
        #expect(draft.geometry == long)

        draft.select(.polygonDraw)
        let tookAfterModeChange = draft.accept(long, for: latest)
        #expect(!tookAfterModeChange)
        #expect(draft.geometry == nil)
    }

    @Test("The radius slider resizes the pinned zone")
    func radius() {
        var draft = ZoneDraft()
        _ = draft.tap(at(1, 2))
        draft.radiusMeters = 500
        #expect(draft.geometry == .circle(center: at(1, 2), radiusMeters: 500))
    }

    @Test("The map opens on the driver, and waits when there is no usable fix")
    func openingRegion() {
        let region = NoGoZoneMapV2.openingRegion(around: at(10, 20))
        #expect(region?.center.latitude == 10)
        #expect(region?.center.longitude == 20)
        #expect(NoGoZoneMapV2.openingRegion(around: nil) == nil)
        #expect(NoGoZoneMapV2.openingRegion(around: at(-180, -180)) == nil)
        #expect(NoGoZoneMapV2.openingRegion(around: at(0, 0)) == nil)
    }
}
