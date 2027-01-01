import MapKit
import UIKit
import SwiftUI

/// A copy, so the map never holds the stored row.
final class RoadConditionAnnotation: NSObject, MKAnnotation {
    let id: UUID
    @objc dynamic var coordinate: CLLocationCoordinate2D
    let kind: RoadConditionKind
    let createdAt: Date
    let lastConfirmedAt: Date?
    let note: String?

    init(
        id: UUID, coordinate: CLLocationCoordinate2D, kind: RoadConditionKind, createdAt: Date,
        lastConfirmedAt: Date? = nil, note: String?
    ) {
        self.id = id
        self.coordinate = coordinate
        self.kind = kind
        self.createdAt = createdAt
        self.lastConfirmedAt = lastConfirmedAt
        self.note = note
        super.init()
    }

    convenience init(condition: RoadCondition) {
        self.init(
            id: condition.id,
            coordinate: condition.coordinate,
            kind: condition.kind,
            createdAt: condition.createdAt,
            lastConfirmedAt: condition.lastConfirmedAt,
            note: condition.note
        )
    }

    var title: String? { kind.spokenName }

    var subtitle: String? {
        let confirmed = lastConfirmedAt.flatMap { $0 > createdAt ? $0 : nil }
        let word = confirmed == nil ? "Reported" : "Confirmed"
        let calendar = Calendar.current
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: confirmed ?? createdAt), to: calendar.startOfDay(for: Date())
        ).day ?? 0
        let age: String
        switch days {
        case ..<1: age = "\(word) today"
        case 1: age = "\(word) 1 day ago"
        default: age = "\(word) \(days) days ago"
        }
        if let note, !note.isEmpty { return "\(age) · \(note)" }
        return age
    }
}

final class RoadConditionMarkerView: MKMarkerAnnotationView {
    static let reuseIdentifier = "RoadConditionMarker"
    static let clusteringIdentifier = "RoadConditionCluster"

    override var annotation: MKAnnotation? {
        didSet { configure() }
    }

    private func configure() {
        guard let condition = annotation as? RoadConditionAnnotation else { return }
        clusteringIdentifier = Self.clusteringIdentifier
        canShowCallout = true
        glyphImage = UIImage(systemName: condition.kind.icon)
        markerTintColor = UIColor(condition.kind.selectedChipFill)
        glyphTintColor = UIColor(condition.kind.selectedChipForeground)
        displayPriority = .defaultLow  // yields to the nav puck when crowded
    }
}
