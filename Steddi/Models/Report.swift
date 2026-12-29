import Foundation
import SwiftData

/// No longer written or read. It stays in the schema so stores that hold old reports keep opening.
@Model
final class Report {
    var id: UUID
    var type: String
    var latitude: Double
    var longitude: Double
    var createdAt: Date

    init(type: String, latitude: Double, longitude: Double) {
        self.id = UUID()
        self.type = type
        self.latitude = latitude
        self.longitude = longitude
        self.createdAt = Date()
    }
}
