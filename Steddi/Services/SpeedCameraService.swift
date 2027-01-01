import Foundation
import SwiftData
import CoreLocation
import Observation
import os

private let speedCameraLog = Logger(subsystem: "to.nathancurtis.steddi", category: "SpeedCamera")

/// How an alert reaches the driver.
enum AlertClass: Equatable, Sendable {
    /// The full callout: voice, plus the tone where the kind has one.
    case speak
    /// Tone and buzz without words.
    case tone
    /// The full card without a sound.
    case cardOnly
    /// A small card without a sound.
    case iconOnly
}

/// An enforcement camera from OpenStreetMap.
struct SpeedCameraNode: Codable, Equatable {
    let nodeID: Int
    let kind: CameraReportKind
    let lat: Double
    let lon: Double
    /// Direction of the traffic it checks, when the map says so.
    var travelBearing: Double? = nil
    /// Direction the lens points. Front and rear cameras point opposite ways, so only its axis is used.
    var facing: Double? = nil

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
}

/// A camera ahead of the car, whether mapped or reported.
struct SpeedCameraAlert: Equatable {
    /// `osm-<node>` or `report-<uuid>`.
    let alertID: String
    let kind: CameraReportKind
    let coordinate: CLLocationCoordinate2D
    /// Meters of road left to the camera.
    let distanceMeters: CLLocationDistance
    var alertClass: AlertClass = .speak
    /// Other cameras at the same light, covered by this one alert.
    var others: [String] = []
    /// The light is watched for speed and for red at once.
    var checksSpeedAndRed = false

    var allIDs: [String] { [alertID] + others }

    /// "Red light camera", or both kinds when they stand together.
    var name: String { checksSpeedAndRed ? "Speed and red light cameras" : kind.spokenName }

    static func == (lhs: SpeedCameraAlert, rhs: SpeedCameraAlert) -> Bool {
        lhs.alertID == rhs.alertID
            && lhs.kind == rhs.kind
            && lhs.coordinate.latitude == rhs.coordinate.latitude
            && lhs.coordinate.longitude == rhs.coordinate.longitude
            && lhs.distanceMeters == rhs.distanceMeters
            && lhs.alertClass == rhs.alertClass
            && lhs.others == rhs.others
            && lhs.checksSpeedAndRed == rhs.checksSpeedAndRed
    }
}

/// Speed and red-light cameras along the route, from OpenStreetMap and from the driver's own
/// reports. Each is placed on the route once, so a lookup only compares distances along it.
@Observable
@MainActor
final class SpeedCameraService {
    static let shared = SpeedCameraService(
        queue: .shared,
        refusals: .shared,
        networkReturns: { NetworkReturns.shared.count },
        files: RoadFiles.shared
    )

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// Route whose mapped cameras are available, nil until any part of it has loaded.
    private(set) var loadedRouteKey: String?
    var isPrefetching: Bool { loader.isLoading }
    var retryTask: Task<Void, Never>? { loader.retryTask }

    private let loader: CorridorLoader<SpeedCameraNode>
    private let now: () -> Date

    /// nil until `configure(container:)`.
    @ObservationIgnored private var context: ModelContext?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var osmCameras: [SpeedCameraNode] = []
    @ObservationIgnored private var projector: RouteProjector?
    /// Cameras on the current route, in travel order.
    @ObservationIgnored private var placed: [PlacedCamera] = []
    /// When the next report ages out and `placed` has to be rebuilt.
    @ObservationIgnored private var nextExpiry: Date?
    @ObservationIgnored private var lastReport: LastReport?

    private struct LastReport {
        let id: UUID
        let kind: CameraReportKind
        let coordinate: CLLocationCoordinate2D
        let bearing: Double?
        let time: Date
        /// False when it only confirmed a report from an earlier drive.
        let isNew: Bool
    }

