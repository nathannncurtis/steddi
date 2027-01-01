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

    /// The app's own dark.
    static let backgroundShade = (red: 0.11, green: 0.10, blue: 0.09)
    static let background = Color(red: backgroundShade.red, green: backgroundShade.green, blue: backgroundShade.blue)
}

/// Text in the extensions that grows with Larger Text.
private struct GrowingFont: ViewModifier {
    @ScaledMetric private var size: CGFloat
    private let weight: Font.Weight

    init(size: CGFloat, weight: Font.Weight, style: Font.TextStyle) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: style)
        self.weight = weight
    }

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: weight))
    }
}

extension View {
    func growingFont(_ size: CGFloat, _ weight: Font.Weight = .regular, like style: Font.TextStyle = .body) -> some View {
        modifier(GrowingFont(size: size, weight: weight, style: style))
    }

    /// The system cuts off a Lock Screen card or a widget whose text outgrows its fixed height.
    func fitsFixedCard() -> some View { dynamicTypeSize(...DynamicTypeSize.xxLarge) }
}
