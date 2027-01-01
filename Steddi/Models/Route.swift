import Foundation
import SwiftData

@Model
final class Route {
    var id: UUID
    var rank: Int                    // 0 = preferred, 1 = fallback 1, etc.
    var name: String?                // Optional user label, e.g. "Back roads", "Bridge way"
    /// Made from its roads by `RouteNames`; shown only while `name` is empty.
    var autoName: String?
    var encodedPolyline: String      // Encoded polyline geometry from Map Matching
    var encodedSteps: String?        // JSON-encoded turn-by-turn steps (saved at planning time)
    var distanceMeters: Double?
    var typicalDurationSeconds: Double?
    var createdAt: Date
    /// How this route was created. Persisted as the enum's raw value (mirrors
    /// `RoadCondition.kindRaw`) so SwiftData stores a plain string and an unknown
    /// future value degrades to `.recorded` instead of failing the whole row's
    /// decode — `RouteSource.suggested` is explicitly a future case, so this
    /// guards the enum most likely to evolve.
    ///
    /// `originalName: "source"` + a declared default keep lightweight migration
    /// data-preserving: this column was renamed from a previously-shipped stored
    /// `source: RouteSource` (commit 24c7c8a). Without the rename hint, lightweight
    /// migration would see `source` dropped and a new required `sourceRaw` added,
    /// blanking every existing route's source; with it, SwiftData maps the old
    /// `source` column straight onto `sourceRaw`. The default is the value
    /// lightweight migration stamps onto any row that somehow lacks the column, so
    /// the open can never abort on a missing non-optional attribute.
    @Attribute(originalName: "source") var sourceRaw: String = RouteSource.recorded.rawValue
    /// Which way this route goes. Raw-valued for the same forward-compat reason
    /// as `sourceRaw`; unknown values degrade to `.originToDestination`.
    ///
    /// `originalName: "direction"` + a declared default carry the previously-shipped
    /// stored `direction: CommuteDirection` (renamed in commit 24c7c8a) forward,
    /// so a saved return-trip route keeps its `destinationToOrigin` direction across
    /// the upgrade instead of silently flipping to the default.
    @Attribute(originalName: "direction") var directionRaw: String = CommuteDirection.originToDestination.rawValue

    /// Typed accessor over `sourceRaw`. Unknown raw values resolve to `.recorded`.
    var source: RouteSource {
        get { RouteSource(rawValue: sourceRaw) ?? .recorded }
        set { sourceRaw = newValue.rawValue }
    }

    /// Typed accessor over `directionRaw`. Unknown raw values resolve to
    /// `.originToDestination`.
    var direction: CommuteDirection {
        get { CommuteDirection(rawValue: directionRaw) ?? .originToDestination }
        set { directionRaw = newValue.rawValue }
    }

    var commute: Commute?

    @Relationship(deleteRule: .cascade)
    var noGoZones: [NoGoZone]?

    /// Remembered road surface / construction conditions on this route.
    /// Cascade-deletes with the route: forgetting a route forgets its conditions.
    @Relationship(deleteRule: .cascade, inverse: \RoadCondition.route)
    var roadConditions: [RoadCondition]?

    /// `WayAround`s as JSON: parts of this route the driver has been going around.
    var waysAroundData: Data?

    /// Whether this route overrides global no-go zones
    var overridesGlobalNoGoZones: Bool = false

    init(
        rank: Int,
        encodedPolyline: String,
        name: String? = nil,
        distanceMeters: Double? = nil,
        typicalDurationSeconds: Double? = nil,
        source: RouteSource = .recorded,
        direction: CommuteDirection = .originToDestination
    ) {
        self.id = UUID()
        self.rank = rank
        self.name = name
        self.encodedPolyline = encodedPolyline
        self.distanceMeters = distanceMeters
        self.typicalDurationSeconds = typicalDurationSeconds
        self.createdAt = Date()
        self.sourceRaw = source.rawValue
        self.directionRaw = direction.rawValue
        self.overridesGlobalNoGoZones = false
    }
}

/// A maneuver saved with the route. JSON-encodable for storage.
struct SavedStep: Codable {
    static let currentVersion = 2
    /// Raise when the turns built from roads get better, so saved routes are rebuilt.
    static let roadTurns = 2