    init(
        transport: @escaping Transport = { try await URLSession.shared.data(for: $0) },
        cacheDirectory: URL? = nil,
        now: @escaping () -> Date = { Date() },
        queue: OverpassQueue? = nil,
        refusals: OverpassRefusals? = nil,
        networkReturns: @escaping @MainActor () -> Int = { 0 },
        files: RoadFiles? = nil
    ) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.loader = CorridorLoader(
            source: .init(
                version: 2,
                cachesEmpty: true,
                query: { SpeedCameraService.overpassQuery(for: $0) },
                parse: { try SpeedCameraService.parseOverpassResponse($0) }
            ),
            transport: transport,
            cacheDirectory: cacheDirectory
                ?? caches.appendingPathComponent("SpeedCameras", isDirectory: true),
            now: now,
            queue: queue,
            refusals: refusals,
            networkReturns: networkReturns,
            files: files
        )
        self.now = now
    }

    func configure(container: ModelContainer) {
        context = ModelContext(container)
        placeCameras()
    }

    var testContext: ModelContext? { context }

    // MARK: - Route

    /// Follow a route. Reported cameras work at once; mapped ones appear piece by piece, and
    /// pieces that failed are retried from the lookups while the drive goes on.
    func prefetchOSMCameras(for polyline: [CLLocationCoordinate2D], routeKey: String) async {
        guard polyline.count >= 2 else { return }
        self.generation += 1
        let generation = self.generation
        let previous = osmCameras
        projector = RouteProjector(polyline: polyline)
        loadedRouteKey = nil
        placeCameras()
        await loader.load(polyline) { [weak self] in
            self?.publish(routeKey: routeKey, previous: previous, generation: generation)
        }
    }

    private func publish(routeKey: String, previous: [SpeedCameraNode], generation: Int) {
        guard generation == self.generation else { return }
        let loaded = loader.loaded
        // Cameras from the last route keep covering roads whose own piece is still missing.
        let isComplete = loader.pieces.allSatisfy { loaded[$0.key] != nil }
        let cameras = loaded.values.flatMap { $0 } + (isComplete ? [] : previous)
        osmCameras = Array(Dictionary(cameras.map { ($0.nodeID, $0) }) { first, _ in first }.values)
        loadedRouteKey = loaded.isEmpty ? nil : routeKey
        placeCameras()
    }

    /// Replace the mapped cameras, without a route.
    func loadOSMCameras(_ cameras: [SpeedCameraNode], routeKey: String) {
        self.generation += 1
        projector = nil
        osmCameras = cameras
        loadedRouteKey = routeKey
        placeCameras()
    }

    // MARK: - Reports

    /// Save a camera the driver reported. Reporting one that is already saved confirms it, and
    /// another kind right after the first corrects it at the place first meant.
    @discardableResult
    func reportCamera(
        kind: CameraReportKind,
        coordinate: CLLocationCoordinate2D,
        heading: Double? = nil,
        note: String? = nil
    ) -> CameraReport? {
        guard let context else { return nil }
        let time = now()
        var coordinate = coordinate
        var bearing = heading ?? routeBearing(at: coordinate)
        let recent = lastReport.flatMap {
            (0...SpeedCameraTuning.correctionSeconds).contains(time.timeIntervalSince($0.time)) ? $0 : nil
        }
        if let last = recent, last.kind != kind {
            coordinate = last.coordinate
            bearing = last.bearing
            if last.isNew, let wrong = fetchActiveReports().first(where: { $0.id == last.id }) { dismissReport(wrong) }
        }
        func remember(_ report: CameraReport, isNew: Bool) {
            lastReport = LastReport(
                id: report.id, kind: kind, coordinate: coordinate, bearing: bearing, time: time, isNew: isNew
            )
        }
        if let known = fetchActiveReports().first(where: {
            $0.kind == kind
                && RouteGeometry.haversineDistance(from: $0.coordinate, to: coordinate)
                    <= SpeedCameraTuning.sameReportMeters
                && Self.sameDirection($0.travelBearing, bearing)
        }) {
            if known.travelBearing == nil { known.travelBearing = bearing }
            confirmReport(known)
            remember(known, isNew: recent?.id == known.id && recent?.isNew == true)
            return known
        }
        let report = CameraReport(
            kind: kind,
            coordinate: coordinate,
            travelBearing: bearing,
            source: .userReport,
            note: note,
            createdAt: time
        )
        remember(report, isNew: true)
        context.insert(report)
        save(context)
        placeCameras()
        return report
    }

    private func routeBearing(at coordinate: CLLocationCoordinate2D) -> Double? {
        var probe = projector
        guard let hit = probe?.project(coordinate),
              hit.perpendicularDistance <= SpeedCameraTuning.roadRadiusMeters else { return nil }
        return probe?.bearing(atDistance: hit.distanceAlongRoute)
    }

    private nonisolated static func sameDirection(_ a: Double?, _ b: Double?) -> Bool {
        guard let a, let b else { return true }
        return OSMSpeedLimitService.signedBearingDelta(a, b) <= SpeedCameraTuning.directionToleranceDegrees
    }

    /// Still there: restart its expiry.
    func confirmReport(_ report: CameraReport) {
        report.lastConfirmedAt = now()
        report.confirmationCount += 1
        report.status = .active
        persistMutation(of: report)
    }

    /// Gone: stop alerting now. The row is deleted by the next sweep past its window.
    func dismissReport(_ report: CameraReport) {
        if lastReport?.id == report.id { lastReport = nil }
        report.status = .expired
        persistMutation(of: report)
    }

    /// Reports that still alert, newest first.
    func fetchActiveReports() -> [CameraReport] {
        guard let context else { return [] }
        let descriptor = FetchDescriptor<CameraReport>(
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        let all = (try? context.fetch(descriptor)) ?? []
        let time = now()
        return all.filter { $0.status == .active && time < Self.expiry(of: $0) }
    }

    private static func expiry(of report: CameraReport) -> Date {
        report.lastConfirmedAt.addingTimeInterval(CameraReportDecay.expirySeconds(for: report.kind))
    }

    /// Delete reports past their window. Run at launch.
    @discardableResult
    func sweepExpiredReports() -> Int {
        guard let context else { return 0 }
        let reference = now()
        let descriptor = FetchDescriptor<CameraReport>()
        guard let all = try? context.fetch(descriptor), !all.isEmpty else { return 0 }
        let stale = all.filter { report in
            let age = reference.timeIntervalSince(report.lastConfirmedAt)
            return age > CameraReportDecay.expirySeconds(for: report.kind)
        }
        guard !stale.isEmpty else { return 0 }
        for report in stale { context.delete(report) }
        save(context)
        placeCameras()
        speedCameraLog.info("Swept \(stale.count) expired camera reports")
        return stale.count
    }

    // MARK: - Lookup

    /// Every camera on the road ahead within alert range, nearest first. Without a route the
    /// road ahead is a straight line along `heading`.
    func camerasAhead(currentCoord: CLLocationCoordinate2D, heading: Double?) -> [SpeedCameraAlert] {
        if let nextExpiry, now() >= nextExpiry { placeCameras() }

        if let hit = projector?.project(currentCoord) {
            loader.retryIfDue(from: hit.distanceAlongRoute)
            if hit.perpendicularDistance <= SpeedCameraTuning.onRouteMeters {
                return Self.alerts(in: placed, from: hit.distanceAlongRoute)
            }
        }
        guard let heading else { return [] }
        let end = RouteGeometry.offsetCoordinate(
            currentCoord,
            distanceMeters: SpeedCameraTuning.alertRadiusMeters + SpeedCameraTuning.groupMeters,
            bearingDegrees: heading
        )
        let line = [currentCoord, end]
        return Self.alerts(
            in: Self.place(allCameras(), on: line, cumulative: RouteGeometry.cumulativeDistances(line)),
            from: 0
        )
    }

    /// The nearest camera ahead.
    func checkProximity(currentCoord: CLLocationCoordinate2D, heading: Double?) -> SpeedCameraAlert? {
        camerasAhead(currentCoord: currentCoord, heading: heading).first
    }

    private nonisolated static func alerts(in placed: [PlacedCamera], from along: Double) -> [SpeedCameraAlert] {
        placed.compactMap { camera in
            let ahead = camera.along - along
            guard ahead > SpeedCameraTuning.passedMeters, ahead <= SpeedCameraTuning.alertRadiusMeters else {
                return nil
            }
            return SpeedCameraAlert(
                alertID: camera.id,
                kind: camera.kind,
                coordinate: camera.coordinate,
                distanceMeters: ahead,
                alertClass: .speak,
                others: camera.others,
                checksSpeedAndRed: camera.kinds.isSuperset(of: PlacedCamera.pair)
            )
        }
    }

    // MARK: - Placing cameras on the road

    private func placeCameras() {
        nextExpiry = fetchActiveReports().map { Self.expiry(of: $0) }.min()
        guard let projector else {
            placed = []
            return
        }
        placed = Self.place(
            allCameras(), on: projector.polyline, cumulative: projector.cumulativeDistances
        )
    }

    private func allCameras() -> [KnownCamera] {
        osmCameras.map {
            KnownCamera(
                id: "osm-\($0.nodeID)", kind: $0.kind, coordinate: $0.coordinate,
                travelBearing: $0.travelBearing, facing: $0.facing
            )
        } + fetchActiveReports().map {
            KnownCamera(
                id: "report-\($0.id.uuidString)", kind: $0.kind, coordinate: $0.coordinate,
                travelBearing: $0.travelBearing, facing: nil
            )
        }
    }

    /// Keep cameras that stand on this road and check this direction. One junction is often
    /// mapped as several cameras, so those that stand together count as one. A trap is its own alert.
    private nonisolated static func place(
        _ cameras: [KnownCamera],
        on polyline: [CLLocationCoordinate2D],
        cumulative: [Double]
    ) -> [PlacedCamera] {
        var found: [PlacedCamera] = []
        for camera in cameras {
            let passes = RouteCorridor.passes(
                of: camera.coordinate,
                polyline: polyline,
                cumulative: cumulative,
                within: SpeedCameraTuning.roadRadiusMeters
            )
            for pass in passes where sameDirection(camera.travelBearing, pass.bearing) {
                if let facing = camera.facing,
                   OSMSpeedLimitService.bearingDelta(facing, pass.bearing)
                    > SpeedCameraTuning.directionToleranceDegrees { continue }
                found.append(PlacedCamera(
                    id: camera.id, kind: camera.kind, coordinate: camera.coordinate, along: pass.along,
                    kinds: [camera.kind]
                ))
            }
        }
        found.sort { ($0.along, $0.id) < ($1.along, $1.id) }

        var groups: [PlacedCamera] = []
        for camera in found {
            let known = groups.firstIndex {
                ($0.kind == camera.kind || PlacedCamera.pair == [$0.kind, camera.kind])
                    && camera.along - $0.along <= SpeedCameraTuning.groupMeters
            }
            guard let known else {
                groups.append(camera)
                continue
            }
            groups[known].kinds.insert(camera.kind)
            if camera.id != groups[known].id { groups[known].others.append(camera.id) }
        }
        return groups
    }

    // MARK: - Persistence

    private func persistMutation(of report: CameraReport) {
        if let ctx = report.modelContext {
            save(ctx)
        } else {
            save(context)
        }
        placeCameras()
    }

    private func save(_ context: ModelContext?) {
        guard let context else { return }
        do {
            try context.save()
        } catch {
            speedCameraLog.error("Failed to save camera report change: \(error.localizedDescription)")
        }
    }

    // MARK: - Overpass

    /// Devices carry the position; the enforcement relation carries what is checked and in which direction.
    nonisolated static func overpassQuery(for points: [CLLocationCoordinate2D]) -> String {
        guard !points.isEmpty else { return "" }
        let clauses = RouteCorridor.coordinateLists(for: points).map { coords in
            let near = "(around:\(SpeedCameraTuning.aroundRadiusMeters),\(coords))"
            return "node\(near)[\"highway\"=\"speed_camera\"];"
                + "node\(near)[\"enforcement\"];"
                + "rel\(near)[\"type\"=\"enforcement\"];"
        }
        return "[out:json][timeout:25];(\(clauses.joined()));out body geom;"
    }

    nonisolated static func parseOverpassResponse(_ data: Data) throws -> [SpeedCameraNode] {
        let response = try JSONDecoder().decode(OverpassCameraResponse.self, from: data)
        try OverpassError.check(remark: response.remark)

        let nodes = response.elements.filter { $0.type == "node" }
        if !nodes.isEmpty, nodes.allSatisfy({ $0.lat == nil || $0.lon == nil }) {
            throw OverpassError.missingCoordinates
        }

        var cameras: [Int: SpeedCameraNode] = [:]
        for node in nodes {
            guard let lat = node.lat, let lon = node.lon, let kind = cameraKind(from: node.tags) else { continue }
            cameras[node.id] = SpeedCameraNode(
                nodeID: node.id, kind: kind, lat: lat, lon: lon,
                facing: compassBearing(node.tags?["direction"])
            )
        }

        var checks: [Int: [Check]] = [:]
        for relation in response.elements where relation.type == "relation" {
            guard let kind = cameraKind(from: relation.tags) else { continue }
            let members = relation.members ?? []
            let from = members.first { $0.role == "from" }?.coordinate
            let to = members.first { $0.role == "to" }?.coordinate
            for device in members where device.role == "device" && device.type == "node" {
                guard let coordinate = device.coordinate else { continue }
                checks[device.ref, default: []].append(Check(
                    kind: kind, coordinate: coordinate, travelBearing: travel(from: from, to: to ?? coordinate)
                ))
            }
        }
        for (id, found) in checks {
            guard let first = found.first else { continue }
            cameras[id] = SpeedCameraNode(
                nodeID: id,
                kind: found.contains { $0.kind == .redLightCamera } ? .redLightCamera : first.kind,
                lat: first.coordinate.latitude,
                lon: first.coordinate.longitude,
                travelBearing: found.allSatisfy { $0.travelBearing != nil
                    && sameDirection($0.travelBearing, first.travelBearing) } ? first.travelBearing : nil,
                facing: cameras[id]?.facing
            )
        }
        return cameras.values.sorted { $0.nodeID < $1.nodeID }
    }

    private nonisolated static func travel(
        from: CLLocationCoordinate2D?, to: CLLocationCoordinate2D
    ) -> Double? {
        guard let from, RouteGeometry.haversineDistance(from: from, to: to) >= 5 else { return nil }
        return RouteGeometry.bearing(from: from, to: to)
    }

    private nonisolated static func compassBearing(_ raw: String?) -> Double? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces).uppercased() else { return nil }
        if let degrees = Double(raw), degrees.isFinite { return RouteGeometry.normalizeBearing(degrees) }
        let points = ["N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE",
                      "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW"]
        return points.firstIndex(of: raw).map { Double($0) * 22.5 }
    }

    /// nil when the tags describe something other than a speed or red-light camera.
    nonisolated static func cameraKind(from tags: [String: String]?) -> CameraReportKind? {
        guard let tags else { return nil }
        if let enforcement = tags["enforcement"]?.lowercased() {
            if enforcement.contains("traffic_signals") || enforcement.contains("red") { return .redLightCamera }
            return enforcement.contains("speed") ? .speedCamera : nil
        }
        guard tags["highway"]?.lowercased() == "speed_camera" else { return nil }
        let checks = tags["speed_camera"]?.lowercased() ?? ""
        return checks.contains("traffic_signals") ? .redLightCamera : .speedCamera
    }
}

