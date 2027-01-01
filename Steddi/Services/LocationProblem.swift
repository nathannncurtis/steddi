import CoreLocation

/// Why there is no usable position, in the same words on the phone, in the car and from Siri.
enum LocationProblem: Equatable {
    case off
    case restricted
    case notAsked
    case approximate
    /// Allowed, but no fix has come in yet. The only one that trying again can solve.
    case waiting

    /// Nil when Steddi may use the precise position.
    static func access(_ authorization: CLAuthorizationStatus, isReducedAccuracy: Bool) -> LocationProblem? {
        switch authorization {
        case .denied: return .off
        case .restricted: return .restricted
        case .notDetermined: return .notAsked
        default: return isReducedAccuracy ? .approximate : nil
        }
    }

    @MainActor
    static func access() -> LocationProblem? {
        let manager = CLLocationManager()
        return access(
            manager.authorizationStatus, isReducedAccuracy: manager.accuracyAuthorization == .reducedAccuracy
        )
    }

    /// For a start that failed because there was no position.
    @MainActor
    static func current() -> LocationProblem {
        access() ?? .waiting
    }

    var message: String {
        switch self {
        case .off:
            return "Location is off for Steddi. Turn it on in Settings on your iPhone."
        case .restricted:
            return "Location is blocked by a restriction on your iPhone. Check Screen Time in Settings."
        case .notAsked:
            return "Steddi has not been allowed to use your location yet. Open Steddi on your iPhone and allow it."
        case .approximate:
            return "Steddi only gets your approximate location. Turn on Precise Location for Steddi in Settings on your iPhone."
        case .waiting:
            return "Your location is not available yet. Try again in a moment."
        }
    }

    /// On the phone itself, where naming the phone only confuses.
    var phoneMessage: String {
        switch self {
        case .off:
            return "Location is off for Steddi. Turn it on in Settings."
        case .restricted:
            return "Location is blocked by a restriction. Check Screen Time in Settings."
        case .notAsked:
            return "Steddi has not been allowed to use your location yet."
        case .approximate:
            return "Steddi only gets your approximate location. Turn on Precise Location for Steddi in Settings."
        case .waiting:
            return message
        }
    }

    /// For a turn card or a narrow alert.
    var shortMessage: String {
        switch self {
        case .off: return "Location is off on iPhone"
        case .restricted: return "Location is blocked. Check Screen Time on iPhone."
        case .notAsked: return "Allow location in Steddi on your iPhone."
        case .approximate: return "Precise Location is off"
        case .waiting: return "No location yet. Try again."
        }
    }
}
