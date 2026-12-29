import CoreLocation
import Foundation

/// The numbers, messages and links behind the emergency screen. Everything here works with no signal.
enum EmergencyActions {
    /// Older than this, the message says when the location was measured.
    static let staleAfter: TimeInterval = 120
    static let roadsideNumber = "18002224357"

    /// A position less exact than this is sent as approximate.
    static let roughMeters: CLLocationAccuracy = 100

    static func isRough(_ accuracy: CLLocationAccuracy?) -> Bool { (accuracy ?? 0) > roughMeters }

    static func isStale(_ measuredAt: Date?, now: Date) -> Bool {
        measuredAt.map { now.timeIntervalSince($0) > staleAfter } ?? false
    }

    static func positionTitle(measuredAt: Date?, accuracy: CLLocationAccuracy?, now: Date) -> String {
        if isStale(measuredAt, now: now) { return "Last known location" }
        return isRough(accuracy) ? "Your approximate location" : "Your location"
    }

    /// Digits plus a leading "+", or nil when there is nothing to dial.
    static func dialable(_ phone: String) -> String? {
        let digits = String(phone.unicodeScalars.filter { ("0"..."9").contains($0) })
        guard !digits.isEmpty else { return nil }
        let firstMark = phone.first { $0 == "+" || $0.isNumber }
        return firstMark == "+" ? "+\(digits)" : digits
    }

    static func callURL(_ phone: String) -> URL? {
        dialable(phone).flatMap { URL(string: "tel:\($0)") }
    }

    /// 911 across North America, 112 elsewhere. iPhones route either one to the local service.
    static func servicesNumber(region: String?) -> String {
        ["US", "CA", "MX", "PR", "VI", "GU"].contains(region ?? "US") ? "911" : "112"
    }

    static func coordinateText(_ coordinate: CLLocationCoordinate2D) -> String {
        String(format: "%.5f, %.5f", locale: Locale(identifier: "en_US_POSIX"), coordinate.latitude, coordinate.longitude)
    }

    /// Plain coordinates come first because the map link needs data on the receiving phone.
    static func helpMessage(
        coordinate: CLLocationCoordinate2D?,
        measuredAt: Date?,
        accuracy: CLLocationAccuracy? = nil,
        unit: MeasurementUnit = .current,
        now: Date = Date()
    ) -> String {
        guard let coordinate else { return "I need help. I'm driving and my phone can't find my location." }
        let position = coordinateText(coordinate)
        var age = ""
        if let measuredAt, isStale(measuredAt, now: now) {
            age = " at \(measuredAt.formatted(date: .omitted, time: .shortened))"
        }
        let link = position.replacingOccurrences(of: " ", with: "")
        var place = "My location\(age)"
        if let accuracy, isRough(accuracy) {
            place = "My approximate location\(age), within about \(unit.formatManeuverDistance(meters: accuracy))"
        }
        return "I need help. \(place): \(position)\nhttps://maps.apple.com/?ll=\(link)&q=\(link)"
    }

    static func textURL(to phone: String, message: String) -> URL? {
        guard let body = message.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        return URL(string: "sms:\(dialable(phone) ?? "")&body=\(body)")
    }

    /// Without a location, Maps searches around wherever it last placed the phone.
    static func nearbyURL(_ query: String, coordinate: CLLocationCoordinate2D?) -> URL? {
        var components = URLComponents()
        components.scheme = "maps"
        components.host = ""
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        if let coordinate {
            let position = coordinateText(coordinate).replacingOccurrences(of: " ", with: "")
            components.queryItems?.append(URLQueryItem(name: "sll", value: position))
        }
        return components.url
    }
}

/// Why the position is missing or rough, and what fixes it. Nil when location is working normally.
struct EmergencyLocationNotice: Equatable {
    enum Fix: Equatable {
        case askPermission, openSettings
    }

    let title: String
    let detail: String
    let fix: Fix

    var buttonTitle: String { fix == .askPermission ? "Allow Location" : "Open Settings" }

    static func current(
        status: CLAuthorizationStatus?, isReducedAccuracy: Bool, hasPosition: Bool
    ) -> EmergencyLocationNotice? {
        let calls = hasPosition
            ? "Calls and texts still work. The position above will not update."
            : "Calls and texts still work, without your position."
        switch status {
        case .denied:
            return EmergencyLocationNotice(
                title: "Location is off for Steddi",
                detail: calls + " To turn it on, tap Open Settings, then Location. If you can't change it there, "
                    + "turn on Location Services in Settings under Privacy & Security.",
                fix: .openSettings
            )
        case .restricted:
            return EmergencyLocationNotice(
                title: "Location is blocked on this iPhone",
                detail: calls + " Screen Time or a work or school profile is blocking it. "
                    + "Allow it in Settings under Screen Time, or ask whoever manages this iPhone.",
                fix: .openSettings
            )
        case .notDetermined:
            return EmergencyLocationNotice(
                title: "Steddi doesn't have your location yet",
                detail: "Calls and texts work now. Allow location to add your position to the message.",
                fix: .askPermission
            )
        default:
            guard isReducedAccuracy else { return nil }
            return EmergencyLocationNotice(
                title: "Precise Location is off for Steddi",
                detail: "Your position can be miles off, so say where you are too. To fix it, tap Open Settings, "
                    + "then Location, then turn on Precise Location.",
                fix: .openSettings
            )
        }
    }
}