// MARK: - Supporting types

private struct KnownCamera {
    let id: String
    let kind: CameraReportKind
    let coordinate: CLLocationCoordinate2D
    let travelBearing: Double?
    let facing: Double?
}

private struct PlacedCamera {
    let id: String
    let kind: CameraReportKind
    let coordinate: CLLocationCoordinate2D
    /// Meters along the route.
    let along: Double
    var kinds: Set<CameraReportKind>
    var others: [String] = []

    static let pair: Set<CameraReportKind> = [.speedCamera, .redLightCamera]
}

private struct Check {
    let kind: CameraReportKind
    let coordinate: CLLocationCoordinate2D
    let travelBearing: Double?
}

private struct OverpassCameraResponse: Decodable {
    let elements: [Element]
    let remark: String?

    struct Element: Decodable {
        let type: String
        let id: Int
        let lat: Double?
        let lon: Double?
        let tags: [String: String]?
        let members: [Member]?
    }

    struct Member: Decodable {
        let type: String
        let ref: Int
        let role: String
        let lat: Double?
        let lon: Double?

        var coordinate: CLLocationCoordinate2D? {
            guard let lat, let lon else { return nil }
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
    }
}

// MARK: - Tuning

enum SpeedCameraTuning {
    /// Wider than `roadRadiusMeters` by the error of the simplified query line.
    static let aroundRadiusMeters = 40
    /// A camera stands on the road if it is this close to its centerline.
    static let roadRadiusMeters: Double = 30
    static let alertRadiusMeters: CLLocationDistance = CameraAlarm.warnMeters.upperBound
    /// Closer than this the camera is being passed.
    static let passedMeters: Double = 15
    static let groupMeters: Double = 60
    static let sameReportMeters: Double = 100
    /// A second report of another kind within this time corrects the first.
    static let correctionSeconds: TimeInterval = 30
    static let directionToleranceDegrees: Double = 60
    static let onRouteMeters: Double = 80
}