    let instruction: String
    let distance: Double
    let latitude: Double
    let longitude: Double
    let maneuverSymbol: String
    /// Planned seconds for the lead-up leg.
    var duration: Double?
    /// 2: the maneuver happens at the coordinate and `distance` is its lead-up. Absent on older blobs.
    var v: Int?
    /// Raw values, so one written by a later version reads as unknown instead of losing the route's turns.
    var kind: String?
    var side: String?
    var roadAfter: String?
    var trait: String?
    /// `roadTurns` when the turns were built from the roads themselves.
    var roads: Int?

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var toNavStep: NavStep {
        NavStep(
            instruction: instruction, distance: distance, coordinate: coordinate,
            maneuverSymbol: maneuverSymbol, duration: duration,
            kind: kind.flatMap(ManeuverKind.init(rawValue:)), side: side.flatMap(ManeuverSide.init(rawValue:)),
            roadAfter: roadAfter, trait: trait.flatMap(ManeuverTrait.init(rawValue:))
        )
    }

    init(_ step: NavStep) {
        self.init(
            instruction: step.instruction, distance: step.distance,
            coordinate: step.coordinate, maneuverSymbol: step.maneuverSymbol
        )
        duration = step.duration
        kind = step.kind?.rawValue
        side = step.side?.rawValue
        roadAfter = step.roadAfter
        trait = step.trait?.rawValue
    }

    init(from directionsStep: DirectionsStep) {
        self.instruction = directionsStep.instructions
        self.distance = directionsStep.distance
        self.latitude = directionsStep.coordinate.latitude
        self.longitude = directionsStep.coordinate.longitude
        self.maneuverSymbol = directionsStep.maneuverType
        self.duration = directionsStep.duration
        self.kind = directionsStep.kind?.rawValue
        self.side = directionsStep.side?.rawValue
        self.roadAfter = directionsStep.roadAfter
        self.trait = directionsStep.trait?.rawValue
        self.v = Self.currentVersion
    }

    init(instruction: String, distance: Double, coordinate: CLLocationCoordinate2D, maneuverSymbol: String) {
        self.instruction = instruction
        self.distance = distance
        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude
        self.maneuverSymbol = maneuverSymbol
        self.v = Self.currentVersion
    }
}

import CoreLocation

extension Route {
    /// The saved maneuvers, or nil when there are none usable and the caller should build them from geometry.
    var savedNavSteps: [NavStep]? {
        guard let json = encodedSteps, let data = json.data(using: .utf8) else { return nil }
        guard let savedSteps = try? JSONDecoder().decode([SavedStep].self, from: data) else { return nil }
        let steps = SavedStepMigration.navSteps(
            from: savedSteps,
            polyline: PolylineEncoder.decode(encodedPolyline, precision: 6)
        )
        return steps.isEmpty ? nil : steps
    }

    /// Which version of the road-built turns this route carries; nil for turns from anywhere else.
    var roadTurnsVersion: Int? {
        guard let data = encodedSteps?.data(using: .utf8) else { return nil }
        return (try? JSONDecoder().decode([SavedStep].self, from: data))?.first?.roads
    }

    /// Encode steps as JSON for storage.
    static func encodeSteps(_ directionsSteps: [DirectionsStep]) -> String? {
        encode(directionsSteps.map { SavedStep(from: $0) })
    }

    static func encodeNavSteps(_ steps: [NavStep]) -> String? {
        encode(steps.map(SavedStep.init(_:)))
    }

    static func encodeRoadTurns(_ maneuvers: [Maneuver]) -> String? {
        encode(maneuvers.map {
            var step = SavedStep($0.navStep)
            step.roads = SavedStep.roadTurns
            return step
        })
    }

    /// Keeps the turns it has when the new ones cannot be stored.
    func useRoadTurns(_ turns: [Maneuver]) {
        guard let encoded = Self.encodeRoadTurns(turns) else { return }
        let previous = encodedSteps
        encodedSteps = encoded
        if autoName == nil, let commute { RouteNames.refresh(commute, direction) }
        do {
            try modelContext?.save()
        } catch {
            encodedSteps = previous
            print("[STEDDI-ROUTES] could not store turns: \(error.localizedDescription)")
        }
    }

