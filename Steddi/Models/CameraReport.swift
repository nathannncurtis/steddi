import Foundation
import SwiftData
import CoreLocation
import SwiftUI

/// An enforcement camera or speed trap the driver reported. Stored on this phone only.
@Model
final class CameraReport {
    var id: UUID
    var kindRaw: String
    var latitude: Double
    var longitude: Double
    /// Degrees the driver was heading when reporting. nil on older reports, which alert both ways.
    var travelBearing: Double?
    var sourceRaw: String
    var note: String?
    var createdAt: Date
    var lastConfirmedAt: Date
    var confirmationCount: Int
    var statusRaw: String

    var coordinate: CLLocationCoordinate2D {
        get { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
        set {
            latitude = newValue.latitude
            longitude = newValue.longitude
        }
    }

    /// Typed accessor over `kindRaw`. Unknown raw values resolve to `.speedCamera`.
    var kind: CameraReportKind {
        get { CameraReportKind(rawValue: kindRaw) ?? .speedCamera }
        set { kindRaw = newValue.rawValue }
    }

    /// Typed accessor over `sourceRaw`. Unknown raw values resolve to `.userReport`.
    var source: CameraReportSource {
        get { CameraReportSource(rawValue: sourceRaw) ?? .userReport }
        set { sourceRaw = newValue.rawValue }
    }

    /// Typed accessor over `statusRaw`. Unknown raw values resolve to `.active`
    /// so a corrupt row stays alerting rather than silently vanishing.
    var status: CameraReportStatus {
        get { CameraReportStatus(rawValue: statusRaw) ?? .active }
        set { statusRaw = newValue.rawValue }
    }

    init(
        kind: CameraReportKind,
        coordinate: CLLocationCoordinate2D,
        travelBearing: Double? = nil,
        source: CameraReportSource = .userReport,
        note: String? = nil,
        status: CameraReportStatus = .active,
        confirmationCount: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = UUID()
        self.kindRaw = kind.rawValue
        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude
        self.travelBearing = travelBearing
        self.sourceRaw = source.rawValue
        self.note = note
        self.createdAt = createdAt
        self.lastConfirmedAt = createdAt
        self.confirmationCount = confirmationCount
        self.statusRaw = status.rawValue
    }
}

// MARK: - Kind

/// The enforcement-camera types a user can report. Mobile speed traps are
/// transient (a parked patrol with radar) and decay faster than fixed cameras —
/// see `CameraReportDecay`.
enum CameraReportKind: String, CaseIterable, Identifiable, Codable {
    case speedCamera
    case redLightCamera
    case mobileSpeedTrap

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .speedCamera:     return "Speed Camera"
        case .redLightCamera:  return "Red Light Camera"
        case .mobileSpeedTrap: return "Speed Trap"
        }
    }

    var icon: String {
        switch self {
        case .speedCamera:     return "camera.fill"
        case .redLightCamera:  return "exclamationmark.octagon.fill"
        case .mobileSpeedTrap: return "shield.lefthalf.filled"
        }
    }

    /// Theme color for map badge / alert chip. Pulls from the dynamic
    /// SteddiTheme facade so badges track the user's accent and light/dark mode.
    var color: Color {
        switch self {
        case .speedCamera:     return SteddiTheme.warningAmber
        case .redLightCamera:  return SteddiTheme.warmRed
        case .mobileSpeedTrap: return SteddiTheme.accent
        }
    }

    /// `color` is too pale for a glyph on a light list row; these stay readable there.
    var listGlyphColor: Color {
        switch self {
        case .speedCamera:     return SteddiTheme.amberText
        case .redLightCamera:  return SteddiTheme.warmRedText
        case .mobileSpeedTrap: return SteddiTheme.accent
        }
    }

    /// For picking a readable glyph color on a chip filled with `color`.
    var kindRGB: RGBColor {
        switch self {
        case .speedCamera:     return SteddiTheme.warningAmberRGB
        case .redLightCamera:  return SteddiTheme.warmRedRGB
        case .mobileSpeedTrap: return SteddiTheme.currentAccentOption.rgb
        }
    }

    /// Voice phrasing for the proximity heads-up, e.g. "Speed camera ahead".
    var spokenName: String {
        switch self {
        case .speedCamera:     return "Speed camera"
        case .redLightCamera:  return "Red light camera"
        case .mobileSpeedTrap: return "Speed trap"
        }
    }
}

// MARK: - Source

enum CameraReportSource: String, CaseIterable, Codable {
    case userReport
    case osmSeed
}

// MARK: - Status

enum CameraReportStatus: String, CaseIterable, Codable {
    case active
    case expired
    case archived
}

// MARK: - Decay tuning

enum CameraReportDecay {
    static let mobileTrapExpiryHours: Double = 6
    static let fixedCameraExpiryDays: Double = 365

    static func expirySeconds(for kind: CameraReportKind) -> TimeInterval {
        switch kind {
        case .mobileSpeedTrap: return mobileTrapExpiryHours * 3_600
        case .speedCamera, .redLightCamera: return fixedCameraExpiryDays * 86_400
        }
    }
}
