import Testing
import Foundation
import SwiftData
import CoreLocation
import AVFoundation
@testable import Steddi

// MARK: - Helpers

private let downtown = CLLocationCoordinate2D(latitude: 34.0522, longitude: -118.2437)

/// A coordinate roughly `meters` north of a base point (~111,320 m / degree lat).
private func north(of base: CLLocationCoordinate2D, meters: Double) -> CLLocationCoordinate2D {
    CLLocationCoordinate2D(latitude: base.latitude + meters / 111_320.0, longitude: base.longitude)
}

/// A coordinate roughly `meters` east of a base point (longitude scaled by cos lat).
private func east(of base: CLLocationCoordinate2D, meters: Double) -> CLLocationCoordinate2D {
    let metersPerDegLon = 111_320.0 * cos(base.latitude * .pi / 180)
    return CLLocationCoordinate2D(latitude: base.latitude, longitude: base.longitude + meters / metersPerDegLon)
}

private func node(_ id: Int, _ kind: CameraReportKind, at coord: CLLocationCoordinate2D) -> SpeedCameraNode {
    SpeedCameraNode(nodeID: id, kind: kind, lat: coord.latitude, lon: coord.longitude)
}

private func alert(_ id: String, _ kind: CameraReportKind, at coord: CLLocationCoordinate2D, distance: Double = 0) -> SpeedCameraAlert {
    SpeedCameraAlert(alertID: id, kind: kind, coordinate: coord, distanceMeters: distance)
}

private func inMemoryContainer() throws -> ModelContainer {
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    return try ModelContainer(for: ModelStoreLocator.schema, configurations: [config])
}

// MARK: - Overpass node JSON builders

private func nodeJSON(id: Int, lat: Double, lon: Double, tags: [String: String]) -> String {
    let tagPairs = tags.map { "\"\($0.key)\":\"\($0.value)\"" }.joined(separator: ",")
    return #"{"type":"node","id":\#(id),"lat":\#(lat),"lon":\#(lon),"tags":{\#(tagPairs)}}"#
}

private func overpassData(_ elements: String...) -> Data {
    Data(#"{"elements":[\#(elements.joined(separator: ","))]}"#.utf8)
}

// MARK: - Tag classification

@Suite("SpeedCameraService.cameraKind tag classification")
struct CameraKindClassificationTests {

    @Test("highway=speed_camera is a speed camera")
    func highwaySpeedCamera() {
        #expect(SpeedCameraService.cameraKind(from: ["highway": "speed_camera"]) == .speedCamera)
    }

    @Test("enforcement=maxspeed is a speed camera")
    func enforcementMaxspeed() {
        #expect(SpeedCameraService.cameraKind(from: ["enforcement": "maxspeed"]) == .speedCamera)
    }

    @Test("enforcement=average_speed is a speed camera")
    func enforcementAverageSpeed() {
        #expect(SpeedCameraService.cameraKind(from: ["enforcement": "average_speed"]) == .speedCamera)
    }

    @Test("enforcement=traffic_signals is a red-light camera")
    func enforcementTrafficSignals() {
        #expect(SpeedCameraService.cameraKind(from: ["enforcement": "traffic_signals"]) == .redLightCamera)
    }

    @Test("Traffic-signals enforcement outranks a speed component")
    func redLightTakesPrecedence() {
        // A combined node enforcing both signals and speed reads as red-light.
        #expect(SpeedCameraService.cameraKind(from: ["enforcement": "traffic_signals;maxspeed"]) == .redLightCamera)
    }

    @Test("Uppercase tag values still classify")
    func uppercaseValues() {
        #expect(SpeedCameraService.cameraKind(from: ["highway": "SPEED_CAMERA"]) == .speedCamera)
        #expect(SpeedCameraService.cameraKind(from: ["enforcement": "MAXSPEED"]) == .speedCamera)
    }

    @Test("Non-camera enforcement (toll) is nil")
    func nonCameraEnforcement() {
        #expect(SpeedCameraService.cameraKind(from: ["enforcement": "toll"]) == nil)
    }

    @Test("Unrelated tags are nil")
    func unrelatedTags() {
        #expect(SpeedCameraService.cameraKind(from: ["amenity": "cafe"]) == nil)
    }

    @Test("A speed_camera node tagged for traffic signals is a red-light camera")
    func speedCameraTagForSignals() {
        #expect(SpeedCameraService.cameraKind(
            from: ["highway": "speed_camera", "speed_camera": "traffic_signals"]
        ) == .redLightCamera)
    }

    @Test("nil tags are nil")
    func nilTags() {
        #expect(SpeedCameraService.cameraKind(from: nil) == nil)
    }
}

// MARK: - Overpass parsing

@Suite("SpeedCameraService.parseOverpassResponse")
struct CameraParsingTests {

    @Test("Speed camera node parses with correct kind and coords")
    func speedCameraNode() throws {
        let data = overpassData(nodeJSON(id: 1, lat: 34.05, lon: -118.24, tags: ["highway": "speed_camera"]))
        let cameras = try SpeedCameraService.parseOverpassResponse(data)
        #expect(cameras.count == 1)
        #expect(cameras.first?.nodeID == 1)
        #expect(cameras.first?.kind == .speedCamera)
        #expect(cameras.first?.lat == 34.05)
        #expect(cameras.first?.lon == -118.24)
    }

