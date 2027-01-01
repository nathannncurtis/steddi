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
    /// Three kilometers due east.
    private let stroke = [at(0, 0), at(0, 0.027)]

    /// A server whose answer for a list of stops is whatever `drive` returns.
    private func service(
        log: RequestLog = RequestLog(),
        drive: @escaping @Sendable ([CLLocationCoordinate2D]) throws -> [CLLocationCoordinate2D]
    ) -> ZoneDrawingService {
        ZoneDrawingService(roads: ZoneRoadService(transport: { request in
            await log.add(request)
            let stops = try #require(request.url).lastPathComponent.split(separator: ";").map { pair in
                let parts = pair.split(separator: ",").compactMap { Double($0) }
                return at(parts[1], parts[0])
            }
            let body: [String: Any] = [
                "code": "Ok",
                "routes": [["geometry": encoded(try drive(stops)), "legs": [[String: Any]]()] as [String: Any]],
            ]
            return try JSONSerialization.data(withJSONObject: body)
        }, pause: {}))
    }

    /// Joins the stops, going 330 m north of any leg longer than `longest` degrees.
    private static func bypassing(
        legsOver longest: Double, _ stops: [CLLocationCoordinate2D]
    ) -> [CLLocationCoordinate2D] {
        var line = [stops[0]]
        for (from, to) in zip(stops, stops.dropFirst()) {
            if abs(to.longitude - from.longitude) > longest {
                line.append(at(0.003, (from.longitude + to.longitude) / 2))
            }
            line.append(to)
        }
        return line
    }

    @Test("Where the route leaves the stroke, more points pull it back")
    func followsStroke() async throws {
        let log = RequestLog()
        let drawing = service(log: log) { Self.bypassing(legsOver: 0.006, $0) }
        let snapped = line(of: try await drawing.snapFreehandStroke(stroke))
        #expect(snapped.allSatisfy { abs($0.latitude) < 1e-5 })
        #expect(abs((snapped.first?.longitude ?? 1) - 0) < 1e-5)
        #expect(abs((snapped.last?.longitude ?? 0) - 0.027) < 1e-5)
        #expect(await log.urls.count == 2)
    }

    @Test("A long stroke asks for routes with few points, never the match service")
    func requestsStaySmall() async throws {
        let log = RequestLog()
        let drawing = service(log: log) { $0 }
        _ = try await drawing.snapFreehandStroke([at(0, 0), at(0, 1)])
        let urls = await log.urls
        #expect(!urls.isEmpty)
        #expect(urls.allSatisfy { $0.path.contains("/route/v1/driving/") })
        #expect(urls.allSatisfy { $0.lastPathComponent.split(separator: ";").count <= 40 })
    }

    @Test("A point that landed on a side street is dropped")
    func dropsWrongRoad() async throws {
        let drawing = service { stops in
            stops.enumerated().flatMap { index, stop in
                index == 1 && abs(stop.longitude - 0.0089) < 0.0005
                    ? [stop, at(0.002, stop.longitude), at(0.002, stop.longitude + 0.001), stop]
                    : [stop]
            }
        }
        let snapped = line(of: try await drawing.snapFreehandStroke(stroke))
        #expect(snapped.allSatisfy { abs($0.latitude) < 1e-5 })
    }

    @Test("A one-way road drawn backwards still becomes a zone")
    func drawnAgainstOneWay() async throws {
        let drawing = service { stops in
            guard let first = stops.first, let last = stops.last, first.longitude < last.longitude else {
                throw ZoneDrawingError.snapFailed
            }
            return stops
        }
        let snapped = line(of: try await drawing.snapFreehandStroke(Array(stroke.reversed())))
        #expect(snapped.count >= 2)
    }

    @Test("A stroke no road follows is rejected")
    func rejectsStrayingRoute() async throws {
        let drawing = service { Self.bypassing(legsOver: 0, $0) }
        await #expect(throws: ZoneDrawingError.partialMatch) {
            try await drawing.snapFreehandStroke(stroke)
        }
    }

    @Test("Strokes are evenly spaced and long ones stay within a few requests")
    func resampling() {
        let short = ZoneRoadService.resample([at(0, 0), at(0, 0.009)])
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
        ("I-87", "", "I 87;US 9", true),
        ("Interstate 87", "", "I 87", true),
        ("the 85", "", "CA 85", true),
        ("CA-1", "", "CA 1", true),
        ("Route 17", "", "US 17", true),
        ("I-87", "", "US 87", false),
        ("I-87", "", "I 187", false),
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
        return draft
    }

    private func corners(_ draft: ZoneDraft) -> Int? {
        guard case .polygon(let ring)? = draft.geometry else { return nil }
        return PolylineEncoder.decode(ring, precision: 6).count - 1
    }

    @Test("Three corners are a shape that can be saved, and each more corner joins it")
    func closesByItself() {
        var draft = ZoneDraft()
        draft.select(.polygonDraw)
        _ = draft.tap(at(0, 0))
        _ = draft.tap(at(0, 0.01))
        #expect(!draft.canSave(timeWindow: nil))
        _ = draft.tap(at(0.01, 0.01))
        #expect(draft.canSave(timeWindow: nil))
        #expect(corners(draft) == 3)
        _ = draft.tap(at(0.01, 0))
        #expect(corners(draft) == 4)
    }

    @Test("A tap on the first corner adds none, whatever the zoom")
    func tapOnFirstCorner() {
        var draft = closedSquare()
        // 111 m from the first corner: under 22 points away at 10 m a point, far off at 1 m a point.
        _ = draft.tap(at(0, -0.001), metersPerPoint: 10)
        #expect(corners(draft) == 4)
        _ = draft.tap(at(0, -0.001), metersPerPoint: 1)
        #expect(corners(draft) == 5)
    }

    @Test("Undo takes back one tap at a time, and a clear")
    func undo() {
        var draft = closedSquare()
        _ = draft.undo()
        #expect(corners(draft) == 3)
        draft.clear()
        #expect(draft.isEmpty)
        _ = draft.undo()
        #expect(corners(draft) == 3)
        for _ in 0..<3 { _ = draft.undo() }
        #expect(draft.isEmpty)
        #expect(!draft.canUndo)
    }

    @Test("Looking at another mode keeps the drawing until something is drawn there")
    func modeChangeKeepsTheDrawing() {
        var draft = closedSquare()
        draft.select(.circlePin)
        #expect(corners(draft) == 4)
        #expect(!draft.showsRadius)
        _ = draft.tap(at(1, 1))
        #expect(draft.geometry == .circle(center: at(1, 1), radiusMeters: 200))
        #expect(draft.taps.count == 1)
    }

    @Test("A line no road was found for stays on the map, and the zone drawn before it comes back")
    func failedStroke() {
        var draft = ZoneDraft()
        _ = draft.tap(at(1, 1))
        let pinned = draft.geometry
        draft.select(.freehandDraw)
        draft.findRoad(under: [at(0, 0), at(0, 0.01)])
        #expect(draft.stroke.count == 2)
        #expect(!draft.canSave(timeWindow: nil))
        let told = draft.roadNotFound(for: draft.revision)
        #expect(told)
        #expect(draft.strokeFailed)
        #expect(draft.stroke.count == 2)
        #expect(draft.geometry == pinned)
    }

    @Test("The road so far stays while the next stretch is looked up, and cannot be saved yet")
    func roadSoFarStays() {
        var draft = ZoneDraft()
        draft.select(.dotToDot)
        _ = draft.tap(at(0, 0))
        _ = draft.tap(at(0, 0.01))
        let road = ZoneGeometry.corridor(encodedPolyline: "road", bufferMeters: 30)
        let took = draft.accept(road, for: draft.revision)
        #expect(took)
        _ = draft.tap(at(0, 0.02))
        #expect(draft.preview == road)
        #expect(!draft.canSave(timeWindow: nil))
        let undone = draft.undo()
        #expect(undone == .handled)
        #expect(draft.canSave(timeWindow: nil))
    }

    @Test("A saved zone opens with its shape and only counts as changed once it is")
    func editsSavedZone() {
        var pin = ZoneDraft(editing: .circle(center: at(1, 2), radiusMeters: 500))
        #expect(pin.canSave(timeWindow: nil))
        #expect(pin.radiusMeters == 500)
        #expect(!pin.hasChanges)
        pin.radiusMeters = 600
        #expect(pin.hasChanges)

        let square = closedSquare()
        guard let shape = square.geometry else { return }
        var area = ZoneDraft(editing: shape)
        #expect(area.mode == .polygonDraw)
        #expect(area.taps.count == 4)
        _ = area.tap(at(0.005, -0.01))
        #expect(corners(area) == 5)

        let road = ZoneDraft(editing: .corridor(encodedPolyline: "road", bufferMeters: 30))
        #expect(road.canSave(timeWindow: nil))
        #expect(!road.keepsEditorOpen)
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
        _ = draft.tap(at(0, 0))
        let tookAfterNewDrawing = draft.accept(long, for: latest)
        #expect(!tookAfterNewDrawing)
        #expect(draft.geometry == nil)
    }

    @Test("The editor can't be swiped away while drawing or with something drawn")
    func swipeKeepsTheDrawing() {
        var draft = ZoneDraft()
        #expect(!draft.keepsEditorOpen)
        draft.select(.freehandDraw)
        #expect(draft.keepsEditorOpen)
        draft.select(.polygonDraw)
        #expect(!draft.keepsEditorOpen)
        _ = draft.tap(at(0, 0))
        #expect(draft.keepsEditorOpen)
        draft.clear()
        #expect(!draft.keepsEditorOpen)
        draft.select(.namedRoad)
        draft.findRoad()
        let found = draft.accept(.corridor(encodedPolyline: "road", bufferMeters: 30), for: draft.revision)
        #expect(found)
        #expect(draft.keepsEditorOpen)
    }

    @Test("The radius slider resizes the pinned zone")
    func radius() {
        var draft = ZoneDraft()
        _ = draft.tap(at(1, 2))
        draft.radiusMeters = 500
        #expect(draft.geometry == .circle(center: at(1, 2), radiusMeters: 500))
    }

    @Test("Drawing starts about 1.2 miles across, and a closer map stays as it is")
    func drawingRegion() {
        let far = MKCoordinateRegion(center: at(40, -100), latitudinalMeters: 5000, longitudinalMeters: 5000)
        let close = MKCoordinateRegion(center: at(40, -100), latitudinalMeters: 1500, longitudinalMeters: 1500)
        let drawing = NoGoZoneMapV2.drawingRegion(from: far)
        #expect(drawing?.center.latitude == 40)
        #expect((drawing?.span.latitudeDelta ?? 1) < 0.02)
        #expect(NoGoZoneMapV2.drawingRegion(from: close) == nil)
    }

    @Test("A brush of the finger is not a line")
    func shortStroke() {
        #expect(!NoGoZoneMapV2.isStroke([CGPoint(x: 0, y: 0), CGPoint(x: 20, y: 0), CGPoint(x: 30, y: 0)]))
        #expect(NoGoZoneMapV2.isStroke([CGPoint(x: 0, y: 0), CGPoint(x: 30, y: 0), CGPoint(x: 30, y: 30)]))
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

@Suite("A zone over a saved route")
struct ZoneOnRoutesTests {
    private func route(_ line: [CLLocationCoordinate2D], to name: String?) -> ZoneOnRoutes.SavedRoute {
        ZoneOnRoutes.SavedRoute(
            encodedPolyline: PolylineEncoder.encode(line, precision: 6), duration: 600, destinationName: name
        )
    }

    private func zone(at center: CLLocationCoordinate2D) -> ZoneSnapshot {
        ZoneSnapshot(
            id: UUID(), name: nil, geometry: .circle(center: center, radiusMeters: 200),
            timeWindow: TimeWindow(daysOfWeek: [1], startHour: 3, endHour: 4)
        )
    }

    @Test("It names the route, counts several, and leaves out one that only starts there")
    func message() {
        let work = route([at(0, 0), at(0, 0.1)], to: "Work")
        let gym = route([at(0, 0), at(0, 0.2)], to: "Gym")
        #expect(ZoneOnRoutes.message(for: zone(at: at(0, 0.05)), on: [work]) == "This zone is on your saved route to Work.")
        #expect(ZoneOnRoutes.message(for: zone(at: at(0, 0.05)), on: [work, gym]) == "This zone is on 2 of your saved routes.")
        #expect(ZoneOnRoutes.message(for: zone(at: at(0, 0)), on: [work]) == nil)
        #expect(ZoneOnRoutes.message(for: zone(at: at(1, 1)), on: [work]) == nil)
    }
}
