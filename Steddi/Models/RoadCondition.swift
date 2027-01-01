import Foundation
import SwiftData
import CoreLocation
import SwiftUI

/// A road condition the driver saved on one of their routes. Stored on this phone only.
@Model
final class RoadCondition {
    var id: UUID
    /// Raw so an unknown future kind reads as `.other` instead of failing to decode.
    var kindRaw: String
    var latitude: Double
    var longitude: Double
    var note: String?
    var createdAt: Date
    /// Last "still there?" confirmation. Seeded to `createdAt` on creation.
    var lastConfirmedAt: Date
    /// When the driver last skipped the question.
    var reconfirmSkippedAt: Date?
    var statusRaw: String

    var route: Route?

    var coordinate: CLLocationCoordinate2D {
        get { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
        set {
            latitude = newValue.latitude
            longitude = newValue.longitude
        }
    }

    var kind: RoadConditionKind {
        get { RoadConditionKind(rawValue: kindRaw) ?? .other }
        set { kindRaw = newValue.rawValue }
    }

    /// Unknown raw values read as `.active` so the row stays visible.
    var status: RoadConditionStatus {
        get { RoadConditionStatus(rawValue: statusRaw) ?? .active }
        set { statusRaw = newValue.rawValue }
    }

    init(
        kind: RoadConditionKind,
        coordinate: CLLocationCoordinate2D,
        note: String? = nil,
        route: Route? = nil,
        status: RoadConditionStatus = .active,
        createdAt: Date = Date()
    ) {
        self.id = UUID()
        self.kindRaw = kind.rawValue
        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude
        self.note = note
        self.createdAt = createdAt
        self.lastConfirmedAt = createdAt
        self.statusRaw = status.rawValue
        self.route = route
    }

    // MARK: - Derived state

    /// Calendar days since the user last confirmed (or created) this condition: 1 the next morning.
    func daysSinceConfirmed(now: Date = Date()) -> Int {
        let calendar = Calendar.current
        return calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: lastConfirmedAt), to: calendar.startOfDay(for: now)
        ).day ?? 0
    }

    func needsReconfirmation(now: Date = Date(), windowDays: Double = RoadConditionDecay.reconfirmWindowDays) -> Bool {
        if let reconfirmSkippedAt,
           now.timeIntervalSince(reconfirmSkippedAt) < RoadConditionDecay.skipRestDays * 86_400 { return false }
        return status == .active && now.timeIntervalSince(lastConfirmedAt) > windowDays * 86_400
    }
}

// MARK: - Kind

enum RoadConditionKind: String, CaseIterable, Identifiable, Codable {
    case pothole
    case construction
    case roughSurface
    case debris
    case other

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pothole:      return "Pothole"
        case .construction: return "Construction"
        case .roughSurface: return "Rough Road"
        case .debris:       return "Debris"
        case .other:        return "Other"
        }
    }

    var icon: String {
        switch self {
        case .pothole:      return "circle.bottomhalf.filled"
        case .construction: return "cone.fill"
        case .roughSurface: return "road.lanes"
        case .debris:       return "trash.fill"
        case .other:        return "exclamationmark.triangle.fill"
        }
    }

    var color: Color {
        switch self {
        case .pothole:      return SteddiTheme.warmRed
        case .construction: return SteddiTheme.warningAmber
        case .roughSurface: return SteddiTheme.warningAmber
        case .debris:       return SteddiTheme.warningAmber
        case .other:        return SteddiTheme.warningAmber
        }
    }

    var selectedChipFill: Color {
        switch self {
        case .pothole:      return SteddiTheme.warmRed
        case .construction: return SteddiTheme.warningAmber
        case .roughSurface: return SteddiTheme.warningAmber
        case .debris:       return SteddiTheme.warningAmber
        case .other:        return SteddiTheme.warningAmber
        }
    }

    /// Readable on `selectedChipFill`; white on amber or warm red fails WCAG AA.
    var selectedChipForeground: Color {
        switch self {
        case .pothole:      return SteddiTheme.contrastingForeground(on: SteddiTheme.warmRedRGB)
        case .construction: return SteddiTheme.contrastingForeground(on: SteddiTheme.warningAmberRGB)
        case .debris:       return SteddiTheme.contrastingForeground(on: SteddiTheme.warningAmberRGB)
        case .roughSurface: return SteddiTheme.contrastingForeground(on: SteddiTheme.warningAmberRGB)
        case .other:        return SteddiTheme.contrastingForeground(on: SteddiTheme.warningAmberRGB)
        }
    }

    /// Voice phrasing for the proximity heads-up, e.g. "Pothole ahead".
    var spokenName: String {
        switch self {
        case .pothole:      return "Pothole"
        case .construction: return "Construction"
        case .roughSurface: return "Rough road"
        case .debris:       return "Debris"
        case .other:        return "Road problem"
        }
    }

    /// The condition as the object of "You passed …".
    var passedPhrase: String {
        switch self {
        case .pothole:      return "a pothole"
        case .construction: return "construction"
        case .roughSurface: return "a rough road"
        case .debris:       return "debris"
        case .other:        return "a road problem"
        }
    }

    /// The route name is the driver's own label, so it is quoted: "Mine" is not a road.
    func stillTherePrompt(routeName: String?) -> String {
        let name = routeName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "You passed \(passedPhrase)\(name.isEmpty ? "" : " on “\(name)”"). Is it still there?"
    }

    /// Higher fires first when multiple conditions are in range at once.
    var priority: Int {
        switch self {
        case .pothole:      return 4
        case .debris:       return 3
        case .construction: return 2
        case .roughSurface: return 1
        case .other:        return 0
        }
    }
}

// MARK: - Status

enum RoadConditionStatus: String, CaseIterable, Codable {
    case active
    /// The driver said it is gone. Hidden until the launch sweep deletes it.
    case expired
    case archived
}

// MARK: - Decay tuning

/// Days since the last confirmation.
enum RoadConditionDecay {
    static let reconfirmWindowDays: Double = 14
    static let expiryWindowDays: Double = 90
    /// Skip keeps the question away this long.
    static let skipRestDays: Double = 7
}