    @Test("Red-light enforcement node parses as red-light camera")
    func redLightNode() throws {
        let data = overpassData(nodeJSON(id: 2, lat: 34.05, lon: -118.24, tags: ["enforcement": "traffic_signals"]))
        let cameras = try SpeedCameraService.parseOverpassResponse(data)
        #expect(cameras.first?.kind == .redLightCamera)
    }

    @Test("Non-camera nodes are filtered out")
    func nonCameraFiltered() throws {
        let data = overpassData(
            nodeJSON(id: 3, lat: 34.05, lon: -118.24, tags: ["highway": "speed_camera"]),
            nodeJSON(id: 4, lat: 34.05, lon: -118.24, tags: ["amenity": "bench"]),
            nodeJSON(id: 5, lat: 34.05, lon: -118.24, tags: ["enforcement": "toll"])
        )
        let cameras = try SpeedCameraService.parseOverpassResponse(data)
        #expect(cameras.count == 1)
        #expect(cameras.first?.nodeID == 3)
    }

    @Test("Cameras returned without coordinates are a failure, not an empty road")
    func missingCoords() {
        let data = overpassData(#"{"type":"node","id":6,"tags":{"highway":"speed_camera"}}"#)
        #expect(throws: (any Error).self) {
            try SpeedCameraService.parseOverpassResponse(data)
        }
    }

    @Test("A server that gave up mid-query is a failure")
    func runtimeError() {
        let data = Data(#"{"elements":[],"remark":"runtime error: Query timed out in \"query\" at line 1"}"#.utf8)
        #expect(throws: (any Error).self) {
            try SpeedCameraService.parseOverpassResponse(data)
        }
    }

    @Test("The enforcement relation says what a plain camera checks and in which direction")
    func relationSetsKindAndDirection() throws {
        let data = overpassData(
            nodeJSON(id: 1, lat: 52.501, lon: 13.4, tags: ["highway": "speed_camera", "direction": "S"]),
            """
            {"type":"relation","id":50,"tags":{"type":"enforcement","enforcement":"traffic_signals"},"members":[
            {"type":"node","ref":1,"role":"device","lat":52.501,"lon":13.4},
            {"type":"node","ref":2,"role":"from","lat":52.5,"lon":13.4},
            {"type":"node","ref":3,"role":"to","lat":52.502,"lon":13.4}]}
            """
        )
        let cameras = try SpeedCameraService.parseOverpassResponse(data)
        #expect(cameras.count == 1)
        let camera = try #require(cameras.first)
        #expect(camera.kind == .redLightCamera)
        #expect(camera.travelBearing.map { abs($0) < 0.5 } == true)
        #expect(camera.facing == 180)
    }

    @Test("A device known only through its relation is found")
    func relationOnlyDevice() throws {
        let data = overpassData("""
            {"type":"relation","id":51,"tags":{"type":"enforcement","enforcement":"traffic_signals"},"members":[
            {"type":"node","ref":9,"role":"device","lat":52.501,"lon":13.4}]}
            """)
        let cameras = try SpeedCameraService.parseOverpassResponse(data)
        #expect(cameras.map(\.nodeID) == [9])
        #expect(cameras.first?.kind == .redLightCamera)
        #expect(cameras.first?.travelBearing == nil)
    }

    @Test("Empty element list parses to empty")
    func emptyList() throws {
        let cameras = try SpeedCameraService.parseOverpassResponse(Data(#"{"elements":[]}"#.utf8))
        #expect(cameras.isEmpty)
    }

    @Test("Malformed JSON throws")
    func malformedJSON() {
        #expect(throws: (any Error).self) {
            _ = try SpeedCameraService.parseOverpassResponse(Data("not json".utf8))
        }
    }

    @Test("A non-node element (way) carrying camera tags is skipped")
    func nonNodeTypeSkipped() throws {
        // Overpass can return way/relation elements; only point nodes are cameras.
        let way = #"{"type":"way","id":7,"lat":34.05,"lon":-118.24,"tags":{"highway":"speed_camera"}}"#
        let cameras = try SpeedCameraService.parseOverpassResponse(overpassData(way))
        #expect(cameras.isEmpty)
    }

    @Test("Node with no tags object is skipped")
    func nodeWithoutTags() throws {
        let untagged = #"{"type":"node","id":8,"lat":34.05,"lon":-118.24}"#
        let cameras = try SpeedCameraService.parseOverpassResponse(overpassData(untagged))
        #expect(cameras.isEmpty)
    }

    @Test("average_speed enforcement and a combined signals;speed mix both parse")
    func averageAndCombinedParse() throws {
        let data = overpassData(
            nodeJSON(id: 9, lat: 34.05, lon: -118.24, tags: ["enforcement": "average_speed"]),
            nodeJSON(id: 10, lat: 34.06, lon: -118.25, tags: ["enforcement": "traffic_signals;maxspeed"])
        )
        let cameras = try SpeedCameraService.parseOverpassResponse(data)
        #expect(cameras.count == 2)
        #expect(cameras.first { $0.nodeID == 9 }?.kind == .speedCamera)
        #expect(cameras.first { $0.nodeID == 10 }?.kind == .redLightCamera)
    }
}

// MARK: - Overpass query

@Suite("SpeedCameraService.overpassQuery")
struct CameraQueryTests {

    @Test("Query targets speed_camera and enforcement nodes")
    func queryShape() {
        let query = SpeedCameraService.overpassQuery(for: [downtown])
        #expect(query.contains(#"["highway"="speed_camera"]"#))
        #expect(query.contains(#"["enforcement"]"#))
        #expect(query.contains("node(around:"))
        #expect(query.contains(#"["type"="enforcement"]"#))
        #expect(query.hasSuffix("out body geom;"))
    }

