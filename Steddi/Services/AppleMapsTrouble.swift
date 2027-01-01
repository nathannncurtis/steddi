import Foundation
import MapKit

/// Why Apple Maps gave no answer.
enum AppleMapsTrouble: Equatable, Sendable {
    case nothingFound
    case busy
    case offline

    private static let noConnection: Set<URLError.Code> = [
        .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff,
        .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
    ]

    /// `error` is nil when the wait ran out.
    init(_ error: Error?, isOnline: Bool) {
        if !isOnline || (error as? URLError).map({ Self.noConnection.contains($0.code) }) == true {
            self = .offline
            return
        }
        switch (error as? MKError)?.code {
        case .directionsNotFound?, .placemarkNotFound?: self = .nothingFound
        default: self = .busy
        }
    }
}