    private static func encode(_ saved: [SavedStep]) -> String? {
        guard let data = try? JSONEncoder().encode(saved) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Brings step blobs saved by earlier versions to the current shape. Old blobs carry no producer
/// tag, so the producer is recognized by what it wrote.
enum SavedStepMigration {

    enum LegacyShape: Equatable {
        /// MapKit steps: an empty first step, bounding-box centres as positions, lead-up distances.
        case mapKit
        /// OSRM or road-graph steps: maneuver positions, each distance the leg AFTER the maneuver.
        case maneuverAtStart
        /// Geometry-built steps with zero-length turns; rebuilt from the polyline.
        case geometry
    }

    static func navSteps(from saved: [SavedStep], polyline: [CLLocationCoordinate2D]) -> [NavStep] {
        guard !saved.isEmpty else { return [] }
        if saved.allSatisfy({ $0.v == SavedStep.currentVersion }) {
            return dropMidRouteArrivals(saved.filter { !$0.instruction.isEmpty }.map(\.toNavStep))
        }
        switch legacyShape(of: saved) {
        case .mapKit: return fromMapKit(saved, polyline: polyline)
        case .maneuverAtStart: return fromManeuverAtStart(saved)
        case .geometry: return []
        }
    }

    static func legacyShape(of saved: [SavedStep]) -> LegacyShape {
        guard let first = saved.first else { return .geometry }
        if first.instruction.isEmpty { return .mapKit }
        let zeroLengthTurn = saved.dropFirst().dropLast().contains { $0.distance == 0 && !isArrival($0) }
        if zeroLengthTurn { return .geometry }
        if ManeuverText.kind(of: first.instruction, symbol: first.maneuverSymbol) == .depart, first.distance > 0 {
            return .maneuverAtStart
        }
        return .geometry
    }

    /// MapKit step lengths sum to the route length, so each maneuver sits at the running total
    /// of the lengths, scaled onto the saved polyline.
    private static func fromMapKit(_ saved: [SavedStep], polyline: [CLLocationCoordinate2D]) -> [NavStep] {
        let cumulative = RouteGeometry.cumulativeDistances(polyline)
        let stepTotal = saved.reduce(0) { $0 + $1.distance }
        guard polyline.count >= 2, let length = cumulative.last, length > 0, stepTotal > 0 else { return [] }
        let scale = length / stepTotal
        guard scale > 0.8, scale < 1.25 else { return [] }

        var steps: [NavStep] = []
        var running = 0.0
        var carried = 0.0
        for (index, step) in saved.enumerated() {
            running += step.distance
            let isLast = index == saved.count - 1
            if step.instruction.isEmpty || ManeuverText.isNotice(step.instruction) || (!isLast && isArrival(step)) {
                carried += step.distance
                continue
            }
            guard let coordinate = RouteGeometry.coordinate(
                atDistance: running * scale, polyline: polyline, cumulative: cumulative
            ) else { continue }
            let kind = ManeuverText.kind(of: step.instruction)
            steps.append(NavStep(
                instruction: step.instruction,
                distance: (step.distance + carried) * scale,
                coordinate: coordinate,
                maneuverSymbol: ManeuverText.symbol(kind: kind, side: ManeuverText.side(of: step.instruction))
            ))
            carried = 0
        }
        return steps
    }

    /// Positions are already the maneuver points; each maneuver takes the previous step's length as its lead-up.
    private static func fromManeuverAtStart(_ saved: [SavedStep]) -> [NavStep] {
        var steps: [NavStep] = []
        var lead = 0.0
        for (index, step) in saved.enumerated() {
            let isLast = index == saved.count - 1
            if step.instruction.isEmpty || (!isLast && isArrival(step)) {
                lead += step.distance
                continue
            }
            steps.append(NavStep(
                instruction: step.instruction, distance: lead,
                coordinate: step.coordinate, maneuverSymbol: step.maneuverSymbol
            ))
            lead = step.distance
        }
        return steps
    }

    private static func dropMidRouteArrivals(_ steps: [NavStep]) -> [NavStep] {
        var result: [NavStep] = []
        var carried = 0.0
        for (index, step) in steps.enumerated() {
            if index < steps.count - 1,
               (step.kind ?? ManeuverText.kind(of: step.instruction, symbol: step.maneuverSymbol)) == .arrive {
                carried += step.distance
                continue
            }
            result.append(carried > 0 ? step.lengthened(by: carried) : step)
            carried = 0
        }
        return result
    }

    private static func isArrival(_ step: SavedStep) -> Bool {
        ManeuverText.kind(of: step.instruction, symbol: step.maneuverSymbol) == .arrive
    }
}

enum RouteSource: String, Codable {
    case recorded   // "Drive it" — GPS trace snapped via Map Matching
    case planned    // "Draw/plan it" — manually created on map
    case suggested  // System-suggested from repeated pattern (future)
}

enum CommuteDirection: String, Codable {
    case originToDestination
    case destinationToOrigin

    var opposite: CommuteDirection {
        self == .originToDestination ? .destinationToOrigin : .originToDestination
    }
}