    @Test("Empty point list yields empty query")
    func emptyPoints() {
        #expect(SpeedCameraService.overpassQuery(for: []).isEmpty)
    }
}

// MARK: - Cameras on the road ahead

@MainActor
private func onRoute(
    _ cameras: [SpeedCameraNode],
    route: [CLLocationCoordinate2D],
    now: @escaping () -> Date = { Date() }
) async -> SpeedCameraService {
    let elements = cameras.map { camera -> String in
        let tags = camera.kind == .redLightCamera
            ? ["enforcement": "traffic_signals"] : ["highway": "speed_camera"]
        return nodeJSON(id: camera.nodeID, lat: camera.lat, lon: camera.lon, tags: tags)
    }
    let data = Data(#"{"elements":[\#(elements.joined(separator: ","))]}"#.utf8)
    let service = SpeedCameraService(
        transport: { _ in (data, URLResponse()) },
        cacheDirectory: cameraCacheDirectory(),
        now: now
    )
    await service.prefetchOSMCameras(for: route, routeKey: "route")
    return service
}

private func cameraCacheDirectory() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("SpeedCameraTests-\(UUID().uuidString)", isDirectory: true)
}

@Suite("Cameras on the road ahead")
@MainActor
struct CameraRoadAheadTests {

    private let northbound = (0...20).map { north(of: downtown, meters: Double($0) * 100) }

    private func firstHeard(
        _ service: SpeedCameraService, route: [CLLocationCoordinate2D], step: Int = 5
    ) -> [(alert: SpeedCameraAlert, coordinate: CLLocationCoordinate2D)] {
        let cumulative = RouteGeometry.cumulativeDistances(route)
        var heard: [(alert: SpeedCameraAlert, coordinate: CLLocationCoordinate2D)] = []
        for along in stride(from: 0, through: Int(cumulative.last ?? 0), by: step) {
            guard let position = RouteGeometry.coordinate(
                atDistance: Double(along), polyline: route, cumulative: cumulative
            ) else { continue }
            for alert in service.camerasAhead(currentCoord: position, heading: 0)
            where !heard.contains(where: { $0.alert.alertID == alert.alertID }) {
                heard.append((alert, position))
            }
        }
        return heard
    }

    @Test("A mapped camera on the route is known 500 m ahead")
    func mappedCameraAlerts() async throws {
        let service = await onRoute(
            [node(1, .speedCamera, at: north(of: downtown, meters: 1_000))], route: northbound
        )
        let heard = firstHeard(service, route: northbound)
        #expect(heard.map { $0.alert.alertID } == ["osm-1"])
        let alert = try #require(heard.first?.alert)
        #expect(alert.distanceMeters > 490 && alert.distanceMeters <= 500)
        #expect(alert.alertClass == .speak)
    }

    @Test("A camera 200 m to the side and 250 m ahead stays silent")
    func parallelRoadStaysSilent() async {
        let camera = east(of: north(of: downtown, meters: 750), meters: 200)
        let service = await onRoute([node(1, .speedCamera, at: camera)], route: northbound)
        #expect(service.camerasAhead(currentCoord: north(of: downtown, meters: 500), heading: 0).isEmpty)
        #expect(firstHeard(service, route: northbound).isEmpty)
    }

    @Test("A junction mapped as four cameras is one alert")
    func junctionIsOneAlert() async {
        let center = north(of: downtown, meters: 1_000)
        let cameras = [
            node(1, .redLightCamera, at: center),
            node(2, .redLightCamera, at: north(of: center, meters: 25)),
            node(3, .redLightCamera, at: east(of: center, meters: 20)),
            node(4, .redLightCamera, at: east(of: north(of: center, meters: 25), meters: 20)),
        ]
        let service = await onRoute(cameras, route: northbound)
        #expect(firstHeard(service, route: northbound).count == 1)
    }

    @Test("A speed camera and a red light camera at one light are one alert with both names")
    func twoKindsAtOneLight() async throws {
        let service = await onRoute([
            node(1, .speedCamera, at: north(of: downtown, meters: 1_000)),
            node(2, .redLightCamera, at: north(of: downtown, meters: 1_025)),
        ], route: northbound)
        service.configure(container: try inMemoryContainer())
        service.reportCamera(kind: .mobileSpeedTrap, coordinate: north(of: downtown, meters: 1_030), heading: 0)
        let heard = firstHeard(service, route: northbound)
        #expect(heard.map { $0.alert.name } == ["Speed and red light cameras", "Speed trap"])
        #expect(heard.first?.alert.allIDs == ["osm-1", "osm-2"])
    }

    @Test("Once the first camera of a pair is passed the second stays silent")
    func pairSoundsOnce() {
        var alarm = CameraAlarm()
        let car = CameraAlarm.Car(speedMPS: 20, limitMPS: 20)
        var both = alert("osm-1", .speedCamera, at: downtown, distance: 200)
        both.others = ["osm-2"]
        let first = alarm.see(both, bearing: 0, car: car) { _, _ in false }
        #expect(first.isNew)
        let second = alarm.see(alert("osm-2", .redLightCamera, at: downtown, distance: 120), bearing: 0, car: car) { _, _ in false }
        #expect(!second.isNew)
    }

