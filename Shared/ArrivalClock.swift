import Foundation

/// An arrival time as the driver reads it. Compiled into the app and the widget.
enum ArrivalClock {
    /// "6:20 PM", or "6:20 PM (7:20 there)" when the clocks differ at the moment of arrival.
    static func text(
        _ arrival: Date, there: TimeZone?, here: TimeZone = .current, locale: Locale = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = here
        // "jmm" follows the locale's own 12h or 24h preference.
        formatter.setLocalizedDateFormatFromTemplate("jmm")
        let time = formatter.string(from: arrival)
        guard let there, there.secondsFromGMT(for: arrival) != here.secondsFromGMT(for: arrival) else { return time }
        formatter.timeZone = there
        var other = formatter.string(from: arrival)
        for marker in [formatter.amSymbol, formatter.pmSymbol].compactMap({ $0 }) where !marker.isEmpty {
            other = other.replacingOccurrences(of: marker, with: "")
        }
        return "\(time) (\(other.trimmingCharacters(in: .whitespacesAndNewlines)) there)"
    }
}
