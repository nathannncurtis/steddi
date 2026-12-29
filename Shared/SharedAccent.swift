import SwiftUI

/// The chosen accent for the extensions, which cannot import `SteddiTheme`.
/// The app copies its raw name into the App Group.
enum SharedAccent {
    static let hues: [String: (red: Double, green: Double, blue: Double)] = [
        "lavender": (0.61, 0.56, 0.77),
        "ocean": (0.29, 0.56, 0.85),
        "sage": (0.42, 0.61, 0.49),
        "coral": (0.83, 0.45, 0.42),
        "gold": (0.77, 0.64, 0.31),
        "slate": (0.48, 0.55, 0.60),
    ]

    static var color: Color {
        let name = UserDefaults(suiteName: "group.to.nathancurtis.steddi")?.string(forKey: "accentColor")
        let hue = name.flatMap { hues[$0] } ?? (red: 0.61, green: 0.56, blue: 0.77)
        return Color(red: hue.red, green: hue.green, blue: hue.blue)
    }

    static let background = Color(red: 0.055, green: 0.051, blue: 0.071)
}