    @Test("Two cameras 150 m apart are both known 300 m or more ahead")
    func closePairBothHeard() async {
        let service = await onRoute([
            node(1, .speedCamera, at: north(of: downtown, meters: 1_000)),
            node(2, .speedCamera, at: north(of: downtown, meters: 1_150)),
        ], route: northbound)
        let heard = firstHeard(service, route: northbound)
        #expect(heard.map { $0.alert.alertID } == ["osm-1", "osm-2"])
        #expect(heard.allSatisfy { $0.alert.distanceMeters >= 300 })
    }

    @Test("A red-light camera does not hide the speed camera before it")
    func nearestComesFirst() async {
        let service = await onRoute([
            node(1, .speedCamera, at: north(of: downtown, meters: 620)),
            node(2, .redLightCamera, at: north(of: downtown, meters: 750)),
        ], route: northbound)
        let ahead = service.camerasAhead(currentCoord: north(of: downtown, meters: 500), heading: 0)
        #expect(ahead.map(\.alertID) == ["osm-1", "osm-2"])
        #expect(service.checkProximity(currentCoord: north(of: downtown, meters: 500), heading: 0)?.alertID == "osm-1")
    }

    @Test("A camera already passed stays silent, however close")
    func passedCameraIsSilent() async {
        let service = await onRoute(
            [node(1, .speedCamera, at: north(of: downtown, meters: 500))], route: northbound
        )
        #expect(service.camerasAhead(currentCoord: north(of: downtown, meters: 520), heading: 0).isEmpty)
    }

    @Test("A camera whose lens points across the road belongs to the crossing road")
    func crossingRoadCameraIsSilent() {
        let service = SpeedCameraService()
        var camera = node(1, .speedCamera, at: north(of: downtown, meters: 200))
        camera.facing = 90
        service.loadOSMCameras([camera], routeKey: "a")
        #expect(service.camerasAhead(currentCoord: downtown, heading: 0).isEmpty)
        camera.facing = 180
        service.loadOSMCameras([camera], routeKey: "a")
        #expect(service.camerasAhead(currentCoord: downtown, heading: 0).count == 1)
    }

    @Test("A camera that checks southbound traffic is silent northbound")
    func otherDirectionIsSilent() {
        let service = SpeedCameraService()
        var camera = node(1, .speedCamera, at: north(of: downtown, meters: 200))
        camera.travelBearing = 180
        service.loadOSMCameras([camera], routeKey: "a")
        #expect(service.camerasAhead(currentCoord: downtown, heading: 0).isEmpty)
    }

    @Test("Without a route or a heading there is no road ahead")
    func noHeadingNoAlert() {
        let service = SpeedCameraService()
        service.loadOSMCameras([node(1, .speedCamera, at: north(of: downtown, meters: 200))], routeKey: "a")
        #expect(service.camerasAhead(currentCoord: downtown, heading: nil).isEmpty)
    }
}

@Suite("Reported cameras during a drive")
@MainActor
struct ReportedCameraDriveTests {

    private let northbound = (0...20).map { north(of: downtown, meters: Double($0) * 100) }

    private func offline(now: @escaping () -> Date = { Date() }) -> SpeedCameraService {
        SpeedCameraService(
            transport: { _ in throw URLError(.notConnectedToInternet) },
            cacheDirectory: cameraCacheDirectory(),
            now: now
        )
    }

    @Test("Reporting a trap does not warn about it a second later")
    func freshReportIsSilent() async throws {
        let service = offline()
        service.configure(container: try inMemoryContainer())
        await service.prefetchOSMCameras(for: northbound, routeKey: "a")
        service.reportCamera(kind: .mobileSpeedTrap, coordinate: north(of: downtown, meters: 500))
        for meters in stride(from: 500.0, through: 560, by: 15) {
            #expect(service.camerasAhead(currentCoord: north(of: downtown, meters: meters), heading: 0).isEmpty)
        }
    }

    @Test("A camera saved earlier alerts after a restart with no signal")
    func storedReportAlertsOffline() async throws {
        let container = try inMemoryContainer()
        let before = offline()
        before.configure(container: container)
        before.reportCamera(kind: .speedCamera, coordinate: north(of: downtown, meters: 800))

        let service = offline()
        service.configure(container: container)
        await service.prefetchOSMCameras(for: northbound, routeKey: "a")
        #expect(service.checkProximity(currentCoord: north(of: downtown, meters: 600), heading: 0)?.kind == .speedCamera)
    }

    @Test("A morning trap is silent in the afternoon with the app still open")
    func trapAgesOutWhileRunning() async throws {
        var clock = Date(timeIntervalSince1970: 1_750_000_000)
        let service = offline(now: { clock })
        service.configure(container: try inMemoryContainer())
        await service.prefetchOSMCameras(for: northbound, routeKey: "a")
        service.reportCamera(kind: .mobileSpeedTrap, coordinate: north(of: downtown, meters: 800))
        let position = north(of: downtown, meters: 600)
        #expect(service.checkProximity(currentCoord: position, heading: 0) != nil)
        clock = clock.addingTimeInterval(7 * 3_600)
        #expect(service.checkProximity(currentCoord: position, heading: 0) == nil)
        #expect(service.fetchActiveReports().isEmpty)
    }

    @Test("A trap reported on the way to work is silent on the way home")
    func reportIsOneWay() async throws {
        let service = offline()
        service.configure(container: try inMemoryContainer())
        await service.prefetchOSMCameras(for: northbound, routeKey: "out")
        let report = try #require(service.reportCamera(
            kind: .mobileSpeedTrap, coordinate: north(of: downtown, meters: 1_000)
        ))
        #expect(report.travelBearing.map { abs($0) < 1 || abs($0 - 360) < 1 } == true)

