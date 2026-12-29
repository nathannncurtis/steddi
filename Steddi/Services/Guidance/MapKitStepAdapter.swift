import Foundation
import CoreLocation
import MapKit

/// One MKRoute.Step as plain values, so the adapter can be driven by recorded fixtures.
struct MapKitStepInput {
    let instructions: String
    let distance: Double
    let points: [CLLocationCoordinate2D]
}

/// The single MapKit adapter. An MKRoute.Step's instruction is the maneuver at the END of its own
/// polyline, so each maneuver sits on the step's last point and the step length is its lead-up.
enum MapKitStepAdapter {

    static func inputs(from route: MKRoute) -> [MapKitStepInput] {
        route.steps.map { step in
            MapKitStepInput(
                instructions: step.instructions,
                distance: step.distance,
                points: NavigationEngine.extractCoordinates(from: step.polyline)
            )
        }
    }

    static func navSteps(from route: MKRoute) -> [NavStep] {
        navSteps(from: inputs(from: route))
    }

    /// Empty steps and notices such as "Prepare to park your car" are not maneuvers; their length
    /// joins the lead-up of the maneuver that follows.
    static func navSteps(from steps: [MapKitStepInput]) -> [NavStep] {
        var result: [NavStep] = []
        var carried = 0.0
        for step in steps {
            let text = step.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !ManeuverText.isNotice(text), let point = step.points.last else {
                carried += step.distance
                continue
            }
            let kind = ManeuverText.kind(of: text)
            result.append(NavStep(
                instruction: text,
                distance: step.distance + carried,
                coordinate: point,
                maneuverSymbol: ManeuverText.symbol(kind: kind, side: ManeuverText.side(of: text))
            ))
            carried = 0
        }
        return result
    }
}
