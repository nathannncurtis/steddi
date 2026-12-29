import CoreLocation
import Foundation

/// The numbers, messages and links behind the emergency screen. Everything here works with no signal.
enum EmergencyActions {
    static let contactKey = "steddi.emergencyContact"
    /// Older than this, the message says when the location was measured.
    static let staleAfter: TimeInterval = 120
    static let roadsideNumber = "18002224357"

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
    static func helpMessage(coordinate: CLLocationCoordinate2D?, measuredAt: Date?, now: Date = Date()) -> String {
        guard let coordinate else { return "I need help. I'm driving and my phone can't find my location." }
        let position = coordinateText(coordinate)
        var age = ""
        if let measuredAt, now.timeIntervalSince(measuredAt) > staleAfter {
            age = " at \(measuredAt.formatted(date: .omitted, time: .shortened))"
        }
        let link = position.replacingOccurrences(of: " ", with: "")
        return "I need help. My location\(age): \(position)\nhttps://maps.apple.com/?ll=\(link)&q=\(link)"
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