        await service.prefetchOSMCameras(for: northbound.reversed(), routeKey: "back")
        #expect(service.camerasAhead(currentCoord: north(of: downtown, meters: 1_200), heading: 180).isEmpty)

        await service.prefetchOSMCameras(for: northbound, routeKey: "out")
        #expect(service.camerasAhead(currentCoord: north(of: downtown, meters: 800), heading: 0).count == 1)
    }

    @Test("Reporting the same trap again confirms it")
    func secondReportConfirms() throws {
        let service = offline()
        service.configure(container: try inMemoryContainer())
        let first = try #require(service.reportCamera(kind: .mobileSpeedTrap, coordinate: downtown, heading: 0))
        let again = service.reportCamera(
            kind: .mobileSpeedTrap, coordinate: north(of: downtown, meters: 60), heading: 10
        )
        #expect(again?.id == first.id)
        #expect(first.confirmationCount == 1)
        service.reportCamera(kind: .mobileSpeedTrap, coordinate: downtown, heading: 180)
        #expect(service.fetchActiveReports().count == 2)
    }

    @Test("Another kind within half a minute replaces the first report and keeps its place", arguments: [(20.0, 1), (40, 2)])
    func correctsTheKind(seconds: TimeInterval, reports: Int) throws {
        var clock = Date(timeIntervalSince1970: 1_750_000_000)
        let service = offline(now: { clock })
        service.configure(container: try inMemoryContainer())
        service.reportCamera(kind: .speedCamera, coordinate: downtown, heading: 0)
        clock = clock.addingTimeInterval(seconds)
        let second = try #require(service.reportCamera(
            kind: .mobileSpeedTrap, coordinate: north(of: downtown, meters: 400), heading: 0
        ))
        #expect(service.fetchActiveReports().count == reports)
        let moved = RouteGeometry.haversineDistance(from: downtown, to: second.coordinate)
        #expect(reports == 1 ? moved < 1 : moved > 390)
    }

    @Test("Correcting a report never deletes one saved on an earlier drive")
    func keepsOlderReport() throws {
        var clock = Date(timeIntervalSince1970: 1_750_000_000)
        let service = offline(now: { clock })
        service.configure(container: try inMemoryContainer())
        let old = try #require(service.reportCamera(kind: .speedCamera, coordinate: downtown, heading: 0))
        clock = clock.addingTimeInterval(86_400)
        service.reportCamera(kind: .speedCamera, coordinate: downtown, heading: 0)
        clock = clock.addingTimeInterval(10)
        service.reportCamera(kind: .redLightCamera, coordinate: downtown, heading: 0)
        #expect(service.fetchActiveReports().contains { $0.id == old.id })
    }

    @Test("Servers that refuse are not saved as a road without cameras")
    func refusalIsNotSaved() async {
        let directory = cameraCacheDirectory()
        let service = SpeedCameraService(
            transport: { request in
                let refusal = request.url.flatMap {
                    HTTPURLResponse(url: $0, statusCode: 406, httpVersion: nil, headerFields: nil)
                }
                return (Data("<html></html>".utf8), refusal ?? URLResponse())
            },
            cacheDirectory: directory
        )
        await service.prefetchOSMCameras(for: northbound, routeKey: "a")
        #expect(service.loadedRouteKey == nil)
        let saved = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        #expect(saved.isEmpty)
    }

    @Test("No signal at the start: mapped cameras appear during the drive")
    func failedFetchRetries() async {
        var clock = Date(timeIntervalSince1970: 1_750_000_000)
        let camera = north(of: downtown, meters: 1_000)
        let data = overpassData(nodeJSON(
            id: 1, lat: camera.latitude, lon: camera.longitude, tags: ["highway": "speed_camera"]
        ))
        let failures = FailureCount(2)
        let service = SpeedCameraService(
            transport: { _ in
                if failures.shouldFail() { throw URLError(.notConnectedToInternet) }
                return (data, URLResponse())
            },
            cacheDirectory: cameraCacheDirectory(),
            now: { clock }
        )
        await service.prefetchOSMCameras(for: northbound, routeKey: "a")
        let position = north(of: downtown, meters: 700)
        #expect(service.checkProximity(currentCoord: position, heading: 0) == nil)
        clock = clock.addingTimeInterval(20)
        _ = service.checkProximity(currentCoord: position, heading: 0)
        await service.retryTask?.value
        #expect(service.checkProximity(currentCoord: position, heading: 0)?.alertID == "osm-1")
    }
}

private final class FailureCount: @unchecked Sendable {
    private let lock = NSLock()
    private var left: Int
    init(_ count: Int) { left = count }
    func shouldFail() -> Bool {
        lock.withLock {
            left -= 1
            return left >= 0
        }
    }
}

// MARK: - Decay windows

@Suite("CameraReportDecay expiry windows")
struct CameraDecayTests {

    @Test("Mobile traps expire fast, fixed cameras slowly")
    func expirySeconds() {
        let mobile = CameraReportDecay.expirySeconds(for: .mobileSpeedTrap)
        let speed = CameraReportDecay.expirySeconds(for: .speedCamera)
        let redLight = CameraReportDecay.expirySeconds(for: .redLightCamera)
        #expect(mobile == 6 * 3_600)
        #expect(speed == 365 * 86_400)
        #expect(redLight == 365 * 86_400)
        #expect(mobile < speed)
    }
}

