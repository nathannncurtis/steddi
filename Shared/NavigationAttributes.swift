import ActivityKit
import Foundation

/// Compiled into both the app and the SteddiLiveActivity extension. ActivityKit matches the two
/// by type name and ContentState shape, so there is one copy.
struct NavigationAttributes: ActivityAttributes {
    enum Phase: String, Codable, Hashable {
        case navigating
        case offRoute
        case stopReached
        case arrived
    }

    enum GPSNotice: String, Codable, Hashable {
        case waiting
        case lost
    }

    struct Suggestion: Codable, Hashable {
        var routeName: String
        var minutesSaved: Int
        var expiresAt: Date
    }

    public struct ContentState: Codable, Hashable {
        var phase: Phase
        var destinationName: String
        var instruction: String
        var stepDistance: String
        var maneuverSymbol: String
        var nextManeuverSymbol: String
        var etaMinutes: Int
        var distanceRemaining: String
        var arrivalTime: String
        var roadName: String

        var tripName: String? = nil
        var legIndex: Int? = nil
        var totalLegs: Int? = nil
        /// Where the trip goes on to, while it stands at a stop.
        var nextStopName: String? = nil

        /// Minutes over (positive) or under the usual time.
        var usualDeltaMinutes: Int? = nil
        var suggestion: Suggestion? = nil
        var quiet: Bool? = nil
        /// Set while the app is running without a position.
        var gps: GPSNotice? = nil
        /// Off the route, with a new one being looked for right now.
        var isRerouting: Bool? = nil
    }
}

extension NavigationAttributes {
    static let arrivalSymbol = "mappin.and.ellipse"

    /// Routes mark the arrival with a flag; every screen draws it as a pin.
    static func shownSymbol(_ symbol: String) -> String {
        symbol == "flag.fill" ? arrivalSymbol : symbol
    }
}

extension NavigationAttributes.ContentState {
    /// What every Live Activity layout draws. Nil fields are left out of the layout.
    struct Display: Equatable {
        var symbol: String
        var headline: String
        var detail: String
        var compact: String
        var nextSymbol: String? = nil
        var duration: String? = nil
        var distance: String? = nil
        var arrival: String? = nil
        var road: String? = nil
        var leg: String? = nil
        var delta: String? = nil
    }

    func display(isStale: Bool) -> Display {
        if phase == .arrived {
            return Display(
                symbol: NavigationAttributes.arrivalSymbol, headline: "You have arrived",
                detail: destinationName, compact: "Arrived"
            )
        }
        if phase == .stopReached {
            return Display(
                symbol: "mappin.circle.fill", headline: "Stop reached",
                detail: nextStopName.map { "Next: \($0)" } ?? destinationName, compact: "Stop",
                leg: nextStopName == nil ? legText : nil
            )
        }
        if isStale {
            return Display(
                symbol: "location.slash.fill", headline: "Not updating",
                detail: "Tap to open Steddi", compact: "Paused", leg: legText
            )
        }
        if let gps, phase != .stopReached {
            return Display(
                symbol: NavigationAttributes.shownSymbol(maneuverSymbol),
                headline: gps == .lost ? "GPS signal lost" : "Waiting for GPS",
                detail: instruction, compact: "No GPS",
                duration: durationText, arrival: arrivalTime.isEmpty ? nil : "Arrive \(arrivalTime)",
                road: roadName.isEmpty ? nil : roadName, leg: legText
            )
        }
        switch phase {
        case .offRoute:
            let isRerouting = isRerouting ?? false
            return Display(
                symbol: "arrow.triangle.2.circlepath", headline: isRerouting ? "Rerouting" : "Off route",
                detail: isRerouting ? "Finding a new way to \(destinationName)" : destinationName,
                compact: isRerouting ? "Rerouting" : "Off route", leg: legText
            )
        case .navigating, .stopReached, .arrived:
            return Display(
                symbol: NavigationAttributes.shownSymbol(maneuverSymbol),
                headline: stepDistance.isEmpty ? instruction : stepDistance,
                detail: stepDistance.isEmpty ? "To \(destinationName)" : instruction,
                compact: stepDistance.isEmpty ? (durationText ?? "") : stepDistance,
                nextSymbol: nextManeuverSymbol.isEmpty ? nil : NavigationAttributes.shownSymbol(nextManeuverSymbol),
                duration: durationText,
                distance: distanceRemaining.isEmpty ? nil : distanceRemaining,
                arrival: arrivalTime.isEmpty ? nil : "Arrive \(arrivalTime)",
                road: roadName.isEmpty ? nil : roadName,
                leg: legText,
                delta: usualDeltaMinutes.map(Self.delta(minutes:))
            )
        }
    }

    private var durationText: String? {
        etaMinutes > 0 ? Self.duration(minutes: etaMinutes) : nil
    }

    private var legText: String? {
        guard let legIndex, let totalLegs else { return nil }
        return "Leg \(legIndex) of \(totalLegs)"
    }

    static func delta(minutes: Int) -> String {
        if minutes == 0 { return "on time" }
        return minutes > 0 ? "\(duration(minutes: minutes)) over usual" : "\(duration(minutes: -minutes)) under usual"
    }

    /// Time left counts up to the next whole minute, as the driving screen does.
    static func minutes(seconds: TimeInterval) -> Int {
        max(1, Int((seconds / 60).rounded(.up)))
    }

    static func duration(minutes: Int) -> String {
        guard minutes >= 60 else { return "\(minutes) min" }
        let rest = minutes % 60
        return rest == 0 ? "\(minutes / 60) hr" : "\(minutes / 60) hr \(rest) min"
    }
}