// MARK: - Corridor re-warm (ad-hoc reroute)

/// Finding 1 regression: an ad-hoc (search-nav) mid-drive Apple-Maps reroute
/// restarts the engine onto entirely new geometry. HomeView.handleOffRoute's
/// ad-hoc branch must re-warm the OSM camera corridor (wireSpeedCameras ->
/// prefetchOSMCameras) for the new route, exactly as the saved-route splice and
/// nav-start do — previously it didn't, so the OSM camera index stayed keyed to
/// the ORIGINAL corridor for the rest of the drive (no OSM camera alerts on the
/// new geometry). This models that re-warm at the service level (the wiring it
/// drives is private to the HomeView SwiftUI view), asserting the OSM index
/// swaps off the abandoned corridor onto the reroute corridor.
@Suite("SpeedCameraService ad-hoc reroute corridor re-warm")
@MainActor
struct CameraCorridorReWarmTests {

    @Test("Ad-hoc reroute re-warm swaps the OSM camera index onto the new corridor")
    func adHocRerouteReWarmsCameraCorridor() {
        let service = SpeedCameraService()

        // Original ad-hoc corridor: a fixed speed camera 150 m north of downtown.
        let originalCam = north(of: downtown, meters: 150)
        service.loadOSMCameras([node(1, .speedCamera, at: originalCam)], routeKey: "adhoc-original")
        #expect(service.loadedRouteKey == "adhoc-original")
        #expect(service.checkProximity(currentCoord: downtown, heading: 0)?.kind == .speedCamera)

        // Off-route -> Apple-Maps reroute restarts the engine onto disjoint
        // geometry far east; the fix re-warms the camera corridor for it.
        let rerouteOrigin = east(of: downtown, meters: 5_000)
        let rerouteCam = east(of: rerouteOrigin, meters: 150)
        service.loadOSMCameras([node(2, .redLightCamera, at: rerouteCam)], routeKey: "adhoc-reroute")
        #expect(service.loadedRouteKey == "adhoc-reroute")

        // The reroute corridor's camera is now alerted on the new geometry...
        #expect(service.checkProximity(currentCoord: rerouteOrigin, heading: 90)?.kind == .redLightCamera)
        // ...and the abandoned corridor's OSM camera no longer surfaces.
        #expect(service.checkProximity(currentCoord: downtown, heading: 0) == nil)
    }
}

// MARK: - CRUD + sweep (store-backed)

@Suite("SpeedCameraService report CRUD and sweep")
@MainActor
struct CameraReportCRUDTests {

    private func makeService(now: @escaping () -> Date = { Date() }) throws -> SpeedCameraService {
        let service = SpeedCameraService(now: now)
        service.configure(container: try inMemoryContainer())
        return service
    }

    @Test("Reporting a camera persists an active report")
    func reportPersists() throws {
        let service = try makeService()
        let report = try #require(service.reportCamera(kind: .speedCamera, coordinate: downtown))
        #expect(report.status == .active)
        #expect(report.source == .userReport)
        #expect(service.fetchActiveReports().count == 1)
    }

    @Test("A reported camera becomes a proximity hit")
    func reportFeedsProximity() throws {
        let service = try makeService()
        service.reportCamera(kind: .redLightCamera, coordinate: north(of: downtown, meters: 150))
        let hit = service.checkProximity(currentCoord: downtown, heading: 0)
        #expect(hit?.kind == .redLightCamera)
    }

    @Test("Dismissing a report drops it from alerts immediately")
    func dismissRemovesFromAlerts() throws {
        let service = try makeService()
        let report = try #require(service.reportCamera(kind: .speedCamera, coordinate: north(of: downtown, meters: 100)))
        #expect(service.checkProximity(currentCoord: downtown, heading: 0) != nil)
        service.dismissReport(report)
        #expect(service.checkProximity(currentCoord: downtown, heading: 0) == nil)
        #expect(service.fetchActiveReports().isEmpty)
    }

    @Test("Confirming a report bumps the count and resets the decay timer")
    func confirmBumpsCount() throws {
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let service = try makeService(now: { clock })
        let report = try #require(service.reportCamera(kind: .mobileSpeedTrap, coordinate: downtown))
        clock = clock.addingTimeInterval(3_600)
        service.confirmReport(report)
        #expect(report.confirmationCount == 1)
        #expect(report.lastConfirmedAt == clock)
    }

    @Test("A confirmed-recently mobile trap survives the sweep (decay timer reset)")
    func confirmKeepsMobileTrapAlive() throws {
        var clock = Date(timeIntervalSince1970: 3_000_000)
        let service = try makeService(now: { clock })
        let trap = try #require(service.reportCamera(kind: .mobileSpeedTrap, coordinate: downtown))

        // Drive 5 hours, reconfirm, then drive 5 more (10h total since creation
        // but only 5h since last confirm -> still inside the 6h window).
        clock = clock.addingTimeInterval(5 * 3_600)
        service.confirmReport(trap)
        clock = clock.addingTimeInterval(5 * 3_600)
        let deleted = service.sweepExpiredReports()
        #expect(deleted == 0)
        #expect(service.fetchActiveReports().count == 1)
    }

    @Test("Sweep hard-deletes a soft-expired mobile trap once past its window")
    func sweepCollectsSoftExpired() throws {
        var clock = Date(timeIntervalSince1970: 4_000_000)
        let service = try makeService(now: { clock })
        let trap = try #require(service.reportCamera(kind: .mobileSpeedTrap, coordinate: downtown))
        service.dismissReport(trap) // soft-expire now
        #expect(service.fetchActiveReports().isEmpty) // hidden immediately

        // Still present as a row until past the decay window.
        #expect(service.sweepExpiredReports() == 0)
        clock = clock.addingTimeInterval(7 * 3_600)
        #expect(service.sweepExpiredReports() == 1)
    }

    @Test("Sweep removes stale mobile traps but keeps fixed cameras")
    func sweepHonorsKindWindows() throws {
        var clock = Date(timeIntervalSince1970: 2_000_000)
        let service = try makeService(now: { clock })
        service.reportCamera(kind: .mobileSpeedTrap, coordinate: downtown)
        service.reportCamera(kind: .speedCamera, coordinate: east(of: downtown, meters: 500))

        // Advance 7 hours: past the 6h mobile window, well within the fixed window.
        clock = clock.addingTimeInterval(7 * 3_600)
        let deleted = service.sweepExpiredReports()
        #expect(deleted == 1)
        let remaining = service.fetchActiveReports()
        #expect(remaining.count == 1)
        #expect(remaining.first?.kind == .speedCamera)
    }
}

// MARK: - Engine debounce (one alert per camera per session)

@Suite("NavigationEngine speed-camera alert debounce")
@MainActor
struct CameraAlertDebounceTests {

    /// North-running straight route from (33, -117), ~111m per 0.001 deg.
    private func straightRoute(segments: Int) -> [CLLocationCoordinate2D] {
        (0...segments).map { CLLocationCoordinate2D(latitude: 33.0 + Double($0) * 0.001, longitude: -117.0) }
    }

    private func silentSteps(along polyline: [CLLocationCoordinate2D]) -> [NavStep] {
        [
            NavStep(instruction: "", distance: 1000, coordinate: polyline.first ?? CLLocationCoordinate2D(), maneuverSymbol: "arrow.up"),
            NavStep(instruction: "", distance: 0, coordinate: polyline.last ?? CLLocationCoordinate2D(), maneuverSymbol: "flag.fill"),
        ]
    }

    private func fix(lat: Double, lon: Double, t: TimeInterval) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
            altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: -1, courseAccuracy: -1, speed: 13, speedAccuracy: 1,
            timestamp: Date(timeIntervalSince1970: 1_750_000_000 + t)
        )
    }

    @Test("A single camera fires the approach callback exactly once")
    func firesOncePerCamera() {
        let engine = NavigationEngine()
        let polyline = straightRoute(segments: 20)
        engine.startNavigation(polyline: polyline, steps: silentSteps(along: polyline))

        let camera = alert("cam-1", .speedCamera, at: CLLocationCoordinate2D(latitude: 33.005, longitude: -117.0))
        engine.speedCameraProvider = { _, _ in [camera] }
        var fireCount = 0
        engine.onSpeedCameraApproaching = { _ in fireCount += 1 }

        // Several consecutive fixes while the same camera stays in range.
        for i in 0..<5 {
            engine.updateLocation(fix(lat: 33.001 + Double(i) * 0.0005, lon: -117.0, t: Double(i)))
        }
        #expect(fireCount == 1)
    }

    @Test("Standing at a light, the distance to the camera holds still")
    func distanceHoldsWhileStanding() {
        let engine = NavigationEngine()
        let polyline = straightRoute(segments: 20)
        engine.startNavigation(polyline: polyline, steps: silentSteps(along: polyline))
        let spot = CLLocationCoordinate2D(latitude: 33.005, longitude: -117.0)
        var meters = 140.0
        engine.speedCameraProvider = { _, _ in
            [SpeedCameraAlert(alertID: "cam-1", kind: .speedCamera, coordinate: spot, distanceMeters: meters)]
        }
        func stand(from: Int, to: Int) {
            for second in from..<to {
                engine.updateLocation(CLLocation(
                    coordinate: CLLocationCoordinate2D(latitude: 33.002, longitude: -117.0), altitude: 0,
                    horizontalAccuracy: 5, verticalAccuracy: 5, course: 0, speed: 0,
                    timestamp: Date(timeIntervalSince1970: 1_750_000_000 + Double(second))
                ))
            }
        }
        stand(from: 0, to: 5)
        #expect(engine.approachingCamera?.distanceMeters == 140)
        meters = 132
        stand(from: 5, to: 7)
        #expect(engine.approachingCamera?.distanceMeters == 140)
        meters = 120
        stand(from: 7, to: 8)
        #expect(engine.approachingCamera?.distanceMeters == 120)
    }

    @Test("The approaching-camera banner state tracks and clears with range")
    func bannerStateTracksRange() {
        let engine = NavigationEngine()
        let polyline = straightRoute(segments: 20)
        engine.startNavigation(polyline: polyline, steps: silentSteps(along: polyline))

        var current: SpeedCameraAlert? = alert("cam-1", .redLightCamera, at: CLLocationCoordinate2D(latitude: 33.005, longitude: -117.0))
        engine.speedCameraProvider = { _, _ in current.map { [$0] } ?? [] }

        engine.updateLocation(fix(lat: 33.002, lon: -117.0, t: 0))
        #expect(engine.approachingCamera?.alertID == "cam-1")

        // Camera passed — provider returns nil; banner clears.
        current = nil
        engine.updateLocation(fix(lat: 33.006, lon: -117.0, t: 1))
        #expect(engine.approachingCamera == nil)
    }

    @Test("Muted driver near a pothole: the condition ahead is published for the screen, then clears once passed")
    func roadConditionIsPublished() {
        let engine = NavigationEngine()
        let polyline = straightRoute(segments: 20)
        engine.startNavigation(polyline: polyline, steps: silentSteps(along: polyline))

        let pothole = RoadConditionSnapshot(
            kind: .pothole, coordinate: CLLocationCoordinate2D(latitude: 33.005, longitude: -117.0)
        )
        var ahead = [pothole]
        engine.roadConditionProvider = { _, _ in ahead }

        engine.updateLocation(fix(lat: 33.002, lon: -117.0, t: 0))
        #expect(engine.approachingRoadCondition?.id == pothole.id)

        ahead = []
        engine.updateLocation(fix(lat: 33.0025, lon: -117.0, t: 1))
        #expect(engine.approachingRoadCondition == nil)
    }

    @Test("Two distinct cameras each fire once")
    func distinctCamerasEachFire() {
        let engine = NavigationEngine()
        let polyline = straightRoute(segments: 20)
        engine.startNavigation(polyline: polyline, steps: silentSteps(along: polyline))

        let camA = alert("cam-A", .speedCamera, at: CLLocationCoordinate2D(latitude: 33.004, longitude: -117.0))
        let camB = alert("cam-B", .speedCamera, at: CLLocationCoordinate2D(latitude: 33.010, longitude: -117.0))
        var current: SpeedCameraAlert? = camA
        engine.speedCameraProvider = { _, _ in current.map { [$0] } ?? [] }
        var fired: [String] = []
        engine.onSpeedCameraApproaching = { fired.append($0.alertID) }

        engine.updateLocation(fix(lat: 33.003, lon: -117.0, t: 0))
        engine.updateLocation(fix(lat: 33.0035, lon: -117.0, t: 1))
        current = camB
        engine.updateLocation(fix(lat: 33.009, lon: -117.0, t: 2))
        engine.updateLocation(fix(lat: 33.0095, lon: -117.0, t: 3))

        #expect(fired == ["cam-A", "cam-B"])
    }

    @Test("Debounce resets on a new navigation session")
    func debounceResetsOnRestart() {
        let engine = NavigationEngine()
        let polyline = straightRoute(segments: 20)
        let camera = alert("cam-1", .speedCamera, at: CLLocationCoordinate2D(latitude: 33.005, longitude: -117.0))
        engine.speedCameraProvider = { _, _ in [camera] }
        var fireCount = 0
        engine.onSpeedCameraApproaching = { _ in fireCount += 1 }

        engine.startNavigation(polyline: polyline, steps: silentSteps(along: polyline))
        engine.updateLocation(fix(lat: 33.002, lon: -117.0, t: 0))
        #expect(fireCount == 1)

        // Fresh session re-arms the same camera.
        engine.startNavigation(polyline: polyline, steps: silentSteps(along: polyline))
        engine.updateLocation(fix(lat: 33.002, lon: -117.0, t: 10))
        #expect(fireCount == 2)
    }
}

// MARK: - Alert tone duck lifecycle

/// Guards the duck lifecycle around the camera tone: a failed playback START
/// must NOT leave media permanently ducked. `play()` ducks media via
/// `AudioDuckingService` before starting the player; if the player never starts
/// (AVAudioPlayer.play() returns false WITHOUT throwing, or the init throws),
/// neither the AVAudioPlayerDelegate completion nor a thrown error fires, so the
/// duck has to be released inline. We exercise that by injecting a playback
/// closure that simulates a failed start and asserting no `.alert` duck lingers.
@MainActor
@Suite("SpeedCameraAlertTone duck lifecycle")
struct SpeedCameraAlertToneTests {

    /// Run `body` with a known-clean alert duck state, restoring the prior state
    /// afterward so these tests don't bleed into each other or the rest of the
    /// suite (the ducking service is a shared singleton).
    private func withCleanDuckState(_ body: () -> Void) {
        let hadAlert = AudioDuckingService.shared.activeClasses.contains(.alert)
        AudioDuckingService.shared.deactivateAlert()
        body()
        if hadAlert { AudioDuckingService.shared.activateForAlert() }
        else { AudioDuckingService.shared.deactivateAlert() }
    }

    @Test("A failed playback start leaves no lingering alert duck")
    func failedStartUnducks() {
        withCleanDuckState {
            // Simulate play() failing to start: the start closure yields no player.
            let tone = SpeedCameraAlertTone(startPlayback: { _ in nil })
            #expect(!AudioDuckingService.shared.activeClasses.contains(.alert))

            tone.play()

            // The duck taken inside play() must have been released — the user's
            // media is not held down forever.
            #expect(!AudioDuckingService.shared.activeClasses.contains(.alert))
        }
    }

    @Test("A successful start holds the duck until the tone ends")
    func successfulStartHoldsDuck() {
        withCleanDuckState {
            // A real (unstarted) player stands in for a started playback.
            guard let data = SpeedCameraAlertTone.makeChimeWAV(),
                  let realPlayer = try? AVAudioPlayer(data: data) else {
                Issue.record("Could not build a stand-in player")
                return
            }
            let tone = SpeedCameraAlertTone(startPlayback: { _ in realPlayer })

            tone.play()

            // Playback "started", so the alert duck is held for the tone's
            // duration (released later by the AVAudioPlayerDelegate completion).
            #expect(AudioDuckingService.shared.activeClasses.contains(.alert))

            // Clean up the duck we intentionally held.
            AudioDuckingService.shared.deactivateAlert()
        }
    }
}
